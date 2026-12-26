const Canvas = @This();

const std = @import("std");
const fcft = @import("fcft");
const pixman = @import("pixman");
const utils = @import("utils");
const Icons = @import("Icons.zig");
const wrap = @import("wrap.zig");
const Rect = utils.Rect;
const Color = utils.Color;
const oom = utils.oom;

/// Logical pixels. Everything is drawn in them, whatever the scale of the output.
width: i32,
height: i32,

gpa: std.mem.Allocator,
icons: Icons,
fonts: std.AutoHashMapUnmanaged(FontKey, *fcft.Font) = .empty,
/// Coverage of the top left corner of a squircle, by radius.
corners: std.AutoHashMapUnmanaged(i32, []const u8) = .empty,
scale: i32 = 1,
pixels: []u32 = &.{},
image: ?*pixman.Image = null,
/// In buffer pixels.
clip_box: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },

const FontKey = struct { size: i32, bold: bool };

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

pub fn init(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) Canvas {
    _ = fcft.init(.auto, false, .warning);
    return .{ .width = 0, .height = 0, .gpa = gpa, .icons = .{ .gpa = gpa, .io = io, .environ = environ } };
}

pub fn deinit(self: *Canvas) void {
    if (self.image) |image| _ = image.unref();
    self.icons.deinit();
    var corners = self.corners.valueIterator();
    while (corners.next()) |mask| self.gpa.free(mask.*);
    self.corners.deinit(self.gpa);
    var fonts = self.fonts.valueIterator();
    while (fonts.next()) |font| font.*.destroy();
    self.fonts.deinit(self.gpa);
    fcft.fini();
}

/// Draws into these premultiplied ARGB pixels from now on: `width * scale` by `height * scale` of them.
pub fn target(self: *Canvas, pixels: []u32, width: i32, height: i32, scale: i32) void {
    if (self.image) |image| _ = image.unref();
    self.image = pixman.Image.createBitsNoClear(.a8r8g8b8, width * scale, height * scale, pixels.ptr, width * scale * 4) orelse oom();
    self.pixels = pixels;
    self.width = width;
    self.height = height;
    self.scale = scale;
    self.unclip();
}

/// Makes everything transparent.
pub fn clear(self: *Canvas) void {
    @memset(self.pixels, 0);
}

/// Fills a box with squircle corners.
pub fn fill(self: *Canvas, box: Rect, radius: i32, color: Color) void {
    const b = self.scaled(box);
    if (b.width <= 0 or b.height <= 0) return;
    const r = cornerRadius(b, radius * self.scale);
    self.fillRect(.{ .x = b.x + r, .y = b.y, .width = b.width - 2 * r, .height = r }, color);
    self.fillRect(.{ .x = b.x, .y = b.y + r, .width = b.width, .height = b.height - 2 * r }, color);
    self.fillRect(.{ .x = b.x + r, .y = b.y + b.height - r, .width = b.width - 2 * r, .height = r }, color);
    self.fillCorners(b, r, r, 0, color);
}

/// Draws the border inside the box.
pub fn stroke(self: *Canvas, box: Rect, radius: i32, line: i32, color: Color) void {
    const b = self.scaled(box);
    if (b.width <= 0 or b.height <= 0 or line <= 0) return;
    const l = line * self.scale;
    if (2 * l >= @min(b.width, b.height)) return self.fill(box, radius, color);
    const r = cornerRadius(b, radius * self.scale);
    const side = @max(r, l);
    self.fillRect(.{ .x = b.x + side, .y = b.y, .width = b.width - 2 * side, .height = l }, color);
    self.fillRect(.{ .x = b.x + side, .y = b.y + b.height - l, .width = b.width - 2 * side, .height = l }, color);
    self.fillRect(.{ .x = b.x, .y = b.y + side, .width = l, .height = b.height - 2 * side }, color);
    self.fillRect(.{ .x = b.x + b.width - l, .y = b.y + side, .width = l, .height = b.height - 2 * side }, color);
    self.fillCorners(b, r, side, l, color);
}

