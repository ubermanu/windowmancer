const std = @import("std");
const log = std.log.scoped(.Stacktile);

const Allocator = std.mem.Allocator;

const Rect = @import("utils").Rect;
const NumberValue = @import("utils").NumberValue;
const WindowStack = @import("../WindowStack.zig");
const WorkspaceWindow = @import("../WorkspaceWindow.zig");

const Layout = @This();

const Overflow = enum { stack, split };

inner_padding: i32 = 10,
outer_padding: i32 = 0,

primary_ratio: f64 = 0.5,
secondary_ratio: f64 = 0.5,
overflow: Overflow = .stack,

pub fn init(other: Layout) Layout {
    return other;
}

pub fn compute(self: *const Layout, view: *const WindowStack, area: Rect, bw: i32, label_height: i32) void {
    const count = view.tiled_count;
    const split = self.overflow == .split and count > 3;
    const op = self.outer_padding + bw;
    const w = @max(0, area.width -| op *| 2);
    const h = @max(0, area.height -| op *| 2);
    const x0 = area.x + op;
    const y0 = area.y + op;

    var it = view.iteratorTiled();
    var i: usize = 0;
    while (it.next()) |ww| : (i += 1) {
        if (count <= 3 or i < 2 or split) {
            ww.label_group = null;
            ww.label_y_offset = 0;
        } else {
            ww.label_group = 0;
            ww.label_y_offset = @intCast((i - 2) * @as(usize, @intCast(label_height)));
        }

        // single window: fullscreen
        if (count <= 1) {
            ww.tiled_rect = .{ .x = x0, .y = y0, .width = w, .height = h };
            continue;
        }

        const pad = self.inner_padding + bw;
        const primary_w = @max(0, @as(i32, @round(self.primary_ratio * @as(f64, @floatFromInt(w)))) -| pad);
        const secondary_w = @max(0, w -| primary_w -| pad);

        // two windows: split left/right
        if (count == 2) {
            ww.tiled_rect = if (i == 0)
                .{ .x = x0, .y = y0, .width = primary_w, .height = h }
            else
                .{ .x = x0 + primary_w + pad, .y = y0, .width = secondary_w, .height = h };
            continue;
        }

        if (split and i > 0) {
            const rows: i32 = @intCast(count - 1);
            const row: i32 = @intCast(i - 1);
            const total_h = @max(0, h -| pad *| (rows - 1));
            const top = @divTrunc(total_h * row, rows);
            const bottom = @divTrunc(total_h * (row + 1), rows);
            ww.tiled_rect = .{
                .x = x0 + primary_w + pad,
                .y = y0 + top + pad * row,
                .width = secondary_w,
                .height = bottom - top,
            };
            continue;
        }

        const secondary_h = @max(0, @as(i32, @round(self.secondary_ratio * @as(f64, @floatFromInt(h)))) -| pad);
        const remainder_h = @max(0, h -| secondary_h -| pad);

        // three or more windows
        ww.tiled_rect = if (i == 0)
            // primary: left, full height
            .{ .x = x0, .y = y0, .width = primary_w, .height = h }
        else if (i == 1)
            // secondary: top-right
            .{ .x = x0 + primary_w + pad, .y = y0, .width = secondary_w, .height = secondary_h }
        else
            // rest stacked at bottom-right
            .{ .x = x0 + primary_w + pad, .y = y0 + secondary_h + pad, .width = secondary_w, .height = remainder_h };
    }
}

pub fn resize(self: *Layout, view: *const WindowStack, _: Allocator, gx: i32, gy: i32, _: ?WorkspaceWindow.Quadrant, area: Rect, bw: i32) !void {
    const count = view.tiled_count;
    if (count <= 1) return;
    const split = self.overflow == .split and count > 3;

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

    if (idx == 0) {
        // primary
        self.primary_ratio = std.math.clamp(
            self.primary_ratio + @as(f64, @floatFromInt(gx)) / @as(f64, @floatFromInt(w)),
            min_ratio,
            max_ratio,
        );
    } else if (idx == 1) {
        // secondary
        self.primary_ratio = std.math.clamp(
            self.primary_ratio - @as(f64, @floatFromInt(gx)) / @as(f64, @floatFromInt(w)),
            min_ratio,
            max_ratio,
        );
        if (count >= 3 and !split) {
            self.secondary_ratio = std.math.clamp(
                self.secondary_ratio + @as(f64, @floatFromInt(gy)) / @as(f64, @floatFromInt(h)),
                min_ratio,
                max_ratio,
            );
        }
    } else {
        // remainder
        self.primary_ratio = std.math.clamp(
            self.primary_ratio - @as(f64, @floatFromInt(gx)) / @as(f64, @floatFromInt(w)),
            min_ratio,
            max_ratio,
        );
        if (!split) {
            self.secondary_ratio = std.math.clamp(
                self.secondary_ratio - @as(f64, @floatFromInt(gy)) / @as(f64, @floatFromInt(h)),
                min_ratio,
                max_ratio,
            );
        }
    }
}

pub fn setParam(self: *Layout, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "primary-ratio")) {
        try NumberValue.setRatioFromString(&self.primary_ratio, value);
    } else if (std.mem.eql(u8, key, "secondary-ratio")) {
        try NumberValue.setRatioFromString(&self.secondary_ratio, value);
    } else if (std.mem.eql(u8, key, "overflow")) {
        self.overflow = std.meta.stringToEnum(Overflow, value) orelse return error.InvalidValue;
    } else if (std.mem.eql(u8, key, "inner-padding")) {
        try NumberValue.setNonNegativeIntFromString(&self.inner_padding, value);
    } else if (std.mem.eql(u8, key, "outer-padding")) {
        try NumberValue.setNonNegativeIntFromString(&self.outer_padding, value);
    } else return error.UnknownLayoutParam;
}
