const std = @import("std");
const Allocator = std.mem.Allocator;

const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;
const pixman = @import("pixman");

const Buffer = @import("Buffer.zig");
const WindowManager = @import("WindowManager.zig");
const Rect = @import("utils").Rect;
const Color = @import("utils").Color;

const Self = @This();

gpa: Allocator,
wm: *WindowManager,
edges: [4]Edge,

const Edge = struct {
    surface: *wl.Surface,
    shell_surface: *river.ShellSurfaceV1,
    node: *river.NodeV1,
    applied: ?Content = null,
    pending_show: ?PendingShow = null,
    pending_hide: bool = false,

    const Content = struct {
        rect: Rect,
        color: pixman.Color,
    };

    const PendingShow = struct {
        buffer: *Buffer,
        content: Content,
    };

    fn create(wm: *WindowManager) !Edge {
        const surface = try wm.wl_compositor.createSurface();
        errdefer surface.destroy();
        const input_region = try wm.wl_compositor.createRegion();
        surface.setInputRegion(input_region);
        input_region.destroy();
        const shell_surface = try wm.rwm.getShellSurface(surface);
        errdefer shell_surface.destroy();
        const node = try shell_surface.getNode();
        return .{ .surface = surface, .shell_surface = shell_surface, .node = node };
    }

    fn destroy(self: *Edge) void {
        self.node.destroy();
        self.shell_surface.destroy();
        self.surface.destroy();
    }

    fn prepare(self: *Edge, wm: *WindowManager, gpa: Allocator, rect: Rect, color: pixman.Color) !void {
        if (rect.width <= 0 or rect.height <= 0) {
            self.hide();
            return;
        }
        const content: Content = .{ .rect = rect, .color = color };

        const target = if (self.pending_show) |ps| ps.content else self.applied;
        if (target) |t| if (std.meta.eql(t, content)) {
            self.pending_hide = false;
            return;
        };

        const buffer = try wm.buffer_pool.nextBuffer(gpa, wm.wl_shm, rect.width, rect.height);
        _ = pixman.Image.fillRectangles(.src, buffer.pixman_image, &color, 1, &[1]pixman.Rectangle16{
            .{ .x = 0, .y = 0, .width = @intCast(rect.width), .height = @intCast(rect.height) },
        });
        self.pending_show = .{ .buffer = buffer, .content = content };
        self.pending_hide = false;
    }

    fn hide(self: *Edge) void {
        self.pending_show = null;
        if (self.applied != null) self.pending_hide = true;
    }

    fn applyPendingRender(self: *Edge) void {
        if (self.pending_show) |ps| {
            defer self.pending_show = null;
            const rect = ps.content.rect;
            self.node.setPosition(rect.x, rect.y);
            self.surface.attach(ps.buffer.wl_buffer, 0, 0);
            self.surface.damage(0, 0, rect.width, rect.height);
            self.shell_surface.syncNextCommit();
            self.surface.commit();
            self.node.placeTop();
            self.applied = ps.content;
        } else if (self.pending_hide) {
            self.pending_hide = false;
            self.surface.attach(null, 0, 0);
            self.shell_surface.syncNextCommit();
            self.surface.commit();
            self.applied = null;
        } else if (self.applied != null) {
            self.node.placeTop();
        }
    }
};

pub fn create(gpa: Allocator, wm: *WindowManager) !*Self {
    var edges: [4]Edge = undefined;
    var created: usize = 0;
    errdefer for (edges[0..created]) |*e| e.destroy();
    while (created < edges.len) : (created += 1) {
        edges[created] = try Edge.create(wm);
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

pub fn prepare(self: *Self, strips: [4]?Rect) !void {
    const color = premultiply(self.wm.config.capture_indicator_color);
    for (&self.edges, strips) |*e, strip| {
        if (strip) |rect| {
            try e.prepare(self.wm, self.gpa, rect, color);
        } else {
            e.hide();
        }
    }
}

pub fn hide(self: *Self) void {
    for (&self.edges) |*e| e.hide();
}

pub fn applyPendingRender(self: *Self) void {
    for (&self.edges) |*e| e.applyPendingRender();
}

fn premultiply(c: Color) pixman.Color {
    const a: u32 = c.a;
    return .{
        .red = @intCast(@as(u32, c.r) * a * 257 / 255),
        .green = @intCast(@as(u32, c.g) * a * 257 / 255),
        .blue = @intCast(@as(u32, c.b) * a * 257 / 255),
        .alpha = @intCast(a * 257),
    };
}