/// Wraps at words, and inside a word that is longer than the line. Returns the size it took.
pub fn text(self: *Canvas, box: Rect, words: []const u8, options: TextOptions) Size {
    const b = self.scaled(box);
    const font = self.fontFor(options.style);
    const line_height = self.lineHeight(font, options) * self.scale;
    const ink: Ink = .init(options.style.color);
    defer ink.deinit();
    const highlight_ink: Ink = .init(if (options.highlight) |h| h.color else options.style.color);
    defer highlight_ink.deinit();

    var lines: wrap.Wrapper(Advance) = .init(.{ .font = font }, words, b.width, options.max_lines);
    var y = b.y;
    var widest: i32 = 0;
    while (lines.next()) |line| : (y += line_height) {
        widest = @max(widest, line.width);
        if (y >= self.clip_box.y + self.clip_box.height or y + line_height <= self.clip_box.y) continue;
        const x = if (options.alignment == .right) b.x + b.width - line.width else b.x;
        const baseline = y + @divFloor(line_height - font.ascent - font.descent, 2) + font.ascent;

        if (options.highlight) |h| {
            const start = std.math.clamp(h.start, line.start, line.end);
            const end = std.math.clamp(h.end, start, line.end);
            const from = x + textWidth(font, words[line.start..start]);
            const width = textWidth(font, words[start..end]);
            self.fillRect(.{ .x = from, .y = y, .width = width, .height = line_height }, h.background);
        }

        var pen = x;
        var i = line.start;
        while (i < line.end) {
            const highlighted = if (options.highlight) |h| i >= h.start and i < h.end else false;
            const codepoint = wrap.decode(words, &i);
            pen += self.drawGlyph(font, codepoint, pen, baseline, if (highlighted) highlight_ink else ink);
        }
        if (line.ellipsis) _ = self.drawGlyph(font, wrap.ellipsis, pen, baseline, ink);
    }
    return self.logicalSize(widest, y - b.y);
}

/// The size that `text` would take in this width.
pub fn measure(self: *Canvas, width: i32, words: []const u8, options: TextOptions) Size {
    const font = self.fontFor(options.style);
    const line_height = self.lineHeight(font, options) * self.scale;
    var lines: wrap.Wrapper(Advance) = .init(.{ .font = font }, words, width * self.scale, options.max_lines);
    var widest: i32 = 0;
    var height: i32 = 0;
    while (lines.next()) |line| : (height += line_height) widest = @max(widest, line.width);
    return self.logicalSize(widest, height);
}

/// Draws the icon of a desktop app, such as "com.mitchellh.ghostty". False when it has none.
pub fn icon(self: *Canvas, app_id: []const u8, x: i32, y: i32, size: i32) bool {
    const side = size * self.scale;
    const source = self.icons.get(app_id, side) orelse return false;
    pixman.Image.composite32(.over, source, null, self.image.?, 0, 0, 0, 0, x * self.scale, y * self.scale, side, side);
    return true;
}

/// Everything drawn until `unclip` stays inside the box. Does not nest.
pub fn clip(self: *Canvas, box: Rect) void {
    self.setClip(intersection(self.scaled(box), self.bounds()));
}

pub fn unclip(self: *Canvas) void {
    self.setClip(self.bounds());
}

fn setClip(self: *Canvas, box: Rect) void {
    self.clip_box = box;
    var region: pixman.Region32 = undefined;
    region.initRect(box.x, box.y, @intCast(box.width), @intCast(box.height));
    defer region.deinit();
    if (!self.image.?.setClipRegion32(&region)) oom();
}

fn bounds(self: *const Canvas) Rect {
    return self.scaled(.{ .x = 0, .y = 0, .width = self.width, .height = self.height });
}

fn scaled(self: *const Canvas, box: Rect) Rect {
    return .{ .x = box.x * self.scale, .y = box.y * self.scale, .width = box.width * self.scale, .height = box.height * self.scale };
}

