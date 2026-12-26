const std = @import("std");
const fs = std.fs;
const posix = std.posix;
const Allocator = std.mem.Allocator;

const Self = @This();

allocator: Allocator,

socket_path: []const u8,

pub fn init(allocator: Allocator) !Self {
    const wayland_display = std.mem.span(posix.system.getenv("WAYLAND_DISPLAY").?);
    const socket_file = try std.fmt.allocPrint(allocator, "windowmancer-{s}.sock", .{wayland_display});
    defer allocator.free(socket_file);

    const runtime_dir: []const u8 = blk: {
        if (posix.system.getenv("XDG_RUNTIME_DIR")) |dir| {
            const s = std.mem.span(dir);
            break :blk if (s.len > 0) s else "/tmp";
        } else break :blk "/tmp";
    };

    const default_socket_path = try fs.path.join(
        allocator,
        &[_][]const u8{ runtime_dir, socket_file },
    );

    return Self{
        .allocator = allocator,
        .socket_path = default_socket_path,
    };
}

pub fn deinit(self: *Self) void {
    self.allocator.free(self.socket_path);
}
