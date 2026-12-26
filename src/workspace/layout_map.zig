const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const theme = @import("theme.zig");
const text = @import("text.zig");
const Rect = @import("utils").Rect;

pub const Metrics = struct {
    radius: i32,
    inset: i32,
    gap: i32,
    tile_radius: i32,
    padding_x: i32,
    padding_y: i32,
    text_gap: i32,
    size: u16,
    line_height: i32,
    icon: i32,
    icon_gap: i32,

    pub const large: Metrics = .{ .radius = 40, .inset = 10, .gap = 4, .tile_radius = 28, .padding_x = 18, .padding_y = 16, .text_gap = 5, .size = 18, .line_height = 22, .icon = 20, .icon_gap = 8 };
    pub const small: Metrics = .{ .radius = 28, .inset = 7, .gap = 3, .tile_radius = 18, .padding_x = 11, .padding_y = 10, .text_gap = 3, .size = 15, .line_height = 17, .icon = 16, .icon_gap = 6 };
};

pub fn draw(canvas: anytype, arena: Allocator, layout: types.Layout, box: Rect, metrics: Metrics, look: theme.Look) Allocator.Error!void {
    theme.fill(canvas, box, metrics.radius, theme.glass(0.04));
    theme.stroke(canvas, box, metrics.radius, 1, theme.glass(0.20));

    const places = try tiles(arena, layout, theme.inset(box, metrics.inset, metrics.inset));
    var next: usize = 0;
    for (layout.columns) |column| for (column.tiles) |tile| {
        const place = theme.inset(places[next], metrics.gap, metrics.gap);
        next += 1;
        try drawTile(canvas, arena, tile.command, place, metrics, look);
    };
}

fn drawTile(canvas: anytype, arena: Allocator, command: types.Command, box: Rect, metrics: Metrics, look: theme.Look) Allocator.Error!void {
    theme.fill(canvas, box, metrics.tile_radius, theme.raised);
    const room = theme.inset(box, metrics.padding_x, metrics.padding_y);
    if (room.width < metrics.icon or room.height < metrics.line_height) return;

    const app_id = switch (command) {
        .run => look.terminal_app_id,
        .open => look.browser_app_id,
    };
    const icon_y = room.y + @divFloor(metrics.line_height - metrics.icon, 2);
    const shift = if (canvas.icon(app_id, room.x, icon_y, metrics.icon)) metrics.icon + metrics.icon_gap else 0;
    const name: Rect = .{ .x = room.x + shift, .y = room.y, .width = room.width - shift, .height = metrics.line_height };
    _ = theme.write(canvas, name, try appName(arena, app_id), .{
        .style = .{ .size = metrics.size, .bold = true, .color = theme.white },
        .line_height = metrics.line_height,
    });

    const top = metrics.line_height + metrics.text_gap;
    const lines = @divFloor(room.height - top, metrics.line_height);
    if (lines < 1) return;
    _ = theme.write(canvas, .{ .x = room.x, .y = room.y + top, .width = room.width, .height = room.height - top }, try caption(arena, command), .{
        .style = .{ .size = metrics.size, .color = theme.quiet },
        .max_lines = @intCast(lines),
        .line_height = metrics.line_height,
    });
}

fn caption(arena: Allocator, command: types.Command) Allocator.Error![]const u8 {
    const words = try text.clean(arena, command.text());
    return switch (command) {
        .run => if (words.len == 0) "shell" else words,
        .open => for ([_][]const u8{ "https://", "http://" }) |scheme| {
            if (std.mem.cutPrefix(u8, words, scheme)) |rest| break rest;
        } else words,
    };
}

/// "com.mitchellh.ghostty" is "Ghostty" and "google-chrome" is "Google Chrome".
fn appName(arena: Allocator, app_id: []const u8) Allocator.Error![]const u8 {
    const last = if (std.mem.findScalarLast(u8, app_id, '.')) |dot| app_id[dot + 1 ..] else app_id;
    const name = try arena.dupe(u8, try text.clean(arena, last));
    var start = true;
    for (name) |*byte| {
        if (byte.* == '-' or byte.* == '_') byte.* = ' ';
        if (start) byte.* = std.ascii.toUpper(byte.*);
        start = byte.* == ' ';
    }
    return name;
}

