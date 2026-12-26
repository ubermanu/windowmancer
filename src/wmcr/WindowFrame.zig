const std = @import("std");
const Allocator = std.mem.Allocator;

const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const Buffer = @import("Buffer.zig");
const WindowManager = @import("WindowManager.zig");
const Rect = @import("utils").Rect;
const Color = @import("utils").Color;
const squircle = @import("utils").squircle;

const Self = @This();

gpa: Allocator,
wm: *WindowManager,
edges: [4]Edge,
applied: ?Style = null,

/// width and height are those of the window content
pub const Style = struct {
    width: i32,
    height: i32,
    border_width: i32,
    radius: i32,
    color: Color,
};

const Edge = struct {
    surface: *wl.Surface,
    decoration: *river.DecorationV1,
    mapped: bool = false,

    fn create(wm: *WindowManager, river_window: *river.WindowV1) !Edge {
        const surface = try wm.wl_compositor.createSurface();
        errdefer surface.destroy();
        const input_region = try wm.wl_compositor.createRegion();
        surface.setInputRegion(input_region);
        input_region.destroy();
        const decoration = try river_window.getDecorationAbove(surface);
        return .{ .surface = surface, .decoration = decoration };
    }

    fn destroy(self: *Edge) void {
        self.decoration.destroy();
        self.surface.destroy();
    }

    fn show(self: *Edge, wm: *WindowManager, gpa: Allocator, rect: Rect, style: Style) !void {
        if (rect.width <= 0 or rect.height <= 0) return self.hide();

        const buffer = try wm.buffer_pool.nextBuffer(gpa, wm.wl_shm, rect.width, rect.height);
        draw(buffer, rect, style);
        self.decoration.setOffset(rect.x - style.border_width, rect.y - style.border_width);
        self.surface.attach(buffer.wl_buffer, 0, 0);
        self.surface.damage(0, 0, rect.width, rect.height);
        self.decoration.syncNextCommit();
        self.surface.commit();
        self.mapped = true;
    }

    fn hide(self: *Edge) void {
        if (!self.mapped) return;
        self.surface.attach(null, 0, 0);
        self.decoration.syncNextCommit();
        self.surface.commit();
        self.mapped = false;
    }
};

pub fn create(gpa: Allocator, wm: *WindowManager, river_window: *river.WindowV1) !*Self {
    var edges: [4]Edge = undefined;
    var created: usize = 0;
    errdefer for (edges[0..created]) |*e| e.destroy();
    while (created < edges.len) : (created += 1) {
        edges[created] = try Edge.create(wm, river_window);
    }

    const self = try gpa.create(Self);
    self.* = .{ .gpa = gpa, .wm = wm, .edges = edges };
    wm.buffer_pool.surface_count += edges.len;
    return self;
}

pub fn destroy(self: *Self) void {
    self.wm.buffer_pool.surface_count -= self.edges.len;
    for (&self.edges) |*e| e.destroy();
    self.gpa.destroy(self);
}

/// To be run during a render sequence
pub fn show(self: *Self, style: Style) !void {
    if (self.applied) |applied| if (std.meta.eql(applied, style)) return;
    for (&self.edges, strips(style)) |*e, rect| try e.show(self.wm, self.gpa, rect, style);
    self.applied = style;
}

/// To be run during a render sequence
pub fn hide(self: *Self) void {
    for (&self.edges) |*e| e.hide();
    self.applied = null;
}

/// Top, bottom, left and right, relative to the top left corner of the frame
fn strips(style: Style) [4]Rect {
    const bw = style.border_width;
    const width = style.width + 2 * bw;
    const height = style.height + 2 * bw;
    const cap = @min(@max(bw, style.radius), @divTrunc(height, 2));
    return .{
        .{ .x = 0, .y = 0, .width = width, .height = cap },
        .{ .x = 0, .y = height - cap, .width = width, .height = cap },
        .{ .x = 0, .y = cap, .width = bw, .height = height - 2 * cap },
        .{ .x = width - bw, .y = cap, .width = bw, .height = height - 2 * cap },
    };
}

fn draw(buffer: *Buffer, rect: Rect, style: Style) void {
    const bw = style.border_width;
    const pixels = std.mem.bytesAsSlice(u32, buffer.data.?);
    const stride: usize = @intCast(rect.width);
    for (0..@intCast(rect.height)) |row| {
        const y = rect.y + @as(i32, @intCast(row));
        for (pixels[row * stride ..][0..stride], 0..) |*pixel, column| {
            const x = rect.x + @as(i32, @intCast(column));
            const outer = squircle.coverage(x, y, style.width + 2 * bw, style.height + 2 * bw, style.radius);
            const inner = squircle.coverage(x - bw, y - bw, style.width, style.height, @max(0, style.radius - bw));
            pixel.* = premultiplied(style.color, outer -| inner);
        }
    }
}

fn premultiplied(color: Color, coverage: u8) u32 {
    const alpha = @as(u32, color.a) * coverage / 255;
    const red = @as(u32, color.r) * alpha / 255;
    const green = @as(u32, color.g) * alpha / 255;
    const blue = @as(u32, color.b) * alpha / 255;
    return alpha << 24 | red << 16 | green << 8 | blue;
}
