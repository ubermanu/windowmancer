const Canvas = @This();

const std = @import("std");
const Rect = @import("utils").Rect;
const Color = @import("utils").Color;

/// Logical pixels. Everything is drawn in them, whatever the scale of the output.
width: i32,
height: i32,

pub const Style = struct {
    size: u16,
    bold: bool = false,
    color: Color,
};

pub const Highlight = struct {
    /// Byte range in the text.
    start: usize,
    end: usize,
    color: Color,
    background: Color,
};

pub const TextOptions = struct {
    style: Style,
    /// Text that does not fit in this many lines ends with an ellipsis.
    max_lines: u16 = 1,
    /// 0 takes the natural height of the font.
    line_height: i32 = 0,
    alignment: enum { left, right } = .left,
    highlight: ?Highlight = null,
};

pub const Size = struct { width: i32, height: i32 };

pub fn clear(self: *Canvas) void {
    _ = self;
    @panic("not implemented");
}

/// Fills a box with squircle corners.
pub fn fill(self: *Canvas, box: Rect, radius: i32, color: Color) void {
    _ = .{ self, box, radius, color };
    @panic("not implemented");
}

/// Draws the border inside the box.
pub fn stroke(self: *Canvas, box: Rect, radius: i32, line: i32, color: Color) void {
    _ = .{ self, box, radius, line, color };
    @panic("not implemented");
}

/// Wraps at words, and inside a word that is longer than the line. Returns the size it took.
pub fn text(self: *Canvas, box: Rect, words: []const u8, options: TextOptions) Size {
    _ = .{ self, box, words, options };
    @panic("not implemented");
}

/// The size that `text` would take in this width.
pub fn measure(self: *Canvas, width: i32, words: []const u8, options: TextOptions) Size {
    _ = .{ self, width, words, options };
    @panic("not implemented");
}

/// Draws the icon of a desktop app, such as "com.mitchellh.ghostty". False when it has none.
pub fn icon(self: *Canvas, app_id: []const u8, x: i32, y: i32, size: i32) bool {
    _ = .{ self, app_id, x, y, size };
    @panic("not implemented");
}

/// Everything drawn until `unclip` stays inside the box. Does not nest.
pub fn clip(self: *Canvas, box: Rect) void {
    _ = .{ self, box };
    @panic("not implemented");
}

pub fn unclip(self: *Canvas) void {
    _ = self;
    @panic("not implemented");
}
