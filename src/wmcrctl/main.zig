const std = @import("std");
const posix = std.posix;

const skill = @import("skill.zig");

fn recvExact(fd: posix.fd_t, data: []u8) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        const rc = posix.system.read(fd, data[offset..].ptr, data.len - offset);
        if (rc < 0) return error.ReceiveFailed;
        if (rc == 0) return error.UnexpectedEOF;
        offset += @intCast(rc);
    }
}

fn writeAll(fd: posix.fd_t, data: []const u8) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        const rc = posix.system.write(fd, data[offset..].ptr, data.len - offset);
        if (rc < 0) return error.WriteFailed;
        if (rc == 0) return error.WriteFailed;
        offset += @intCast(rc);
    }
}

fn connect(init: std.process.Init) !posix.fd_t {
    const allocator = init.gpa;

    const runtime = init.environ_map.get("XDG_RUNTIME_DIR") orelse "/tmp";
    const wayland = init.environ_map.get("WAYLAND_DISPLAY") orelse {
        try writeAll(2, "wmcrctl: WAYLAND_DISPLAY is not set\n");
        std.process.exit(1);
    };

    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/windowmancer-{s}.sock",
        .{ if (runtime.len == 0) "/tmp" else runtime, wayland },
    );
    defer allocator.free(path);

    const fd = posix.system.socket(
        posix.AF.UNIX,
        posix.SOCK.STREAM | posix.SOCK.CLOEXEC,
        0,
    );
    if (fd < 0) {
        try writeAll(2, "wmcrctl: could not create socket\n");
        std.process.exit(1);
    }
    const sock: posix.fd_t = @intCast(fd);

    var addr = posix.sockaddr.un{
        .family = posix.AF.UNIX,
        .path = std.mem.zeroes([108]u8),
    };
    if (path.len >= addr.path.len) {
        try writeAll(2, "wmcrctl: socket path is too long\n");
        std.process.exit(1);
    }
    @memcpy(addr.path[0..path.len], path);

    const addr_len: posix.socklen_t = @intCast(
        @offsetOf(posix.sockaddr.un, "path") + path.len + 1,
    );
    const connected = posix.system.connect(
        sock,
        @ptrCast(&addr),
        addr_len,
    );
    if (connected < 0) {
        try writeAll(2, "wmcrctl: could not connect to windowmancer\n");
        std.process.exit(1);
    }

    return sock;
}

fn sendRequest(allocator: std.mem.Allocator, sock: posix.fd_t, args: []const []const u8) !void {
    var payload_len: usize = 0;
    for (args, 0..) |arg, i| {
        if (i != 0) payload_len += 1;
        payload_len += arg.len;
    }

    if (payload_len > std.math.maxInt(u32)) {
        try writeAll(2, "wmcrctl: request too large\n");
        std.process.exit(1);
    }

    const payload = try allocator.alloc(u8, payload_len);
    defer allocator.free(payload);

    var offset: usize = 0;
    for (args, 0..) |arg, i| {
        if (i != 0) {
            payload[offset] = 0;
            offset += 1;
        }
        @memcpy(payload[offset..][0..arg.len], arg);
        offset += arg.len;
    }

    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, @intCast(payload.len), .little);
    try writeAll(sock, &header);
    try writeAll(sock, payload);
}

/// Returns null when windowmancer has closed the connection.
fn receiveMessage(allocator: std.mem.Allocator, sock: posix.fd_t) !?[]u8 {
    var status: [1]u8 = undefined;
    recvExact(sock, &status) catch |err| return if (err == error.UnexpectedEOF) null else err;

    var length_bytes: [4]u8 = undefined;
    recvExact(sock, &length_bytes) catch |err| return if (err == error.UnexpectedEOF) null else err;

    const message = try allocator.alloc(u8, std.mem.readInt(u32, &length_bytes, .little));
    errdefer allocator.free(message);
    recvExact(sock, message) catch |err| {
        if (err != error.UnexpectedEOF) return err;
        allocator.free(message);
        return null;
    };

    if (status[0] != 0) {
        try writeAll(2, message);
        std.process.exit(1);
    }
    return message;
}

fn runSkill(init: std.process.Init, args: []const []const u8) !void {
    if (args.len == 1 and std.mem.eql(u8, args[0], "show")) return writeAll(1, skill.guide);
    if (args.len != 1 or !std.mem.eql(u8, args[0], "session-start")) {
        try writeAll(2, "wmcrctl: usage: wmcrctl skill show|session-start\n");
        std.process.exit(1);
    }

    const allocator = init.arena.allocator();
    const sock = try connect(init);
    defer _ = posix.system.close(sock);
    try sendRequest(allocator, sock, &.{ "window", "list", "--json" });
    const message = try receiveMessage(allocator, sock) orelse return;
    const windows = try std.json.parseFromSliceLeaky(
        []const skill.Window,
        allocator,
        message,
        .{ .ignore_unknown_fields = true },
    );
    const window = skill.ownWindow(windows) orelse return;
    try writeAll(1, try skill.sessionStart(allocator, window));
}

/// windowmancer itself handles the other workspace commands.
fn opensWindows(args: []const []const u8) bool {
    if (args.len < 2 or !std.mem.eql(u8, args[0], "workspace")) return false;
    for ([_][]const u8{ "open", "resume", "-h", "--help" }) |command| {
        if (std.mem.eql(u8, args[1], command)) return true;
    }
    return false;
}

test "only the commands that open windows go to the helper" {
    try std.testing.expect(opensWindows(&.{ "workspace", "open", "~/Code/app" }));
    try std.testing.expect(opensWindows(&.{ "workspace", "resume" }));
    try std.testing.expect(!opensWindows(&.{ "workspace", "new", "2 blog" }));
    try std.testing.expect(!opensWindows(&.{ "workspace", "list", "--json" }));
    try std.testing.expect(!opensWindows(&.{"workspace"}));
}

/// The screens need the libraries of a window, so they are in a program of their own.
fn runWorkspace(init: std.process.Init, args: []const []const u8) !void {
    const allocator = init.arena.allocator();
    const bin = try std.process.executableDirPathAlloc(init.io, allocator);
    const helper = try std.fs.path.resolve(allocator, &.{ bin, "../libexec/windowmancer/wmcr-workspace" });
    const argv = try std.mem.concat(allocator, []const u8, &.{ &.{helper}, args });
    const err = std.process.replace(init.io, .{ .argv = argv });
    try writeAll(2, try std.fmt.allocPrint(allocator, "wmcrctl: cannot start {s}: {t}\n", .{ helper, err }));
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const argv = init.minimal.args.vector;

    const args = try allocator.alloc([]const u8, argv.len - 1);
    defer allocator.free(args);
    for (args, argv[1..]) |*arg, raw| arg.* = std.mem.span(raw);

    if (args.len > 0 and std.mem.eql(u8, args[0], "skill")) return runSkill(init, args[1..]);
    if (opensWindows(args)) return runWorkspace(init, args[1..]);

    const sock = try connect(init);
    defer _ = posix.system.close(sock);
    try sendRequest(allocator, sock, args);

    while (try receiveMessage(allocator, sock)) |message| {
        defer allocator.free(message);
        if (message.len != 0) {
            try writeAll(1, message);
            try writeAll(1, "\n");
        }
    }
}

test {
    _ = skill;
}
