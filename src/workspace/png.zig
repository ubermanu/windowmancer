const std = @import("std");
const flate = std.compress.flate;

pub const Image = struct {
    width: usize,
    height: usize,
    /// Premultiplied ARGB.
    pixels: []u32,

    pub fn deinit(self: Image, gpa: std.mem.Allocator) void {
        gpa.free(self.pixels);
    }
};

const signature = "\x89PNG\r\n\x1a\n";
const max_side = 4096;

const ColorType = enum(u8) {
    gray = 0,
    rgb = 2,
    palette = 3,
    gray_alpha = 4,
    rgba = 6,

    fn channels(self: ColorType) usize {
        return switch (self) {
            .gray, .palette => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
    }
};

const Header = struct {
    width: usize,
    height: usize,
    depth: u8,
    color: ColorType,

    fn parse(data: []const u8) !Header {
        if (data.len != 13) return error.InvalidPng;
        const width = std.mem.readInt(u32, data[0..4], .big);
        const height = std.mem.readInt(u32, data[4..8], .big);
        if (width == 0 or height == 0 or width > max_side or height > max_side) return error.InvalidPng;
        const color = std.enums.fromInt(ColorType, data[9]) orelse return error.InvalidPng;
        const depth = data[8];
        const valid = switch (depth) {
            1, 2, 4 => color == .gray or color == .palette,
            8 => true,
            16 => color != .palette,
            else => false,
        };
        if (!valid) return error.InvalidPng;
        if (data[12] != 0) return error.InterlacedPng;
        return .{ .width = width, .height = height, .depth = depth, .color = color };
    }
};

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) !Image {
    if (!std.mem.startsWith(u8, bytes, signature)) return error.InvalidPng;
    var header: ?Header = null;
    var palette: []const u8 = &.{};
    var transparency: []const u8 = &.{};
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(gpa);

    var rest = bytes[signature.len..];
    while (rest.len >= 12) {
        const len = std.mem.readInt(u32, rest[0..4], .big);
        if (len > rest.len - 12) return error.InvalidPng;
        const kind = rest[4..8];
        const data = rest[8..][0..len];
        rest = rest[12 + len ..];
        if (std.mem.eql(u8, kind, "IHDR")) header = try .parse(data);
        if (std.mem.eql(u8, kind, "PLTE")) palette = data;
        if (std.mem.eql(u8, kind, "tRNS")) transparency = data;
        if (std.mem.eql(u8, kind, "IDAT")) try compressed.appendSlice(gpa, data);
        if (std.mem.eql(u8, kind, "IEND")) break;
    }
    const h = header orelse return error.InvalidPng;

    const bits = h.color.channels() * h.depth;
    const stride = (h.width * bits + 7) / 8;
    const raw = try gpa.alloc(u8, (stride + 1) * h.height);
    defer gpa.free(raw);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var input: std.Io.Reader = .fixed(compressed.items);
    var inflate: flate.Decompress = .init(&input, .zlib, window);
    inflate.reader.readSliceAll(raw) catch return error.InvalidPng;
    try unfilter(raw, stride, @max(1, bits / 8));

    const pixels = try gpa.alloc(u32, h.width * h.height);
    errdefer gpa.free(pixels);
    for (0..h.height) |y| {
        const row = raw[y * (stride + 1) + 1 ..][0..stride];
        for (pixels[y * h.width ..][0..h.width], 0..) |*pixel, x| {
            pixel.* = try readPixel(h, row, x, palette, transparency);
        }
    }
    return .{ .width = h.width, .height = h.height, .pixels = pixels };
}

fn unfilter(raw: []u8, stride: usize, step: usize) !void {
    var start: usize = 0;
    while (start < raw.len) : (start += stride + 1) {
        const filter = raw[start];
        const row = raw[start + 1 ..][0..stride];
        const above: ?[]const u8 = if (start == 0) null else raw[start - stride ..][0..stride];
        for (row, 0..) |*byte, i| {
            const left = if (i >= step) row[i - step] else 0;
            const up = if (above) |a| a[i] else 0;
            const corner = if (above != null and i >= step) above.?[i - step] else 0;
            byte.* +%= switch (filter) {
                0 => 0,
                1 => left,
                2 => up,
                3 => @intCast((@as(u16, left) + up) / 2),
                4 => paeth(left, up, corner),
                else => return error.InvalidPng,
            };
        }
    }
}

fn paeth(left: u8, up: u8, corner: u8) u8 {
    const estimate = @as(i32, left) + up - corner;
    const to_left = @abs(estimate - left);
    const to_up = @abs(estimate - up);
    const to_corner = @abs(estimate - corner);
    if (to_left <= to_up and to_left <= to_corner) return left;
    return if (to_up <= to_corner) up else corner;
}

fn readPixel(h: Header, row: []const u8, x: usize, palette: []const u8, transparency: []const u8) !u32 {
    const channels = h.color.channels();
    var samples: [4]u16 = undefined;
    for (samples[0..channels], x * channels..) |*sample, i| sample.* = switch (h.depth) {
        8 => row[i],
        16 => std.mem.readInt(u16, row[i * 2 ..][0..2], .big),
        else => |depth| blk: {
            const shift: u3 = @intCast(8 - depth - (i * depth) % 8);
            const mask = (@as(u16, 1) << @intCast(depth)) - 1;
            break :blk (row[i * depth / 8] >> shift) & mask;
        },
    };

    if (h.color == .palette) {
        const index = samples[0];
        if (index * 3 + 3 > palette.len) return error.InvalidPng;
        const alpha = if (index < transparency.len) transparency[index] else 255;
        return premultiply(palette[index * 3 ..][0..3].*, alpha);
    }

    const colors = if (channels < 3) @as(usize, 1) else 3;
    const alpha = if (channels == colors)
        @as(u8, if (isTransparent(samples[0..colors], transparency)) 0 else 255)
    else
        toByte(samples[colors], h.depth);
    var rgb: [3]u8 = undefined;
    for (&rgb, 0..) |*out, i| out.* = toByte(samples[if (colors == 1) 0 else i], h.depth);
    return premultiply(rgb, alpha);
}