/// One box per window, column by column.
pub fn tiles(arena: Allocator, layout: types.Layout, area: Rect) Allocator.Error![]const Rect {
    var boxes: std.ArrayList(Rect) = .empty;
    const widths = try arena.alloc(?u8, layout.columns.len);
    for (widths, layout.columns) |*width, column| width.* = if (column.tiles.len == 0) 0 else column.width;
    const xs = try edges(arena, area.x, area.width, widths);
    for (layout.columns, xs[0..layout.columns.len], xs[1..]) |column, left, right| {
        const heights = try arena.alloc(?u8, column.tiles.len);
        for (heights, column.tiles) |*height, tile| height.* = tile.height;
        const ys = try edges(arena, area.y, area.height, heights);
        for (ys[0..column.tiles.len], ys[1..]) |top, bottom| {
            try boxes.append(arena, .{ .x = left, .y = top, .width = right - left, .height = bottom - top });
        }
    }
    return boxes.items;
}

fn edges(arena: Allocator, start: i32, length: i32, shares: []const ?u8) Allocator.Error![]const i32 {
    var given: f64 = 0;
    var open: f64 = 0;
    for (shares) |share| {
        if (share) |percent| given += @floatFromInt(percent) else open += 1;
    }
    const least_share = 10;
    const rest = if (open == 0) 0 else @max(least_share, (100 - given) / open);
    const total = given + open * rest;

    const out = try arena.alloc(i32, shares.len + 1);
    out[0] = start;
    var used: f64 = 0;
    for (shares, out[1..]) |share, *edge| {
        used += if (share) |percent| @floatFromInt(percent) else rest;
        const part = if (total == 0) 0 else used / total;
        edge.* = start + @as(i32, @round(part * @as(f64, @floatFromInt(length))));
    }
    return out;
}

const testing = std.testing;

fn window(height: ?u8) types.Tile {
    return .{ .command = .{ .run = "x" }, .height = height };
}

test "windows without a share take what is left" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const boxes = try tiles(arena.allocator(), .{ .columns = &.{
        .{ .width = 60, .tiles = &.{window(null)} },
        .{ .tiles = &.{ window(null), window(35) } },
    } }, .{ .x = 10, .y = 20, .width = 1000, .height = 100 });
    try testing.expectEqualSlices(Rect, &.{
        .{ .x = 10, .y = 20, .width = 600, .height = 100 },
        .{ .x = 610, .y = 20, .width = 400, .height = 65 },
        .{ .x = 610, .y = 85, .width = 400, .height = 35 },
    }, boxes);
}

test "any shares stay inside the area" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const boxes = try tiles(arena.allocator(), .{ .columns = &.{
        .{ .width = 255, .tiles = &.{ window(255), window(null), window(0) } },
        .{ .width = null, .tiles = &.{window(0)} },
        .{ .tiles = &.{} },
    } }, .{ .x = 0, .y = 0, .width = 300, .height = 200 });
    try testing.expectEqual(4, boxes.len);
    for (boxes) |box| {
        try testing.expect(box.width >= 0 and box.height >= 0);
        try testing.expect(box.x + box.width <= 300 and box.y + box.height <= 200);
    }
    try testing.expect(boxes[3].width > 0);
    try testing.expectEqual(0, (try tiles(arena.allocator(), .{ .columns = &.{} }, boxes[0])).len);
}

test "names and captions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("Ghostty", try appName(a, "com.mitchellh.ghostty"));
    try testing.expectEqualStrings("Google Chrome", try appName(a, "google-chrome"));
    try testing.expectEqualStrings("", try appName(a, ""));
    try testing.expectEqualStrings("localhost:8080", try caption(a, .{ .open = "http://localhost:8080" }));
    try testing.expectEqualStrings("shell", try caption(a, .{ .run = "" }));
}
