const std = @import("std");
const log = std.log.scoped(.Monocle);

const Rect = @import("utils").Rect;
const NumberValue = @import("utils").NumberValue;
const WindowStack = @import("../WindowStack.zig");

const Layout = @This();

outer_padding: i32 = 0,

pub fn init(other: Layout) Layout {
    return other;
}

pub fn compute(self: Layout, view: *const WindowStack, area: Rect, bw: i32, label_height: i32) void {
    const op = self.outer_padding + bw;
    const rect = Rect{
        .x = area.x + op,
        .y = area.y + op,
        .width = @max(0, area.width -| op *| 2),
        .height = @max(0, area.height -| op *| 2),
    };
    var it = view.iteratorTiled();
    var i: usize = 0;
    while (it.next()) |cw| : (i += 1) {
        cw.tiled_rect = rect;
        cw.label_group = 0;
        cw.label_y_offset = @intCast(i * @as(usize, @intCast(label_height)));
    }
}

pub fn setParam(self: *Layout, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "outer-padding")) {
        try NumberValue.setNonNegativeIntFromString(&self.outer_padding, value);
    } else return error.UnknownLayoutParam;
}
