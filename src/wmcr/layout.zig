const std = @import("std");

const Stacktile = @import("layouts/Stacktile.zig");
const Monocle = @import("layouts/Monocle.zig");
const Columns = @import("layouts/Columns.zig");
const Scrolling = @import("layouts/Scrolling.zig");
const Grid2x2 = @import("layouts/Grid2x2.zig");

pub const Layouts = struct {
    stacktile: Stacktile,
    monocle: Monocle,
    columns: Columns,
    scrolling: Scrolling,
    @"2x2": Grid2x2,

    pub fn setParam(self: *Layouts, layout: Layout, key: []const u8, value: []const u8) !void {
        switch (layout) {
            inline else => |tag| try @field(self, @tagName(tag)).setParam(key, value),
        }
    }
};

pub const Layout = std.meta.FieldEnum(Layouts);
