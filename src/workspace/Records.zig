//! What was launched, one file per Claude session, so that two launchers never write the same one.
const Records = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const Config = @import("Config.zig");
const types = @import("types.zig");

io: std.Io,
dir: []const u8,

pub const Record = struct {
    folder: []const u8,
    layout: types.Layout,
};

/// `arena` must outlive the records.
pub fn init(arena: Allocator, io: std.Io, environ: *const std.process.Environ.Map) !Records {
    const state = try Config.userDir(arena, environ, "XDG_STATE_HOME", ".local/state");
    return .{ .io = io, .dir = try std.fs.path.join(arena, &.{ state, "sessions" }) };
}

pub fn layoutFor(self: Records, arena: Allocator, session_id: []const u8) ?types.Layout {
    return (self.find(arena, session_id) orelse return null).layout;
}

/// Null when the session was not launched from here, or its record is unreadable.
pub fn find(self: Records, arena: Allocator, session_id: []const u8) ?Record {
    const path = self.pathOf(arena, session_id) catch return null;
    const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(1024 * 1024)) catch return null;
    return std.json.parseFromSliceLeaky(Record, arena, text, .{ .ignore_unknown_fields = true }) catch null;
}

/// Files the record under each session of its layout.
pub fn save(self: Records, arena: Allocator, record: Record) !void {
    const text = try std.json.Stringify.valueAlloc(arena, record, .{ .whitespace = .indent_2 });
    for (record.layout.columns) |column| for (column.tiles) |tile| {
        const path = try self.pathOf(arena, tile.session_id orelse continue);
        var file = try std.Io.Dir.cwd().createFileAtomic(self.io, path, .{ .make_path = true, .replace = true });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, text);
        try file.replace(self.io);
    };
}

fn pathOf(self: Records, arena: Allocator, session_id: []const u8) ![]const u8 {
    if (!isSessionId(session_id)) return error.InvalidSessionId;
    return std.fmt.allocPrint(arena, "{s}/{s}.json", .{ self.dir, session_id });
}

/// Claude names its sessions with a UUID.
pub fn isSessionId(text: []const u8) bool {
    if (text.len != 36) return false;
    for (text, 0..) |char, i| {
        const ok = switch (i) {
            8, 13, 18, 23 => char == '-',
            else => std.ascii.isHex(char),
        };
        if (!ok) return false;
    }
    return true;
}

test "every session of a layout finds it again" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("XDG_STATE_HOME", try tmp.dir.realPathFileAlloc(io, ".", arena));
    const records = try init(arena, io, &environ);

    const first = "11111111-1111-4111-8111-111111111111";
    const second = "22222222-2222-4222-8222-222222222222";
    try std.testing.expectEqual(null, records.layoutFor(arena, first));

    const layout: types.Layout = .{ .columns = &.{
        .{ .width = 50, .tiles = &.{.{ .command = .{ .run = "claude" }, .session_id = first }} },
        .{ .tiles = &.{
            .{ .command = .{ .open = "http://localhost" }, .height = 65 },
            .{ .command = .{ .run = "claude" }, .session_id = second },
        } },
    } };
    try records.save(arena, .{ .folder = "/a folder", .layout = layout });
    try records.save(arena, .{ .folder = "/a folder", .layout = layout });
    try std.testing.expectEqualDeep(layout, records.layoutFor(arena, first).?);
    try std.testing.expectEqualDeep(layout, records.layoutFor(arena, second).?);
    try std.testing.expectEqual(null, records.layoutFor(arena, "../../../../../../etc/passwd"));
}
