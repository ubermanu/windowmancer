const std = @import("std");
const posix = std.posix;

pub const guide = @embedFile("skill.md");

pub const Window = struct {
    id: []const u8,
    focused: bool,
    unreliable_pid: ?i64 = null,
};

/// One terminal process can own several windows. The focused one is where the
/// user just started the session.
pub fn findWindow(windows: []const Window, pid: i64) ?Window {
    var found: ?Window = null;
    var count: usize = 0;
    for (windows) |window| {
        if (window.unreliable_pid != pid) continue;
        if (window.focused) return window;
        found = window;
        count += 1;
    }
    return if (count == 1) found else null;
}

pub fn ownWindow(windows: []const Window) ?Window {
    var pid: i64 = posix.system.getppid();
    while (pid > 1) : (pid = parentPid(pid) orelse return null) {
        for (windows) |window| {
            if (window.unreliable_pid == pid) return findWindow(windows, pid);
        }
    }
    return null;
}

fn parentPid(pid: i64) ?i64 {
    var path_buffer: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/proc/{d}/stat", .{pid}, 0) catch return null;
    const fd = posix.system.open(path, .{ .CLOEXEC = true });
    if (fd < 0) return null;
    defer _ = posix.system.close(fd);
    var buffer: [512]u8 = undefined;
    const len = posix.system.read(fd, &buffer, buffer.len);
    if (len <= 0) return null;
    return parseParentPid(buffer[0..@intCast(len)]);
}

fn parseParentPid(stat: []const u8) ?i64 {
    const name_end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[name_end + 1 ..], ' ');
    _ = fields.next() orelse return null;
    return std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch null;
}

pub fn sessionStart(allocator: std.mem.Allocator, window: Window) ![]const u8 {
    return std.fmt.allocPrint(allocator,
        \\You're running in a windowmancer window. Its ID is `{s}`.
        \\
        \\A context is a named workspace that holds one task. Name yours as part of handling
        \\the first request that identifies the work, without waiting for the user to ask.
        \\Find its current name:
        \\
        \\    wmcrctl window list --json | jq -r '.[] | select(.id == "{s}") | .contexts[].name'
        \\
        \\Then run `wmcrctl context rename OLD NEW`. Always pass OLD, because the user may be
        \\viewing another context. Use two to four lowercase words joined by hyphens, and keep
        \\a leading number: `2` becomes `2 fix-login-redirect`. Keep a name that already
        \\describes a task. Replace a bare number, `main` or the folder name.
        \\
        \\The wmcr skill (/wmcr) covers other windowmancer tasks. If it isn't installed, run
        \\`wmcrctl skill show`.
        \\
    , .{ window.id, window.id });
}

test "picks the only window of a process" {
    const windows = [_]Window{
        .{ .id = "a", .focused = true, .unreliable_pid = 1 },
        .{ .id = "b", .focused = false, .unreliable_pid = 2 },
    };
    try std.testing.expectEqualStrings("b", findWindow(&windows, 2).?.id);
}

test "picks the focused window when a process has several" {
    const windows = [_]Window{
        .{ .id = "a", .focused = false, .unreliable_pid = 1 },
        .{ .id = "b", .focused = true, .unreliable_pid = 1 },
    };
    try std.testing.expectEqualStrings("b", findWindow(&windows, 1).?.id);
}

test "does not guess between unfocused windows" {
    const windows = [_]Window{
        .{ .id = "a", .focused = false, .unreliable_pid = 1 },
        .{ .id = "b", .focused = false, .unreliable_pid = 1 },
    };
    try std.testing.expectEqual(null, findWindow(&windows, 1));
}

test "reads the parent of a process whose name has spaces and parentheses" {
    try std.testing.expectEqual(7, parseParentPid("42 (a) b (c)) S 7 42 42 0"));
}
