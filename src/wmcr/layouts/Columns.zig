const std = @import("std");
const log = std.log.scoped(.Columns);
const Allocator = std.mem.Allocator;

const Rect = @import("utils").Rect;
const NumberValue = @import("utils").NumberValue;
const WindowStack = @import("../WindowStack.zig");
const WorkspaceWindow = @import("../WorkspaceWindow.zig");

const Layout = @This();

outer_padding: i32 = 0,
inner_padding: i32 = 10,

pub fn init(other: Layout) Layout {
    return other;
}

pub fn compute(self: Layout, view: *const WindowStack, area: Rect, bw: i32, _: i32) void {
    const op = self.outer_padding + bw;
    const ip = self.inner_padding + bw;

    var n: i32 = 0;
    var count_it = view.iteratorColumns();
    while (count_it.next()) |_| n += 1;
    if (n == 0) return;

    const avail_w = @max(0, area.width - op * 2 - ip * (n - 1));
    const default_w = @divTrunc(avail_w, n);
    const h = @max(0, area.height - op * 2);

    var total_weight: i32 = 0;
    var weight_it = view.iteratorColumns();
    while (weight_it.next()) |column| total_weight += column.width orelse default_w;

    var x = area.x + op;
    var remaining_w: i32 = avail_w;
    var remaining_weight = total_weight;
    var it = view.iteratorColumns();
    while (it.next()) |column| {
        const weight = column.width orelse default_w;
        const col_w: i32 = if (remaining_weight > 0)
            @round(@as(f32, @floatFromInt(remaining_w)) * @as(f32, @floatFromInt(weight)) / @as(f32, @floatFromInt(remaining_weight)))
        else
            0;

        var count: i32 = 0;
        var total_row_weight: f32 = 0;
        var count_wit = column.windows();
        while (count_wit.next()) |w| {
            count += 1;
            total_row_weight += w.height_weight;
        }

        var y = area.y + op;
        var remaining_h: i32 = @max(0, h - ip * (count - 1));
        var remaining_row_weight = total_row_weight;
        var wit = column.windows();
        while (wit.next()) |w| {
            const win_h: i32 = if (remaining_row_weight > 0)
                @round(@as(f32, @floatFromInt(remaining_h)) * w.height_weight / remaining_row_weight)
            else
                0;

            w.ww.tiled_rect = .{ .x = x, .y = y, .width = col_w, .height = win_h };
            w.ww.label_group = null;
            w.ww.label_y_offset = 0;

            y += win_h + ip;
            remaining_h -= win_h;
            remaining_row_weight -= w.height_weight;
        }

        x += col_w + ip;
        remaining_w -= col_w;
        remaining_weight -= weight;
    }
}

pub fn resize(self: Layout, view: *WindowStack, gpa: Allocator, gx: i32, gy: i32, anchor: ?WorkspaceWindow.Quadrant, area: Rect, bw: i32) !void {
    const op = self.outer_padding + bw;
    const ip = self.inner_padding + bw;
    const h = @max(0, area.height - op * 2);

    if (gx != 0) blk: {
        const focused_tag = view.focusedColumnTag() orelse break :blk;

        // trade width with neighbour
        const prefer_right = if (anchor) |a| switch (a) {
            .ne, .se => true,
            .nw, .sw => false,
        } else true;

        const preferred = if (prefer_right) view.nextColumnTag() else view.previousColumnTag();
        const fallback = if (prefer_right) view.previousColumnTag() else view.nextColumnTag();
        const target_tag = preferred orelse fallback orelse break :blk;

        var n: i32 = 0;
        var count_it = view.iteratorColumns();
        while (count_it.next()) |_| n += 1;
        if (n == 0) break :blk;

        const avail_w = @max(0, area.width - op * 2 - ip * (n - 1));
        const default_w = @divTrunc(avail_w, n);

        const focused_w = view.columnWidth(focused_tag) orelse default_w;
        const target_w = view.columnWidth(target_tag) orelse default_w;

        const min_w: i32 = 20;
        var delta = gx;
        var new_focused = focused_w + delta;
        var new_target = target_w - delta;

        if (new_focused < min_w) {
            delta = min_w - focused_w;
            new_focused = min_w;
            new_target = target_w - delta;
        }
        if (new_target < min_w) {
            delta = target_w - min_w;
            new_target = min_w;
            new_focused = focused_w + delta;
        }

        try view.setColumnWidth(gpa, focused_tag, new_focused);
        try view.setColumnWidth(gpa, target_tag, new_target);
    }

    if (gy != 0) view.resizeWeight(gy, h, anchor);
}

pub const Dimension = enum { width, height };

/// Unlike `resize`, leaves the other windows alone: the layout stretches the shares to fill the area.
pub fn setShare(self: Layout, view: *WindowStack, gpa: Allocator, dimension: Dimension, percent: f32, area: Rect, bw: i32) !void {
    switch (dimension) {
        .height => view.setHeightShare(percent / 100),
        .width => {
            var gaps: i32 = -1;
            var it = view.iteratorColumns();
            while (it.next()) |_| gaps += 1;
            const available = @max(0, area.width - (self.outer_padding + bw) * 2 - (self.inner_padding + bw) * gaps);
            const width: i32 = @round(@as(f32, @floatFromInt(available)) * percent / 100);
            if (view.focusedColumnTag()) |tag| try view.setColumnWidth(gpa, tag, width);
        },
    }
}

pub fn setParam(self: *Layout, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "outer-padding")) {
        try NumberValue.setNonNegativeIntFromString(&self.outer_padding, value);
    } else if (std.mem.eql(u8, key, "inner-padding")) {
        try NumberValue.setNonNegativeIntFromString(&self.inner_padding, value);
    } else return error.UnknownLayoutParam;
}
