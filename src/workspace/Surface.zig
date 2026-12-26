const std = @import("std");
const Canvas = @import("Canvas.zig");

pub const Key = struct {
    name: Name,
    shift: bool = false,

    pub const Name = union(enum) {
        escape,
        enter,
        up,
        down,
        left,
        right,
        home,
        end,
        page_up,
        page_down,
        tab,
        backspace,
        delete,
        /// Ctrl+Backspace or Ctrl+W.
        delete_word,
        /// Printable UTF-8, composed by xkb. Valid during the call only.
        text: []const u8,
    };
};

pub const Next = enum { nothing, redraw, close };

pub const Options = struct {
    namespace: [:0]const u8,
    /// Readable when the screen has new data. Surface empties it, then calls `woken`.
    wake_fd: ?std.posix.fd_t = null,
};

/// Covers the focused output, takes the keyboard, and returns once the screen answers `close`
/// or the compositor closes the surface. The surface is gone from the output by then.
///
/// `screen` is a pointer to a struct with:
///   fn draw(self, canvas: *Canvas) void
///   fn key(self, key: Key) Next           repeats while the key is held
///   fn click(self, x: i32, y: i32) Next
///   fn scroll(self, x: i32, y: i32, amount: i32) Next
///   fn woken(self) Next
pub fn run(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, screen: anytype, options: Options) !void {
    _ = .{ gpa, io, environ, screen, options, Canvas };
    @panic("not implemented");
}
