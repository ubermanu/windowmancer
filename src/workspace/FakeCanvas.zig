//! Stands in for Canvas in tests: every character is half as wide as it is high.
const FakeCanvas = @This();

const std = @import("std");
const Canvas = @import("Canvas.zig");
const theme = @import("theme.zig");
const Rect = @import("utils").Rect;
const Color = @import("utils").Color;

width: i32,
height: i32,
arena: std.heap.ArenaAllocator,
texts: std.ArrayList(Text) = .empty,
fills: std.ArrayList(Rect) = .empty,
icons: std.ArrayList(Rect) = .empty,
clipped: ?Rect = null,

const Text = struct { words: []const u8, box: Rect, options: Canvas.TextOptions, whole: bool };

pub fn init(width: i32, height: i32) FakeCanvas {
    return .{ .width = width, .height = height, .arena = .init(std.testing.allocator) };
}

pub fn deinit(self: *FakeCanvas) void {
    self.arena.deinit();
}

pub fn clear(self: *FakeCanvas) void {
    self.texts = .empty;
    self.fills = .empty;
    self.icons = .empty;
}

pub fn fill(self: *FakeCanvas, box: Rect, radius: i32, _: Color) void {
    std.debug.assert(radius >= 0 and 2 * radius <= @min(box.width, box.height));
    self.fills.append(self.arena.allocator(), self.visible(box)) catch unreachable;
}

pub fn stroke(self: *FakeCanvas, box: Rect, radius: i32, _: i32, color: Color) void {
    self.fill(box, radius, color);
}

pub fn measure(_: *FakeCanvas, width: i32, words: []const u8, options: Canvas.TextOptions) Canvas.Size {
    std.debug.assert(width > 0);
    const advance = options.style.size / 2;
    const count: i32 = @intCast(std.unicode.utf8CountCodepoints(words) catch unreachable);
    const per_line = @max(1, @divFloor(width, advance));
    const lines = @min(options.max_lines, std.math.divCeil(i32, count, per_line) catch unreachable);
    return .{ .width = @min(count, per_line) * advance, .height = lines * options.line_height };
}

pub fn text(self: *FakeCanvas, box: Rect, words: []const u8, options: Canvas.TextOptions) Canvas.Size {
    for (words) |byte| std.debug.assert(!std.ascii.isControl(byte));
    if (options.highlight) |hit| std.debug.assert(hit.start < hit.end and hit.end <= words.len);
    const size = self.measure(box.width, words, options);
    std.debug.assert(size.height <= box.height);
    var full = options;
    full.max_lines = std.math.maxInt(u16);
    self.texts.append(self.arena.allocator(), .{
        .words = self.arena.allocator().dupe(u8, words) catch unreachable,
        .box = self.visible(.{
            .x = if (options.alignment == .right) box.x + box.width - size.width else box.x,
            .y = box.y,
            .width = size.width,
            .height = size.height,
        }),
        .options = options,
        .whole = size.height == self.measure(box.width, words, full).height,
    }) catch unreachable;
    return size;
}

pub fn icon(self: *FakeCanvas, app_id: []const u8, x: i32, y: i32, size: i32) bool {
    if (app_id.len == 0) return false;
    self.icons.append(self.arena.allocator(), .{ .x = x, .y = y, .width = size, .height = size }) catch unreachable;
    return true;
}

pub fn clip(self: *FakeCanvas, box: Rect) void {
    std.debug.assert(self.clipped == null);
    self.clipped = box;
}

pub fn unclip(self: *FakeCanvas) void {
    std.debug.assert(self.clipped != null);
    self.clipped = null;
}

fn visible(self: FakeCanvas, box: Rect) Rect {
    const limit = self.clipped orelse return box;
    const x = @max(box.x, limit.x);
    const y = @max(box.y, limit.y);
    return .{
        .x = x,
        .y = y,
        .width = @max(0, @min(box.x + box.width, limit.x + limit.width) - x),
        .height = @max(0, @min(box.y + box.height, limit.y + limit.height) - y),
    };
}

pub fn find(self: FakeCanvas, words: []const u8) ?Text {
    for (self.texts.items) |item| if (std.mem.eql(u8, item.words, words) and item.box.height > 0) return item;
    return null;
}

pub fn expectText(self: FakeCanvas, words: []const u8) !void {
    if (self.find(words) != null) return;
    std.debug.print("\"{s}\" is not among:\n", .{words});
    for (self.texts.items) |item| std.debug.print("  {s}\n", .{item.words});
    return error.TextNotDrawn;
}

pub fn expectNoText(self: FakeCanvas, words: []const u8) !void {
    try std.testing.expectEqual(null, self.find(words));
}

/// Everything after the dimmed backdrop stays in the panel, and no text covers another.
pub fn expectTidy(self: FakeCanvas) !void {
    const panel = theme.panelBox(self.width, self.height);
    for (self.fills.items[1..]) |box| try expectInside(panel, box);
    for (self.icons.items) |box| try expectInside(panel, box);
    for (self.texts.items, 0..) |one, i| {
        try expectInside(theme.inset(panel, 41, 31), one.box);
        for (self.texts.items[i + 1 ..]) |other| try expectApart(one.box, other.box);
        for (self.icons.items) |box| try expectApart(one.box, box);
    }
}

pub fn expectApart(a: Rect, b: Rect) !void {
    const apart = a.x + a.width <= b.x or b.x + b.width <= a.x or a.y + a.height <= b.y or b.y + b.height <= a.y;
    if (apart or a.height == 0 or b.height == 0) return;
    std.debug.print("{} overlaps {}\n", .{ a, b });
    return error.Overlap;
}

pub fn expectInside(outer: Rect, inner: Rect) !void {
    if (inner.width == 0 or inner.height == 0) return;
    if (inner.x >= outer.x and inner.y >= outer.y and
        inner.x + inner.width <= outer.x + outer.width and
        inner.y + inner.height <= outer.y + outer.height) return;
    std.debug.print("{} leaves {}\n", .{ inner, outer });
    return error.OutsidePanel;
}
