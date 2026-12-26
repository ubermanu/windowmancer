const List = @This();

const std = @import("std");
const theme = @import("theme.zig");
const Rect = @import("utils").Rect;

/// First visible row.
top: usize = 0,
/// Set to bring the selected row back into view.
reveal: bool = true,
wheel: i32 = 0,

const wheel_step = 15;

pub const Row = struct { index: usize, box: Rect };

/// `rows` has `count: usize` and `fn height(self, index: usize) i32`.
pub fn place(self: *List, arena: std.mem.Allocator, area: Rect, selected: usize, rows: anytype) std.mem.Allocator.Error![]const Row {
    if (rows.count == 0) return &.{};
    if (self.reveal) self.top = std.math.clamp(self.top, firstWith(selected, area.height, rows), selected);
    self.reveal = false;
    self.top = @min(self.top, firstWith(rows.count - 1, area.height, rows));

    var placed: std.ArrayList(Row) = .empty;
    var y = area.y;
    for (self.top..rows.count) |index| {
        if (y >= area.y + area.height) break;
        const height = rows.height(index);
        try placed.append(arena, .{ .index = index, .box = .{ .x = area.x, .y = y, .width = area.width, .height = height } });
        y += height;
    }
    return placed.items;
}

/// The first row from which `last` is still whole.
fn firstWith(last: usize, room: i32, rows: anytype) usize {
    var used = rows.height(last);
    var first = last;
    while (first > 0) : (first -= 1) {
        used += rows.height(first - 1);
        if (used > room) break;
    }
    return first;
}

pub fn scroll(self: *List, amount: i32) bool {
    self.wheel +|= amount;
    const steps = @divTrunc(self.wheel, wheel_step);
    self.wheel -= steps * wheel_step;
    const distance = @abs(steps);
    self.top = if (steps < 0) self.top -| distance else self.top +| distance;
    return steps != 0;
}

pub fn at(placed: []const Row, area: Rect, x: i32, y: i32) ?usize {
    if (!theme.contains(area, x, y)) return null;
    for (placed) |row| if (theme.contains(row.box, x, y)) return row.index;
    return null;
}

const Even = struct {
    count: usize,

    fn height(_: Even, _: usize) i32 {
        return 50;
    }
};

test "the list scrolls only as far as the selection needs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const area: Rect = .{ .x = 0, .y = 10, .width = 100, .height = 120 };
    const rows: Even = .{ .count = 10 };
    var list: List = .{};
    try std.testing.expectEqual(3, (try list.place(arena.allocator(), area, 1, rows)).len);
    try std.testing.expectEqual(0, list.top);
    list.reveal = true;
    _ = try list.place(arena.allocator(), area, 2, rows);
    try std.testing.expectEqual(1, list.top);
    list.reveal = true;
    _ = try list.place(arena.allocator(), area, 0, rows);
    try std.testing.expectEqual(0, list.top);
}

test "the wheel moves away from the selection and stops at both ends" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const area: Rect = .{ .x = 0, .y = 0, .width = 100, .height = 100 };
    const rows: Even = .{ .count = 10 };
    var list: List = .{};
    _ = try list.place(arena.allocator(), area, 0, rows);
    try std.testing.expect(!list.scroll(7));
    try std.testing.expect(list.scroll(8));
    _ = try list.place(arena.allocator(), area, 0, rows);
    try std.testing.expectEqual(1, list.top);
    _ = list.scroll(std.math.maxInt(i32));
    _ = try list.place(arena.allocator(), area, 0, rows);
    try std.testing.expectEqual(8, list.top);
    _ = list.scroll(std.math.minInt(i32));
    try std.testing.expectEqual(0, list.top);
}
