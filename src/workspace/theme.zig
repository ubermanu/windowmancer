const std = @import("std");
const Allocator = std.mem.Allocator;
const Canvas = @import("Canvas.zig");
const Clock = @import("dates.zig").Clock;
const Rect = @import("utils").Rect;
const Color = @import("utils").Color;

/// What both screens need to know about the user.
pub const Look = struct {
    accent: Color,
    terminal_app_id: []const u8,
    browser_app_id: []const u8,
    home: []const u8,
    clock: Clock,
    /// `folders.short`
    short: *const fn (arena: Allocator, path: []const u8, home: []const u8) Allocator.Error![]const u8,
};

pub const white: Color = .{ .r = 0xff, .g = 0xff, .b = 0xff };
pub const black: Color = .{ .r = 0, .g = 0, .b = 0 };
pub const quiet: Color = .{ .r = 0xd0, .g = 0xd0, .b = 0xd0 };
pub const placeholder: Color = .{ .r = 0xbd, .g = 0xbd, .b = 0xbd };
pub const problem: Color = .{ .r = 0xff, .g = 0x99, .b = 0xa4 };
pub const raised = glass(0.10);
const surface: Color = .{ .r = 0x2c, .g = 0x2c, .b = 0x2c };
const panel: Color = .{ .r = 0x2c, .g = 0x2c, .b = 0x2c, .a = 0xf0 };
const dim: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0x73 };

pub fn glass(alpha: f32) Color {
    return .{ .r = 0xff, .g = 0xff, .b = 0xff, .a = @round(alpha * 255) };
}

pub const field_height = 54;
pub const field_gap = 20;
pub const list_radius = 24;

pub const Shades = struct {
    fill: Color,
    /// Text on `fill`.
    ink: Color,
    /// The accent as a line or text on the panel.
    line: Color,

    pub fn init(accent: Color) Shades {
        const fill_color: Color = .{ .r = accent.r, .g = accent.g, .b = accent.b };
        const base = channels(surface);
        const start = channels(fill_color);
        var line = start;
        var step: f64 = 0;
        while (step <= 20 and contrast(line, base) < 4.5) : (step += 1) {
            for (&line, start) |*mixed, value| mixed.* = value + (1 - value) * step / 20;
        }
        return .{
            .fill = fill_color,
            .ink = if (contrast(start, channels(white)) >= 4.5) white else black,
            .line = .{ .r = @round(line[0] * 255), .g = @round(line[1] * 255), .b = @round(line[2] * 255) },
        };
    }

    fn channels(color: Color) [3]f64 {
        return .{ @as(f64, color.r) / 255, @as(f64, color.g) / 255, @as(f64, color.b) / 255 };
    }

    fn luminance(color: [3]f64) f64 {
        var sum: f64 = 0;
        for (color, [_]f64{ 0.2126, 0.7152, 0.0722 }) |value, weight| {
            sum += weight * if (value <= 0.04045) value / 12.92 else std.math.pow(f64, (value + 0.055) / 1.055, 2.4);
        }
        return sum;
    }

    fn contrast(a: [3]f64, b: [3]f64) f64 {
        const x = luminance(a);
        const y = luminance(b);
        return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
    }
};

pub fn panelBox(width: i32, height: i32) Rect {
    return inset(.{ .x = 0, .y = 0, .width = width, .height = height }, 44, 30);
}

pub const Halves = struct { left: Rect, right: Rect };

pub fn halves(width: i32, height: i32, left_width: i32, gap: i32) Halves {
    const content = inset(panelBox(width, height), 41, 31);
    const left = @min(left_width, @divFloor(content.width, 2));
    return .{
        .left = .{ .x = content.x, .y = content.y, .width = left, .height = content.height },
        .right = .{
            .x = content.x + left + gap,
            .y = content.y,
            .width = @max(0, content.width - left - gap),
            .height = content.height,
        },
    };
}

pub fn inset(box: Rect, x: i32, y: i32) Rect {
    return .{ .x = box.x + x, .y = box.y + y, .width = @max(0, box.width - 2 * x), .height = @max(0, box.height - 2 * y) };
}