fn isTransparent(samples: []const u16, transparency: []const u8) bool {
    if (transparency.len != samples.len * 2) return false;
    for (samples, 0..) |sample, i| {
        if (sample != std.mem.readInt(u16, transparency[i * 2 ..][0..2], .big)) return false;
    }
    return true;
}

fn toByte(sample: u16, depth: u8) u8 {
    const max = (@as(u32, 1) << @intCast(depth)) - 1;
    return @intCast((@as(u32, sample) * 255 + max / 2) / max);
}

fn premultiply(rgb: [3]u8, alpha: u8) u32 {
    var pixel: u32 = alpha;
    for (rgb) |channel| pixel = pixel << 8 | (@as(u32, channel) * alpha + 127) / 255;
    return pixel;
}

const testing = std.testing;

/// 6x5, one row for each of the five filters, over two IDAT chunks.
const rgba_png = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x06\x00\x00\x00\x05\x08\x06\x00\x00\x00\x66\x58\x9d\xe6\x00\x00\x00\x07\x49\x44\x41\x54\x78\xda\x5d\xcb\xad\x0d\x80\xcd\x0d\x2b\x02\x00\x00\x00\x58\x49\x44\x41\x54\x30\x00\x05\xe1\xe3\xc7\xd4\x36\x4d\x48\x53\x83\xa8\xc0\x60\x98\x84\x21\x30\x6c\x80\xc4\xb1\x06\x86\x49\x30\xac\x01\x1b\x74\x02\x78\x20\x11\x9f\xba\x1c\xc0\xdd\xc0\xd9\xc3\x3e\xc1\xb6\xc2\x72\xc0\x98\xd1\xbd\xc1\x5c\x7f\xb9\x02\x74\x46\xac\x04\x89\xd2\x52\x30\x30\x3b\x6f\x93\xf3\x95\x04\xa9\x25\xa6\xf2\x3b\xd0\x81\x0e\x74\x10\x3f\x0f\x84\x0c\x16\x90\x04\xdd\x83\xea\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";
/// 3x2, 4 bits, palette of red, transparent green and blue.
const palette_png = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x03\x00\x00\x00\x02\x04\x03\x00\x00\x00\x6f\x5a\x7b\x29\x00\x00\x00\x09\x50\x4c\x54\x45\xff\x00\x00\x00\xff\x00\x00\x00\xff\x2d\x4a\xcd\x8a\x00\x00\x00\x02\x74\x52\x4e\x53\xff\x00\xe5\xb7\x30\x4a\x00\x00\x00\x07\x49\x44\x41\x54\x78\xda\x63\x60\x54\x60\x54\xa2\x8e\xf8\x99\x00\x00\x00\x07\x49\x44\x41\x54\xbc\x0f\x00\x01\xaf\x01\x23\x8e\x31\x71\x2e\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";
/// 2x1, 16 bits, with 0x8000 marked as transparent.
const gray_png = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x02\x00\x00\x00\x01\x10\x00\x00\x00\x00\x81\xd9\xfc\x15\x00\x00\x00\x02\x74\x52\x4e\x53\x80\x00\x4d\x10\x55\x73\x00\x00\x00\x07\x49\x44\x41\x54\x78\xda\x63\xf8\xff\xbf\x81\xff\x4e\x7c\xd8\x00\x00\x00\x06\x49\x44\x41\x54\x01\x00\x07\xfe\x02\x7f\x2b\xab\xa2\x29\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";

test "undoes every filter and premultiplies" {
    const image = try decode(testing.allocator, rgba_png);
    defer image.deinit(testing.allocator);
    try testing.expectEqual(6, image.width);
    try testing.expectEqual(5, image.height);
    for (image.pixels, 0..) |pixel, i| {
        const x: u8 = @intCast(i % 6);
        const y: u8 = @intCast(i / 6);
        try testing.expectEqual(premultiply(.{ x * 40, y * 50, x * y * 9 }, 255 - x * 30), pixel);
    }
}

test "reads a palette with transparency" {
    const image = try decode(testing.allocator, palette_png);
    defer image.deinit(testing.allocator);
    const red, const none, const blue = .{ 0xffff0000, 0, 0xff0000ff };
    try testing.expectEqualSlices(u32, &.{ red, none, blue, blue, none, red }, image.pixels);
}

test "reads 16 bit gray with a transparent shade" {
    const image = try decode(testing.allocator, gray_png);
    defer image.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 0xffffffff, 0 }, image.pixels);
}

test "refuses a cut or damaged file without crashing" {
    for (0..rgba_png.len - 12) |len| {
        if (decode(testing.allocator, rgba_png[0..len])) |image| {
            image.deinit(testing.allocator);
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..5000) |_| {
        var damaged = rgba_png[0..].*;
        for (0..3) |_| damaged[random.uintLessThan(usize, damaged.len)] = random.int(u8);
        if (decode(testing.allocator, &damaged)) |image| image.deinit(testing.allocator) else |_| {}
    }
}
