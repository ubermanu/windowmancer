const std = @import("std");
const log = std.log.scoped(.Grid2x2);

const Allocator = std.mem.Allocator;

const Rect = @import("utils").Rect;
const NumberValue = @import("utils").NumberValue;
const WindowStack = @import("../WindowStack.zig");
const WorkspaceWindow = @import("../WorkspaceWindow.zig");

const Layout = @This();

inner_padding: i32 = 10,
outer_padding: i32 = 0,

primary_ratio: f64 = 0.5,
secondary_ratio: f64 = 0.5,

pub fn init(other: Layout) Layout {
    return other;
}

pub fn compute(self: *const Layout, view: *const WindowStack, area: Rect, bw: i32, label_height: i32) void {
    const count = view.tiled_count;
    const op = self.outer_padding + bw;
    const w = @max(0, area.width -| op *| 2);
    const h = @max(0, area.height -| op *| 2);
    const x0 = area.x + op;
    const y0 = area.y + op;

    var it = view.iteratorTiled();
    var i: usize = 0;
    while (it.next()) |ww| : (i += 1) {
        if (count <= 4 or i < 3) {
            ww.label_group = null;
            ww.label_y_offset = 0;
        } else {
            ww.label_group = 0;
            ww.label_y_offset = @intCast((i - 3) * @as(usize, @intCast(label_height)));
        }

        const pad = self.inner_padding + bw;
        const col1_w = @max(0, @as(i32, @round(self.primary_ratio * @as(f64, @floatFromInt(w)))) -| pad);
        const col2_w = @max(0, w -| col1_w -| pad);
        const row1_h = @max(0, @as(i32, @round(self.secondary_ratio * @as(f64, @floatFromInt(h)))) -| pad);
        const row2_h = @max(0, h -| row1_h -| pad);

        // single window
        if (count <= 1) {
            ww.tiled_rect = .{ .x = x0, .y = y0, .width = col1_w, .height = row1_h };
            continue;
        }

        // two windows
        if (count == 2) {
            ww.tiled_rect = if (i == 0)
                .{ .x = x0, .y = y0, .width = col1_w, .height = row1_h }
            else
                .{ .x = x0 + col1_w + pad, .y = y0, .width = col2_w, .height = row1_h };
            continue;
        }

        // three windows
        if (count == 3) {
            ww.tiled_rect = switch (i) {
                0 => .{ .x = x0, .y = y0, .width = col1_w, .height = row1_h },
                1 => .{ .x = x0 + col1_w + pad, .y = y0, .width = col2_w, .height = row1_h },
                else => .{ .x = x0, .y = y0 + row1_h + pad, .width = col1_w, .height = row2_h },
            };
            continue;
        }

        // four or more windows: 2x2 grid
        ww.tiled_rect = switch (i) {
            0 => .{ .x = x0, .y = y0, .width = col1_w, .height = row1_h },
            1 => .{ .x = x0 + col1_w + pad, .y = y0, .width = col2_w, .height = row1_h },
            2 => .{ .x = x0, .y = y0 + row1_h + pad, .width = col1_w, .height = row2_h },
            else => .{ .x = x0 + col1_w + pad, .y = y0 + row1_h + pad, .width = col2_w, .height = row2_h },
        };
    }
}

pub fn resize(self: *Layout, view: *const WindowStack, _: Allocator, gx: i32, gy: i32, _: ?WorkspaceWindow.Quadrant, area: Rect, bw: i32) !void {
    const count = view.tiled_count;
    if (count <= 1) return;

    const focused = view.focusedWorkspaceWindow() orelse return;

    var idx: usize = 0;
    var found = false;
    var it = view.iteratorTiled();
    while (it.next()) |ww| : (idx += 1) {
        if (ww == focused) {
            found = true;
            break;
        }
    }
    if (!found) return;

    const op = self.outer_padding + bw;
    const w = @max(1, area.width -| op *| 2);
    const h = @max(1, area.height -| op *| 2);

    const min_ratio = 0.05;
    const max_ratio = 0.95;

    // Left column vs Right column width adjustment
    if (idx == 0 or idx == 1) {
        self.primary_ratio = std.math.clamp(
            self.primary_ratio + @as(f64, @floatFromInt(gx)) / @as(f64, @floatFromInt(w)),
            min_ratio,
            max_ratio,
        );
    } else {
        self.primary_ratio = std.math.clamp(
            self.primary_ratio - @as(f64, @floatFromInt(gx)) / @as(f64, @floatFromInt(w)),
            min_ratio,
            max_ratio,
        );
    }

    // Top row vs Bottom row height adjustment
    if (idx == 0 or idx == 2) {
        self.secondary_ratio = std.math.clamp(
            self.secondary_ratio + @as(f64, @floatFromInt(gy)) / @as(f64, @floatFromInt(h)),
            min_ratio,
            max_ratio,
        );
    } else {
        self.secondary_ratio = std.math.clamp(
            self.secondary_ratio - @as(f64, @floatFromInt(gy)) / @as(f64, @floatFromInt(h)),
            min_ratio,
            max_ratio,
        );
    }
}

pub fn setParam(self: *Layout, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "primary-ratio")) {
        try NumberValue.setRatioFromString(&self.primary_ratio, value);
    } else if (std.mem.eql(u8, key, "secondary-ratio")) {
        try NumberValue.setRatioFromString(&self.secondary_ratio, value);
    } else if (std.mem.eql(u8, key, "inner-padding")) {
        try NumberValue.setNonNegativeIntFromString(&self.inner_padding, value);
    } else if (std.mem.eql(u8, key, "outer-padding")) {
        try NumberValue.setNonNegativeIntFromString(&self.outer_padding, value);
    } else return error.UnknownLayoutParam;
}