pub fn contains(box: Rect, x: i32, y: i32) bool {
    return x >= box.x and y >= box.y and x < box.x + box.width and y < box.y + box.height;
}

pub fn drawPanel(canvas: anytype) void {
    canvas.clear();
    canvas.fill(.{ .x = 0, .y = 0, .width = canvas.width, .height = canvas.height }, 0, dim);
    const box = panelBox(canvas.width, canvas.height);
    fill(canvas, box, 46, panel);
    stroke(canvas, box, 46, 1, glass(0.16));
}

pub fn fill(canvas: anytype, box: Rect, radius: i32, color: Color) void {
    if (box.width <= 0 or box.height <= 0) return;
    canvas.fill(box, fitRadius(box, radius), color);
}

pub fn stroke(canvas: anytype, box: Rect, radius: i32, line: i32, color: Color) void {
    if (box.width <= 2 * line or box.height <= 2 * line) return;
    canvas.stroke(box, fitRadius(box, radius), line, color);
}

fn fitRadius(box: Rect, radius: i32) i32 {
    return @min(radius, @divFloor(@min(box.width, box.height), 2));
}

pub fn write(canvas: anytype, box: Rect, words: []const u8, options: Canvas.TextOptions) Canvas.Size {
    if (words.len == 0 or box.width <= 0 or box.height <= 0) return .{ .width = 0, .height = 0 };
    return canvas.text(box, words, options);
}

/// The width of the words on one line.
pub fn naturalWidth(canvas: anytype, words: []const u8, options: Canvas.TextOptions) i32 {
    if (words.len == 0) return 0;
    const rounding = 1;
    return canvas.measure(1 << 20, words, options).width + rounding;
}

pub fn Button(comptime Kind: type) type {
    return struct {
        kind: Kind,
        label: []const u8,
        primary: bool,
        box: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },

        const Self = @This();

        fn options(self: Self, shades: Shades) Canvas.TextOptions {
            return .{
                .style = .{ .size = 20, .bold = self.primary, .color = if (self.primary) shades.ink else white },
                .max_lines = 4,
                .line_height = 26,
            };
        }

        pub fn width(self: Self, canvas: anytype, shades: Shades, padding: i32) i32 {
            return naturalWidth(canvas, self.label, self.options(shades)) + 2 * padding;
        }

        pub fn height(self: Self, canvas: anytype, shades: Shades, padding: i32, least: i32) i32 {
            const room = @max(1, self.box.width - 2 * padding);
            return @max(least, canvas.measure(room, self.label, self.options(shades)).height + 20);
        }

        pub fn draw(self: Self, canvas: anytype, shades: Shades, padding: i32) void {
            fill(canvas, self.box, 20, if (self.primary) shades.fill else raised);
            const text_options = self.options(shades);
            const room = inset(self.box, padding, 0);
            const taken = canvas.measure(@max(1, room.width), self.label, text_options).height;
            const top = @divFloor(@max(0, room.height - taken), 2);
            _ = write(canvas, .{ .x = room.x, .y = room.y + top, .width = room.width, .height = room.height - top }, self.label, text_options);
        }
    };
}

test "the default accent keeps white text and gets a lighter line" {
    const shades: Shades = .init(.{ .r = 0x00, .g = 0x78, .b = 0xd4 });
    try std.testing.expectEqual(white, shades.ink);
    try std.testing.expectEqual(Color{ .r = 0x00, .g = 0x78, .b = 0xd4 }, shades.fill);
    try std.testing.expect(shades.line.r > 0);
    try std.testing.expect(Shades.contrast(Shades.channels(shades.line), Shades.channels(surface)) >= 4.45);
}

test "a bright accent takes black text and stays as it is" {
    const yellow: Color = .{ .r = 0xff, .g = 0xd0, .b = 0x40 };
    const shades: Shades = .init(yellow);
    try std.testing.expectEqual(black, shades.ink);
    try std.testing.expectEqual(yellow, shades.line);
}

test "a black accent still gives a readable line" {
    const shades: Shades = .init(black);
    try std.testing.expect(Shades.contrast(Shades.channels(shades.line), Shades.channels(surface)) >= 4.45);
}