fn logicalSize(self: *const Canvas, width: i32, height: i32) Size {
    return .{
        .width = std.math.divCeil(i32, width, self.scale) catch unreachable,
        .height = @divExact(height, self.scale),
    };
}

fn intersection(a: Rect, b: Rect) Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return .{
        .x = x,
        .y = y,
        .width = @max(0, @min(a.x + a.width, b.x + b.width) - x),
        .height = @max(0, @min(a.y + a.height, b.y + b.height) - y),
    };
}

fn fillRect(self: *Canvas, rect: Rect, color: Color) void {
    if (rect.width <= 0 or rect.height <= 0) return;
    const ink: Ink = .init(color);
    defer ink.deinit();
    pixman.Image.composite32(.over, ink.image, null, self.image.?, 0, 0, 0, 0, rect.x, rect.y, rect.width, rect.height);
}

fn cornerRadius(box: Rect, radius: i32) i32 {
    return @max(0, @min(radius, @divTrunc(box.width, 2), @divTrunc(box.height, 2)));
}

/// Fills the four squares of `side` pixels in the corners of the box, minus the box inside a border of `line` pixels.
/// A `line` of 0 fills them whole.
fn fillCorners(self: *Canvas, box: Rect, radius: i32, side: i32, line: i32, color: Color) void {
    const outer = self.corner(radius);
    const inner_radius = @max(0, radius - line);
    const inner = self.corner(inner_radius);
    for (0..@intCast(side)) |row| {
        for (0..@intCast(side)) |column| {
            const x: i32 = @intCast(column);
            const y: i32 = @intCast(row);
            const hole = if (line == 0) 0 else cornerCoverage(inner, inner_radius, x - line, y - line);
            const coverage = cornerCoverage(outer, radius, x, y) -| hole;
            if (coverage == 0) continue;
            self.blend(box.x + x, box.y + y, color, coverage);
            self.blend(box.x + box.width - 1 - x, box.y + y, color, coverage);
            self.blend(box.x + x, box.y + box.height - 1 - y, color, coverage);
            self.blend(box.x + box.width - 1 - x, box.y + box.height - 1 - y, color, coverage);
        }
    }
}

fn corner(self: *Canvas, radius: i32) []const u8 {
    const entry = self.corners.getOrPut(self.gpa, radius) catch oom();
    if (!entry.found_existing) {
        const side: usize = @intCast(radius);
        const mask = self.gpa.alloc(u8, side * side) catch oom();
        for (mask, 0..) |*coverage, i| {
            coverage.* = utils.squircle.coverage(@intCast(i % side), @intCast(i / side), 2 * radius, 2 * radius, radius);
        }
        entry.value_ptr.* = mask;
    }
    return entry.value_ptr.*;
}

fn cornerCoverage(mask: []const u8, radius: i32, x: i32, y: i32) u8 {
    if (x < 0 or y < 0) return 0;
    if (x >= radius or y >= radius) return 255;
    return mask[@intCast(y * radius + x)];
}

fn blend(self: *Canvas, x: i32, y: i32, color: Color, coverage: u8) void {
    const c = self.clip_box;
    if (x < c.x or y < c.y or x >= c.x + c.width or y >= c.y + c.height) return;
    const pixel = &self.pixels[@intCast(y * self.width * self.scale + x)];
    const alpha = div255(@as(u32, color.a) * coverage);
    const kept = 255 - alpha;
    var result: u32 = alpha + div255((pixel.* >> 24) * kept);
    for ([_]u8{ color.r, color.g, color.b }, [_]u5{ 16, 8, 0 }) |channel, shift| {
        result = result << 8 | (div255(channel * alpha) + div255((pixel.* >> shift & 0xff) * kept));
    }
    pixel.* = result;
}

fn div255(value: u32) u32 {
    return (value + 127) / 255;
}

const Ink = struct {
    image: *pixman.Image,

    fn init(color: Color) Ink {
        const alpha = @as(u32, color.a) * 257;
        return .{ .image = pixman.Image.createSolidFill(&.{
            .red = @intCast(color.r * alpha / 255),
            .green = @intCast(color.g * alpha / 255),
            .blue = @intCast(color.b * alpha / 255),
            .alpha = @intCast(alpha),
        }) orelse oom() };
    }

    fn deinit(self: Ink) void {
        _ = self.image.unref();
    }
};

