const std = @import("std");
const posix = std.posix;
const log = std.log.scoped(.utils);

pub const globber = @import("globber.zig");
pub const squircle = @import("squircle.zig");
pub const flags = @import("flags.zig");

/// Same as std.process.fatal() but with scoped log
pub fn fatal(comptime scope: anytype, comptime format: []const u8, args: anytype) noreturn {
    std.log.scoped(scope).err(format, args);
    std.process.exit(1);
}

pub fn oom() noreturn {
    std.process.fatal("out of memory", .{});
}

pub fn u8To32(val: u8) u32 {
    return @as(u32, val) * 16843009;
}

pub fn u8To16(val: u8) u16 {
    return @as(u16, val) * 257;
}

pub const Rect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 0xff,

    /// Parses 0xRRGGBB or 0xRRGGBBAA.
    pub fn parse(s: []const u8) !Color {
        if (s.len < 2 or s[0] != '0' or (s[1] != 'x' and s[1] != 'X'))
            return error.InvalidValue;
        const hex = s[2..];
        return switch (hex.len) {
            6 => .{
                .r = try std.fmt.parseUnsigned(u8, hex[0..2], 16),
                .g = try std.fmt.parseUnsigned(u8, hex[2..4], 16),
                .b = try std.fmt.parseUnsigned(u8, hex[4..6], 16),
            },
            8 => .{
                .r = try std.fmt.parseUnsigned(u8, hex[0..2], 16),
                .g = try std.fmt.parseUnsigned(u8, hex[2..4], 16),
                .b = try std.fmt.parseUnsigned(u8, hex[4..6], 16),
                .a = try std.fmt.parseUnsigned(u8, hex[6..8], 16),
            },
            else => error.InvalidValue,
        };
    }

    pub fn premultiplied(self: Color) Color {
        return .{
            .r = scale(self.r, self.a),
            .g = scale(self.g, self.a),
            .b = scale(self.b, self.a),
            .a = self.a,
        };
    }

    fn scale(channel: u8, alpha: u8) u8 {
        return @intCast(@as(u16, channel) * alpha / 255);
    }
};

test "premultiplying scales the channels by alpha" {
    const translucent: Color = .{ .r = 0xff, .g = 0x80, .b = 0x00, .a = 0x40 };
    try std.testing.expectEqual(Color{ .r = 0x40, .g = 0x20, .b = 0x00, .a = 0x40 }, translucent.premultiplied());
}

test "premultiplying keeps an opaque color and clears a transparent one" {
    const opaque_color: Color = .{ .r = 0xd9, .g = 0x77, .b = 0x57 };
    try std.testing.expectEqual(opaque_color, opaque_color.premultiplied());
    const transparent: Color = .{ .r = 0xff, .g = 0xff, .b = 0xff, .a = 0 };
    try std.testing.expectEqual(Color{ .r = 0, .g = 0, .b = 0, .a = 0 }, transparent.premultiplied());
}

pub const NumberValue = union(enum) {
    abs: f32,
    inc: f32,
    dec: f32,

    fn parse(s: []const u8) !@This() {
        if (s.len == 0) return error.InvalidValue;
        if (s[0] == '+') return .{ .inc = std.fmt.parseFloat(f32, s[1..]) catch return error.InvalidValue };
        if (s[0] == '-') return .{ .dec = std.fmt.parseFloat(f32, s[1..]) catch return error.InvalidValue };
        return .{ .abs = std.fmt.parseFloat(f32, s) catch return error.InvalidValue };
    }

    fn applyIntFromString(current: i32, s: []const u8) !i32 {
        const v = try parse(s);
        return switch (v) {
            .abs => |f| @round(f),
            .inc => |f| current + @as(i32, @round(f)),
            .dec => |f| current - @as(i32, @round(f)),
        };
    }

    pub fn setIntFromString(ptr: *i32, s: []const u8) !void {
        ptr.* = try applyIntFromString(ptr.*, s);
    }

    /// Rejects the whole change if it would go below 0
    pub fn setNonNegativeIntFromString(ptr: *i32, s: []const u8) !void {
        const new = try applyIntFromString(ptr.*, s);
        if (new < 0) return error.InvalidValue;
        ptr.* = new;
    }

    pub fn setRatioFromString(ptr: *f64, s: []const u8) !void {
        const v = try parse(s);
        const new: f64 = switch (v) {
            .abs => |f| @as(f64, f),
            .inc => |f| ptr.* + @as(f64, f),
            .dec => |f| ptr.* - @as(f64, f),
        };
        if (new < 0 or new > 1) return error.InvalidValue;
        ptr.* = new;
    }
};

extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

// Borrowed and modified from river-classic
// https://codeberg.org/river/river-classic/src/commit/d72408df18310d5945147d485fe4bb66eef043d3/river/process.zig
pub fn spawnProcess(cmd: []const []const u8) void {
    const pid = posix.system.fork();
    if (pid < 0) {
        return log.err("Failed to fork \"{s}\": {d}", .{ cmd[0], pid });
    }

    if (pid == 0) {
        cleanupChild();

        const argv = std.heap.c_allocator.allocSentinel(?[*:0]const u8, cmd.len, null) catch posix.system.exit(1);
        for (cmd, 0..) |arg, i| argv[i] = (std.heap.c_allocator.dupeSentinel(u8, arg, 0) catch posix.system.exit(1)).ptr;

        const pid2 = posix.system.fork();
        if (pid2 == 0) {
            _ = execvp(argv[0].?, argv.ptr);
            posix.system.exit(1);
        }
        posix.system.exit(if (pid2 < 0) 1 else 0);
    }

    _ = posix.system.waitpid(pid, null, 0);
}

// Borrowed and modified from river-classic
// https://codeberg.org/river/river-classic/src/commit/d72408df18310d5945147d485fe4bb66eef043d3/river/process.zig
fn cleanupChild() void {
    _ = posix.system.setsid();
    if (posix.system.sigprocmask(posix.SIG.SETMASK, &posix.sigemptyset(), null) < 0) unreachable;

    const sig_dfl = posix.Sigaction{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.PIPE, &sig_dfl, null);
}

/// Adapted from std log.zig
pub fn defaultLog(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    var buffer: [64]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer).terminal();
    defer std.debug.unlockStderr();
    return defaultLogFileTerminal(level, scope, format, args, stderr) catch {};
}

/// Adapted from std log.zig
fn defaultLogFileTerminal(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
    t: std.Io.Terminal,
) std.Io.Writer.Error!void {
    t.setColor(switch (level) {
        .err => .red,
        .warn => .yellow,
        .info => .green,
        .debug => .magenta,
    }) catch {};
    t.setColor(.bold) catch {};
    try t.writer.writeAll(level.asText());
    t.setColor(.reset) catch {};
    t.setColor(.dim) catch {};
    t.setColor(.bold) catch {};
    if (scope != .default) {
        try t.writer.print("({s}.{t})", .{ "windowmancer", scope });
    } else {
        try t.writer.print("({s})", .{"windowmancer"});
    }
    try t.writer.writeAll(": ");
    t.setColor(.reset) catch {};
    try t.writer.print(format ++ "\n", args);
}
