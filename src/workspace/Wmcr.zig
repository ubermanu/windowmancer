//! Client of the wmcr socket. See src/wmcr/Ipc.zig for the protocol.
const Wmcr = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

io: std.Io,
path: []const u8,

pub const Workspace = struct {
    id: i32,
    name: []const u8,
    current: bool,
    focused_window: ?[]const u8,
    outputs: []const Output,

    pub const Output = struct { windows: []const Placed };

    /// `width` is null until wmcr has put the window in its layout.
    pub const Placed = struct { id: []const u8, width: ?i32 };

    pub fn find(self: Workspace, window: []const u8) ?Placed {
        for (self.outputs) |output| for (output.windows) |placed| {
            if (std.mem.eql(u8, placed.id, window)) return placed;
        };
        return null;
    }
};

pub const Window = struct {
    id: []const u8,
    app_id: ?[]const u8,
    title: ?[]const u8,
    unreliable_pid: ?i32,
    /// Most recently used first.
    workspaces: []const struct { id: i32, name: []const u8 },
};

/// `arena` must outlive the client.
pub fn init(arena: Allocator, io: std.Io, environ: *const std.process.Environ.Map) !Wmcr {
    const display = environ.get("WAYLAND_DISPLAY") orelse return error.WaylandDisplayNotSet;
    const runtime = environ.get("XDG_RUNTIME_DIR") orelse "";
    return .{ .io = io, .path = try std.fmt.allocPrint(arena, "{s}/windowmancer-{s}.sock", .{
        if (runtime.len == 0) "/tmp" else runtime,
        display,
    }) };
}

/// The current workspace comes first.
pub fn workspaces(self: Wmcr, arena: Allocator) ![]const Workspace {
    return self.list([]const Workspace, arena, "workspace");
}

pub fn windows(self: Wmcr, arena: Allocator) ![]const Window {
    return self.list([]const Window, arena, "window");
}

fn list(self: Wmcr, comptime T: type, arena: Allocator, what: []const u8) !T {
    const answer = try self.send(arena, &.{ what, "list", "--json" });
    return std.json.parseFromSliceLeaky(T, arena, answer, .{ .ignore_unknown_fields = true });
}

pub fn send(self: Wmcr, arena: Allocator, args: []const []const u8) ![]const u8 {
    const address: std.Io.net.UnixAddress = try .init(self.path);
    const stream = try address.connect(self.io);
    defer stream.close(self.io);

    const payload = try std.mem.join(arena, "\x00", args);
    var writer = stream.writer(self.io, &.{});
    try writer.interface.writeInt(u32, @intCast(payload.len), .little);
    try writer.interface.writeAll(payload);

    var buffer: [4096]u8 = undefined;
    var reader = stream.reader(self.io, &buffer);
    const failed = try reader.interface.takeByte() != 0;
    const answer = try reader.interface.readAlloc(arena, try reader.interface.takeInt(u32, .little));
    if (!failed) return answer;
    if (std.mem.endsWith(u8, answer, ": WorkspaceExists")) return error.WorkspaceExists;
    std.log.warn("wmcr refused \"{s}\": {s}", .{ try std.mem.join(arena, " ", args), answer });
    return error.Refused;
}

test "a request frames its arguments, and the answer is either text or an error" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var random: [8]u8 = undefined;
    io.random(&random);
    const path = try std.fmt.allocPrint(arena, "/tmp/wmcr-test-{x}.sock", .{&random});
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    const address: std.Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    const Fake = struct {
        fn serve(listener: *std.Io.net.Server, answer: []const u8) !void {
            const stream = try listener.accept(std.testing.io);
            defer stream.close(std.testing.io);
            var buffer: [64]u8 = undefined;
            var reader = stream.reader(std.testing.io, &buffer);
            const length = try reader.interface.takeInt(u32, .little);
            try std.testing.expectEqualStrings("workspace\x00new\x00a b", try reader.interface.take(length));
            var writer = stream.writer(std.testing.io, &.{});
            try writer.interface.writeAll(answer);
        }
    };
    const client: Wmcr = .{ .io = io, .path = path };
    const args: []const []const u8 = &.{ "workspace", "new", "a b" };

    var served = try io.concurrent(Fake.serve, .{ &server, "\x00\x02\x00\x00\x00ok" });
    try std.testing.expectEqualStrings("ok", try client.send(arena, args));
    try served.await(io);

    served = try io.concurrent(Fake.serve, .{ &server, "\x01\x13\x00\x00\x00oh: WorkspaceExists" });
    try std.testing.expectError(error.WorkspaceExists, client.send(arena, args));
    try served.await(io);
}