fn fontFor(self: *Canvas, style: Style) *fcft.Font {
    const key: FontKey = .{ .size = @as(i32, style.size) * self.scale, .bold = style.bold };
    const entry = self.fonts.getOrPut(self.gpa, key) catch oom();
    if (!entry.found_existing) {
        var buffer: [64]u8 = undefined;
        const attributes = std.fmt.bufPrintSentinel(&buffer, "pixelsize={d}:weight={s}", .{ key.size, if (key.bold) "bold" else "regular" }, 0) catch unreachable;
        var names = [_][*:0]const u8{ "Inconsolata", "monospace" };
        entry.value_ptr.* = fcft.Font.fromName(&names, attributes) catch utils.fatal(.canvas, "no font found", .{});
    }
    return entry.value_ptr.*;
}

/// In logical pixels.
fn lineHeight(self: *const Canvas, font: *const fcft.Font, options: TextOptions) i32 {
    if (options.line_height > 0) return options.line_height;
    return std.math.divCeil(i32, font.height, self.scale) catch unreachable;
}

const Advance = struct {
    font: *fcft.Font,

    pub fn advance(self: Advance, codepoint: u21) i32 {
        const glyph = glyphFor(self.font, codepoint) orelse return 0;
        return glyph.advance.x;
    }
};

fn textWidth(font: *fcft.Font, words: []const u8) i32 {
    var width: i32 = 0;
    var i: usize = 0;
    while (i < words.len) width += (Advance{ .font = font }).advance(wrap.decode(words, &i));
    return width;
}

fn glyphFor(font: *fcft.Font, codepoint: u21) ?*const fcft.Glyph {
    const visible = switch (codepoint) {
        '\t' => ' ',
        0...'\t' - 1, '\t' + 1...0x1f, 0x7f...0x9f => return null,
        0x200b...0x200f, 0x202a...0x202e, 0x2060...0x206f, 0xfe00...0xfe0f, 0xfeff => return null,
        else => codepoint,
    };
    return font.rasterizeCharUtf32(visible, .none) catch null;
}

fn drawGlyph(self: *Canvas, font: *fcft.Font, codepoint: u21, x: i32, baseline: i32, ink: Ink) i32 {
    const glyph = glyphFor(font, codepoint) orelse return 0;
    const source, const mask = if (glyph.is_color_glyph) .{ glyph.pix, null } else .{ ink.image, glyph.pix };
    pixman.Image.composite32(.over, source, mask, self.image.?, 0, 0, 0, 0, x + glyph.x, baseline - glyph.y, glyph.width, glyph.height);
    return glyph.advance.x;
}

const testing = std.testing;

const Sheet = struct {
    environ: std.process.Environ.Map,
    pixels: [200 * 200]u32,
    canvas: Canvas,

    fn init(self: *Sheet, scale: i32) void {
        self.environ = .init(testing.allocator);
        self.canvas = .init(testing.allocator, testing.io, &self.environ);
        self.canvas.target(&self.pixels, @divExact(200, scale), @divExact(200, scale), scale);
        self.canvas.clear();
    }

    fn deinit(self: *Sheet) void {
        self.canvas.deinit();
        self.environ.deinit();
    }

    fn at(self: *const Sheet, x: usize, y: usize) u32 {
        return self.pixels[y * 200 + x];
    }

    fn count(self: *const Sheet, box: Rect, pixel: u32) usize {
        var found: usize = 0;
        for (self.pixels, 0..) |p, i| {
            const x: i32 = @intCast(i % 200);
            const y: i32 = @intCast(i / 200);
            if (p == pixel and x >= box.x and y >= box.y and x < box.x + box.width and y < box.y + box.height) found += 1;
        }
        return found;
    }
};

const white: Color = .{ .r = 255, .g = 255, .b = 255 };
const red: Color = .{ .r = 255, .g = 0, .b = 0 };

