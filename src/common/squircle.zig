const std = @import("std");

const samples = 4;

/// How much of the pixel at (x, y) lies inside a width by height box with squircle corners, from 0 to 255
pub fn coverage(x: i32, y: i32, width: i32, height: i32, radius: i32) u8 {
    if (x < 0 or y < 0 or x >= width or y >= height) return 0;

    const r = @min(radius, @divTrunc(width, 2), @divTrunc(height, 2));
    const from_side = @min(x, width - 1 - x);
    const from_top = @min(y, height - 1 - y);
    if (from_side >= r or from_top >= r) return 255;

    var inside: u32 = 0;
    for (0..samples) |i| {
        for (0..samples) |j| {
            const u = distanceToCenter(from_side, i, r);
            const v = distanceToCenter(from_top, j, r);
            if (u * u * u * u + v * v * v * v <= 1) inside += 1;
        }
    }
    return @intCast(inside * 255 / (samples * samples));
}

/// 0 at the center of the corner, 1 at the edge of the box
fn distanceToCenter(pixel: i32, sample: usize, radius: i32) f32 {
    const r: f32 = @floatFromInt(radius);
    const offset = (@as(f32, @floatFromInt(sample)) + 0.5) / samples;
    return (r - @as(f32, @floatFromInt(pixel)) - offset) / r;
}

const testing = std.testing;

test "a zero radius fills the whole box" {
    try testing.expectEqual(255, coverage(0, 0, 100, 50, 0));
    try testing.expectEqual(255, coverage(99, 49, 100, 50, 0));
}

test "nothing is drawn outside the box" {
    try testing.expectEqual(0, coverage(-1, 10, 100, 50, 14));
    try testing.expectEqual(0, coverage(100, 10, 100, 50, 14));
    try testing.expectEqual(0, coverage(10, 50, 100, 50, 14));
}

test "the four corners are cut the same way" {
    for (0..14) |i| {
        for (0..14) |j| {
            const x: i32 = @intCast(i);
            const y: i32 = @intCast(j);
            const expected = coverage(x, y, 100, 50, 14);
            try testing.expectEqual(expected, coverage(99 - x, y, 100, 50, 14));
            try testing.expectEqual(expected, coverage(x, 49 - y, 100, 50, 14));
            try testing.expectEqual(expected, coverage(99 - x, 49 - y, 100, 50, 14));
        }
    }
    try testing.expectEqual(0, coverage(0, 0, 100, 50, 14));
}

test "a squircle cuts less than a round corner" {
    // A circle of radius 14 leaves this pixel out
    try testing.expectEqual(255, coverage(3, 3, 100, 50, 14));
}

test "a radius larger than the box still fills its center" {
    try testing.expectEqual(255, coverage(5, 5, 10, 10, 1000));
    try testing.expectEqual(0, coverage(0, 0, 40, 40, 1000));
}
