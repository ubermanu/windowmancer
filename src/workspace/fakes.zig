const std = @import("std");
const theme = @import("theme.zig");

pub const now = 1798286400; // Saturday 2026-12-26 12:00 UTC

pub const look: theme.Look = .{
    .accent = .{ .r = 0x00, .g = 0x78, .b = 0xd4 },
    .terminal_app_id = "com.mitchellh.ghostty",
    .browser_app_id = "chrome",
    .home = "/home/ada",
    .clock = .{ .now = now },
    .short = short,
};

fn short(arena: std.mem.Allocator, path: []const u8, home: []const u8) std.mem.Allocator.Error![]const u8 {
    return arena.print("~{s}", .{std.mem.cutPrefix(u8, path, home) orelse return path});
}

pub fn repeat(comptime words: []const u8, comptime times: usize) *const [words.len * times]u8 {
    return &Repeated(words, times).text;
}

fn Repeated(comptime words: []const u8, comptime times: usize) type {
    return struct {
        const text = blk: {
            @setEvalBranchQuota(10 * times + 1000);
            var out: [words.len * times]u8 = undefined;
            for (0..times) |i| @memcpy(out[i * words.len ..][0..words.len], words);
            break :blk out;
        };
    };
}