test "a fill and a stroke cover the same pixels as the window borders" {
    for ([_]i32{ 1, 2 }) |scale| {
        for ([_][4]i32{ .{ 60, 40, 14, 2 }, .{ 61, 33, 0, 3 }, .{ 30, 20, 99, 1 }, .{ 40, 40, 3, 6 }, .{ 5, 4, 2, 9 } }) |case| {
            const w, const h, const radius, const line = case;
            for ([_]bool{ false, true }) |stroked| {
                var sheet: Sheet = undefined;
                sheet.init(scale);
                defer sheet.deinit();
                const box: Rect = .{ .x = 7, .y = 9, .width = w, .height = h };
                if (stroked) sheet.canvas.stroke(box, radius, line, white) else sheet.canvas.fill(box, radius, white);

                const l = line * scale;
                for (sheet.pixels, 0..) |pixel, i| {
                    const x = @as(i32, @intCast(i % 200)) - 7 * scale;
                    const y = @as(i32, @intCast(i / 200)) - 9 * scale;
                    const outer = utils.squircle.coverage(x, y, w * scale, h * scale, radius * scale);
                    const inner_radius = @max(0, @min(radius * scale, @divTrunc(w * scale, 2), @divTrunc(h * scale, 2)) - l);
                    const inner = if (stroked) utils.squircle.coverage(x - l, y - l, w * scale - 2 * l, h * scale - 2 * l, inner_radius) else 0;
                    try testing.expectEqual(@as(u32, outer -| inner) * 0x01010101, pixel);
                }
            }
        }
    }
}

test "translucent colors add up premultiplied, once per pixel" {
    var sheet: Sheet = undefined;
    sheet.init(1);
    defer sheet.deinit();
    const box: Rect = .{ .x = 0, .y = 0, .width = 100, .height = 100 };
    sheet.canvas.fill(box, 20, .{ .r = 255, .g = 0, .b = 0, .a = 128 });
    for ([_][2]usize{ .{ 50, 50 }, .{ 50, 2 }, .{ 12, 12 } }) |p| try testing.expectEqual(0x80800000, sheet.at(p[0], p[1]));
    sheet.canvas.fill(box, 20, .{ .r = 0, .g = 0, .b = 255, .a = 128 });
    for ([_][2]usize{ .{ 50, 50 }, .{ 50, 2 }, .{ 12, 12 } }) |p| try testing.expectEqual(0xc0400080, sheet.at(p[0], p[1]));
}

test "nothing is drawn outside the clip or the canvas" {
    var sheet: Sheet = undefined;
    sheet.init(1);
    defer sheet.deinit();
    sheet.canvas.clip(.{ .x = 10, .y = 10, .width = 20, .height = 20 });
    sheet.canvas.fill(.{ .x = -50, .y = 5, .width = 65, .height = 1000 }, 14, white);
    _ = sheet.canvas.text(.{ .x = 0, .y = 0, .width = 190, .height = 0 }, "a few words over many lines", .{ .style = .{ .size = 30, .color = white }, .max_lines = 9 });
    try testing.expectEqual(200 * 200 - 20 * 20, sheet.count(.{ .x = 0, .y = 0, .width = 200, .height = 200 }, 0) - sheet.count(.{ .x = 10, .y = 10, .width = 20, .height = 20 }, 0));
    try testing.expectEqual(0xffffffff, sheet.at(10, 20));
    sheet.canvas.clip(.{ .x = 500, .y = 500, .width = 20, .height = 20 });
    sheet.canvas.clear();
    sheet.canvas.fill(.{ .x = 0, .y = 0, .width = 200, .height = 200 }, 14, white);
    try testing.expectEqual(0, sheet.at(100, 100));
    sheet.canvas.unclip();
    sheet.canvas.fill(.{ .x = 0, .y = 0, .width = 200, .height = 200 }, 14, white);
    try testing.expectEqual(0xffffffff, sheet.at(100, 100));
}

