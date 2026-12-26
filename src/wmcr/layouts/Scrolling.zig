const std = @import("std");
const log = std.log.scoped(.Scrolling);
const Allocator = std.mem.Allocator;

const Rect = @import("utils").Rect;
const NumberValue = @import("utils").NumberValue;
const WindowStack = @import("../WindowStack.zig");
const WorkspaceWindow = @import("../WorkspaceWindow.zig");

const Layout = @This();

// State to compare between compute() to determine if the focused window needs
// to be scrolled back into the visible viewport
const FocusState = struct {
    ww: ?*WorkspaceWindow = null,

    requests: u32 = 0,

    x0: ?i32 = null,

    // true if the viewport has to follow the focus
    fn follows(self: FocusState, last: FocusState) bool {
        if (self.ww != last.ww or self.requests != last.requests) return true;
        const x0 = self.x0 orelse return false;
        const last_x0 = last.x0 orelse return false;
        return x0 != last_x0;
    }
};

outer_padding: i32 = 0,
inner_padding: i32 = 10,
// 0 means half of output
default_width: i32 = 0,
// scroll offset, 0 is always the left edge of the first window
offset: i32 = 0,

last_focus: FocusState = .{},

pub fn init(other: Layout) Layout {
    return other;
}

pub fn compute(self: *Layout, view: *const WindowStack, area: Rect, bw: i32, _: i32) void {
    const op = self.outer_padding + bw;
    const ip = self.inner_padding + bw;
    const avail_w = @max(0, area.width - op * 2);
    const h = @max(1, area.height - op * 2);
    const default_w = if (self.default_width > 0)
        self.default_width
    else
        @divTrunc(area.width, 2);

    const focused = view.focusedWorkspaceWindow();

    var focused_x0: ?i32 = null;
    var focused_x1: i32 = 0;
    var x: i32 = 0;
    var locate_it = view.iteratorColumns();
    while (locate_it.next()) |column| {
        const col_w = column.width orelse default_w;

        if (focused) |f| {
            var wit = column.windows();
            while (wit.next()) |w| {
                if (w.ww == f) {
                    focused_x0 = x;
                    focused_x1 = x + col_w;
                }
            }
        }

        x += col_w + ip;
    }

    const focus: FocusState = .{ .ww = focused, .requests = view.focus_requests, .x0 = focused_x0 };
    const follow_focus = focus.follows(self.last_focus);
    self.last_focus = focus;

    if (follow_focus) {
        if (focused_x0) |x0| {
            if (x0 < self.offset) {
                self.offset = x0;
            } else if (focused_x1 > self.offset + avail_w) {
                self.offset = focused_x1 - avail_w;
            }
        }
    }

    var col_x: i32 = 0;
    var place_it = view.iteratorColumns();
    while (place_it.next()) |column| {
        const col_w = column.width orelse default_w;
        const rect_x = area.x + op + col_x - self.offset;

        var count: i32 = 0;
        var total_weight: f32 = 0;
        var count_wit = column.windows();
        while (count_wit.next()) |w| {
            count += 1;
            total_weight += w.height_weight;
        }

        var y = area.y + op;
        var remaining_h: i32 = @max(0, h - ip * (count - 1));
        var remaining_weight = total_weight;
        var wit = column.windows();
        while (wit.next()) |w| {
            const win_h: i32 = if (remaining_weight > 0)
                @round(@as(f32, @floatFromInt(remaining_h)) * w.height_weight / remaining_weight)
            else
                0;

            w.ww.tiled_rect = .{ .x = rect_x, .y = y, .width = col_w, .height = win_h };
            w.ww.label_group = null;
            w.ww.label_y_offset = 0;

            y += win_h + ip;
            remaining_h -= win_h;
            remaining_weight -= w.height_weight;
        }

        col_x += col_w + ip;
    }
}

pub fn resize(self: *Layout, view: *WindowStack, gpa: Allocator, gx: i32, gy: i32, anchor: ?WorkspaceWindow.Quadrant, area: Rect, bw: i32) !void {
    const op = self.outer_padding + bw;

    if (gx != 0) {
        if (view.focusedColumnTag()) |tag| {
            const default_w = if (self.default_width > 0) self.default_width else @divTrunc(area.width, 2);
            const current = view.columnWidth(tag) orelse default_w;

            const new_w = @max(20, current + gx);
            try view.setColumnWidth(gpa, tag, new_w);

            const grabbed_west = if (anchor) |a| switch (a) {
                .nw, .sw => true,
                .ne, .se => false,
            } else false;
            if (grabbed_west) self.offset += new_w - current;
        }
    }

    if (gy != 0) {
        const h = @max(1, area.height - op * 2);
        view.resizeWeight(gy, h, anchor);
    }
}

pub fn scroll(self: *Layout, dx: i32, _: i32) void {
    self.offset -= dx;
}

pub fn setParam(self: *Layout, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "offset")) {
        try NumberValue.setIntFromString(&self.offset, value);
    } else if (std.mem.eql(u8, key, "default-width")) {
        try NumberValue.setNonNegativeIntFromString(&self.default_width, value);
    } else if (std.mem.eql(u8, key, "inner-padding")) {
        try NumberValue.setNonNegativeIntFromString(&self.inner_padding, value);
    } else if (std.mem.eql(u8, key, "outer-padding")) {
        try NumberValue.setNonNegativeIntFromString(&self.outer_padding, value);
    } else return error.UnknownLayoutParam;
}
