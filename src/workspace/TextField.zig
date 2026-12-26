const TextField = @This();

const std = @import("std");
const Canvas = @import("Canvas.zig");
const Key = @import("Surface.zig").Key;
const theme = @import("theme.zig");
const isContinuation = @import("text.zig").isContinuation;
const Rect = @import("utils").Rect;
const Color = @import("utils").Color;

buffer: [1024]u8 = undefined,
len: usize = 0,
cursor: usize = 0,

pub const Change = enum { none, cursor, text };

pub fn value(self: *const TextField) []const u8 {
    return self.buffer[0..self.len];
}

pub fn query(self: *const TextField) []const u8 {
    return std.mem.trim(u8, self.value(), " ");
}

pub fn clear(self: *TextField) void {
    self.len = 0;
    self.cursor = 0;
}

pub fn key(self: *TextField, name: Key.Name) Change {
    return switch (name) {
        .text => |words| self.insert(words),
        .left => self.move(self.before(self.cursor)),
        .right => self.move(self.after(self.cursor)),
        .home => self.move(0),
        .end => self.move(self.len),
        .backspace => self.remove(self.before(self.cursor), self.cursor),
        .delete => self.remove(self.cursor, self.after(self.cursor)),
        .delete_word => self.remove(self.wordStart(), self.cursor),
        else => .none,
    };
}

fn insert(self: *TextField, words: []const u8) Change {
    if (words.len == 0 or self.len + words.len > self.buffer.len) return .none;
    if (!std.unicode.utf8ValidateSlice(words)) return .none;
    for (words) |byte| if (std.ascii.isControl(byte)) return .none;
    const tail = self.buffer[self.cursor..self.len];
    @memmove(self.buffer[self.cursor + words.len ..][0..tail.len], tail);
    @memcpy(self.buffer[self.cursor..][0..words.len], words);
    self.len += words.len;
    self.cursor += words.len;
    return .text;
}

fn remove(self: *TextField, start: usize, end: usize) Change {
    if (start == end) return .none;
    const tail = self.buffer[end..self.len];
    @memmove(self.buffer[start..][0..tail.len], tail);
    self.len -= end - start;
    self.cursor = start;
    return .text;
}

fn move(self: *TextField, to: usize) Change {
    if (to == self.cursor) return .none;
    self.cursor = to;
    return .cursor;
}

fn before(self: *const TextField, at: usize) usize {
    var i = at -| 1;
    while (i > 0 and isContinuation(self.buffer[i])) i -= 1;
    return i;
}

fn after(self: *const TextField, at: usize) usize {
    var i = @min(self.len, at + 1);
    while (i < self.len and isContinuation(self.buffer[i])) i += 1;
    return i;
}

fn wordStart(self: *const TextField) usize {
    var i = self.cursor;
    while (i > 0 and isSeparator(self.buffer[i - 1])) i -= 1;
    while (i > 0 and !isSeparator(self.buffer[i - 1])) i -= 1;
    return i;
}

fn isSeparator(byte: u8) bool {
    return byte == ' ' or byte == '/';
}

pub fn draw(self: *const TextField, canvas: anytype, box: Rect, hint: []const u8, line: Color) void {
    theme.fill(canvas, box, theme.list_radius, theme.glass(0.06));
    theme.stroke(canvas, box, theme.list_radius, 2, line);

    const line_height = 32;
    const caret_width = 2;
    const room = theme.inset(box, 20, @divFloor(box.height - line_height, 2));
    const options: Canvas.TextOptions = .{
        .style = .{ .size = 26, .bold = true, .color = if (self.len == 0) theme.placeholder else theme.white },
        .line_height = line_height,
    };

    var start: usize = 0;
    var caret = self.width(canvas, start, options);
    while (caret > room.width - caret_width and start < self.cursor) {
        start = self.after(start);
        caret = self.width(canvas, start, options);
    }
    _ = theme.write(canvas, room, if (self.len == 0) hint else self.buffer[start..self.len], options);
    theme.fill(canvas, .{ .x = room.x + caret, .y = room.y + 2, .width = caret_width, .height = line_height - 4 }, 0, theme.white);
}

/// Measured with a mark behind it, because a canvas may ignore spaces at the end.
fn width(self: *const TextField, canvas: anytype, start: usize, options: Canvas.TextOptions) i32 {
    if (start == self.cursor) return 0;
    var marked: [1025]u8 = undefined;
    const words = self.buffer[start..self.cursor];
    @memcpy(marked[0..words.len], words);
    marked[words.len] = '|';
    return theme.naturalWidth(canvas, marked[0 .. words.len + 1], options) - theme.naturalWidth(canvas, "|", options);
}

fn typed(words: []const u8) TextField {
    var field: TextField = .{};
    _ = field.key(.{ .text = words });
    return field;
}

const expectText = std.testing.expectEqualStrings;

test "text goes in at the cursor" {
    var field = typed("ac");
    try std.testing.expectEqual(.cursor, field.key(.left));
    try std.testing.expectEqual(.text, field.key(.{ .text = "é" }));
    try expectText("aéc", field.value());
    try std.testing.expectEqual(.text, field.key(.backspace));
    try expectText("ac", field.value());
    try std.testing.expectEqual(.text, field.key(.delete));
    try expectText("a", field.value());
    try std.testing.expectEqual(.none, field.key(.delete));
}

test "home and end move the cursor" {
    var field = typed("bc");
    _ = field.key(.home);
    _ = field.key(.{ .text = "a" });
    _ = field.key(.end);
    _ = field.key(.{ .text = "d" });
    try expectText("abcd", field.value());
}

test "deleting a word stops at spaces and slashes" {
    var field = typed("~/Code/feed tools");
    _ = field.key(.delete_word);
    try expectText("~/Code/feed ", field.value());
    _ = field.key(.delete_word);
    try expectText("~/Code/", field.value());
    _ = field.key(.delete_word);
    try expectText("~/", field.value());
}

test "bad or endless input changes nothing" {
    var field: TextField = .{};
    try std.testing.expectEqual(.none, field.key(.{ .text = "\x1b" }));
    try std.testing.expectEqual(.none, field.key(.{ .text = "\xff" }));
    try std.testing.expectEqual(.none, field.key(.{ .text = "" }));
    try std.testing.expectEqual(.none, field.key(.backspace));
    for (0..2000) |_| _ = field.key(.{ .text = "a" });
    try std.testing.expectEqual(1024, field.value().len);
}

test "the caret stays in the field" {
    const FakeCanvas = @import("FakeCanvas.zig");
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    var field: TextField = .{};
    for (0..300) |_| _ = field.key(.{ .text = "é" });
    const box: Rect = .{ .x = 100, .y = 100, .width = 400, .height = 54 };
    field.draw(&canvas, box, "", theme.white);
    const caret = canvas.fills.items[canvas.fills.items.len - 1];
    try std.testing.expect(caret.x > 400 and caret.x + caret.width <= box.x + box.width);
}