test "text takes the measured size, at any scale" {
    for ([_]i32{ 1, 2 }) |scale| {
        var sheet: Sheet = undefined;
        sheet.init(scale);
        defer sheet.deinit();
        const options: TextOptions = .{ .style = .{ .size = 10, .color = white }, .max_lines = 3, .line_height = 15 };
        const words = "one two three four five six seven eight nine ten eleven twelve";
        const size = sheet.canvas.measure(90, words, options);
        try testing.expectEqual(45, size.height);
        try testing.expect(size.width > 60 and size.width <= 90);
        try testing.expectEqual(size, sheet.canvas.text(.{ .x = 0, .y = 0, .width = 90, .height = 45 }, words, options));
        try testing.expectEqual(Size{ .width = 0, .height = 0 }, sheet.canvas.measure(90, "", options));
    }
}

test "text wraps as measure says, at any width and with any option" {
    var sheet: Sheet = undefined;
    sheet.init(1);
    defer sheet.deinit();
    const words = "Fix the login redirect,  averylongwordthatwraps and\nmore \u{e9}\u{65e5} \xff words";
    for (0..200) |width| {
        for ([_]TextOptions{
            .{ .style = .{ .size = 13, .color = white } },
            .{ .style = .{ .size = 17, .bold = true, .color = white }, .max_lines = 4, .alignment = .right },
            .{ .style = .{ .size = 13, .color = white }, .max_lines = 99, .line_height = 9, .highlight = .{ .start = 3, .end = 40, .color = red, .background = white } },
        }) |options| {
            const w: i32 = @intCast(width);
            try testing.expectEqual(sheet.canvas.measure(w, words, options), sheet.canvas.text(.{ .x = 0, .y = 0, .width = w, .height = 1 }, words, options));
        }
    }
}

test "a highlight follows its words over a wrap" {
    var sheet: Sheet = undefined;
    sheet.init(1);
    defer sheet.deinit();
    const words = "one two three";
    const options: TextOptions = .{
        .style = .{ .size = 20, .color = white },
        .max_lines = 2,
        .line_height = 30,
        .highlight = .{ .start = 4, .end = 9, .color = white, .background = red },
    };
    const letter = sheet.canvas.measure(200, "o", options).width;
    _ = sheet.canvas.text(.{ .x = 0, .y = 0, .width = letter * 8, .height = 60 }, words, options);
    const highlighted = 0xffff0000;
    try testing.expectEqual(0, sheet.count(.{ .x = 0, .y = 0, .width = letter * 4, .height = 30 }, highlighted));
    try testing.expect(sheet.count(.{ .x = letter * 4, .y = 0, .width = letter * 3, .height = 30 }, highlighted) > 0);
    try testing.expect(sheet.count(.{ .x = 0, .y = 30, .width = letter * 2, .height = 30 }, highlighted) > 0);
    try testing.expectEqual(0, sheet.count(.{ .x = letter * 2, .y = 30, .width = 200, .height = 30 }, highlighted));
    try testing.expectEqual(0, sheet.count(.{ .x = letter * 7, .y = 0, .width = 200, .height = 30 }, highlighted));
}

test "any text and any highlight range can be drawn" {
    var sheet: Sheet = undefined;
    sheet.init(1);
    defer sheet.deinit();
    const words = "\xff\xc3 é\xf0\x9f\x8e tab\there\r\n\x1b[31m\x00 \u{1f600}\u{fe0f} \u{65e5}\u{672c} e\u{301} \u{e000}";
    for ([_][2]usize{ .{ 0, 99 }, .{ 1, 2 }, .{ 9, 3 }, .{ 500, 900 } }) |range| {
        for ([_]i32{ -10, 0, 40, 200 }) |width| {
            const size = sheet.canvas.text(.{ .x = 0, .y = 0, .width = width, .height = 0 }, words, .{
                .style = .{ .size = 16, .color = white },
                .max_lines = 20,
                .alignment = .right,
                .highlight = .{ .start = range[0], .end = range[1], .color = white, .background = red },
            });
            try testing.expect(size.height > 0);
        }
    }
}
