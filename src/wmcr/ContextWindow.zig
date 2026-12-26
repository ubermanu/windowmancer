const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const log = std.log.scoped(.ContextWindow);

const Window = @import("Window.zig");
const ContextOutput = @import("ContextOutput.zig");
const Rect = @import("utils").Rect;

// Parent window
window: *Window,
context_output: *ContextOutput,

// Extra state per ContextOutput
mode: Mode = .tiled,
layout_index: ?usize = null,

// For the overlay labels, null means no label
label_group: ?u8 = null,
label_y_offset: i32 = 0,

// We keep track of the tiled dimensions here so we can easily
// transition from tiled to floating while keeping the dimensions
tiled_rect: ?Rect = null,
floating_rect: ?Rect = null,

visibility: Visibility = .visible,

pub fn create(gpa: Allocator, window: *Window, context_output: *ContextOutput) !*@This() {
    const ctx_window = try gpa.create(@This());
    errdefer gpa.destroy(ctx_window);
    ctx_window.* = .{ .window = window, .context_output = context_output };
    try window.context_windows.append(gpa, ctx_window);
    return ctx_window;
}

pub fn destroy(self: *@This(), gpa: Allocator) void {
    for (self.window.context_windows.items, 0..) |cw, i| {
        if (cw == self) {
            _ = self.window.context_windows.orderedRemove(i);
            break;
        }
    }
    gpa.destroy(self);
}

/// The rect that is in effect for the current mode
pub fn rect(self: @This()) ?Rect {
    return switch (self.mode) {
        .tiled => self.tiled_rect,
        .floating => self.floating_rect,
    };
}

pub fn getQuadrant(self: @This(), pointer_x: i32, pointer_y: i32) ?Quadrant {
    var width: i32 = undefined;
    var height: i32 = undefined;
    var x: i32 = undefined;
    var y: i32 = undefined;
    const r = self.rect() orelse return null;
    width = r.width;
    height = r.height;
    x = r.x;
    y = r.y;

    if (pointer_x > x and
        pointer_x <= x + @divTrunc(width, 2) and
        pointer_y > y and
        pointer_y <= y + @divTrunc(height, 2))
    {
        return .nw;
    } else if (pointer_x > x + @divTrunc(width, 2) and
        pointer_x < x + width and
        pointer_y > y and
        pointer_y < y + @divTrunc(height, 2))
    {
        return .ne;
    } else if (pointer_x > x and
        pointer_x < x + @divTrunc(width, 2) and
        pointer_y > y + @divTrunc(height, 2) and
        pointer_y < y + height)
    {
        return .sw;
    } else if (pointer_x >= x + @divTrunc(width, 2) and
        pointer_x < x + width and
        pointer_y >= y + @divTrunc(height, 2) and
        pointer_y < y + height)
    {
        return .se;
    }

    return null;
}

pub fn commit(self: *@This()) void {
    if (self.window.fullscreen) {
        const output = self.context_output.output orelse return;
        self.window.commitFullscreen(output);
    } else {
        self.window.commitExitFullscreen();
        self.window.pending_manage = self.window.pending_manage orelse .{};
        self.window.pending_render = self.window.pending_render orelse .{};
        switch (self.mode) {
            .tiled => {
                self.window.pending_manage.?.width = self.tiled_rect.?.width;
                self.window.pending_manage.?.height = self.tiled_rect.?.height;
                self.window.pending_render.?.x = self.tiled_rect.?.x;
                self.window.pending_render.?.y = self.tiled_rect.?.y;
            },
            .floating => {
                self.window.pending_manage.?.tiled = false;
                // if we don't have floating dimensions, propose 0,0 let's the window
                // choose the dimensions
                self.window.pending_manage.?.width = if (self.floating_rect) |r| r.width else 0;
                self.window.pending_manage.?.height = if (self.floating_rect) |r| r.height else 0;
                self.window.pending_render.?.x = if (self.floating_rect) |r| r.x else null;
                self.window.pending_render.?.y = if (self.floating_rect) |r| r.y else null;
            },
        }
    }

    self.window.pending_render = self.window.pending_render orelse .{};
    self.window.pending_render.?.visibility = switch (self.visibility) {
        .visible, .clipped => .show,
        .occluded, .offscreen => .hide,
    };
    self.window.pending_render.?.clip_box = switch (self.visibility) {
        .clipped => |box| box,
        else => .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    };
}

pub const Mode = enum {
    tiled,
    floating,
};

pub const Visibility = union(enum) {
    visible,
    clipped: Rect,
    occluded,
    offscreen,
};

pub const Quadrant = enum {
    nw,
    ne,
    sw,
    se,
};
