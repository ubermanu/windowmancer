const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.OverlayLabel);

const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;
const pixman = @import("pixman");
const fcft = @import("fcft");

const Buffer = @import("Buffer.zig");
const measureText = Buffer.measureText;

const WindowManager = @import("WindowManager.zig");
const Rect = @import("utils").Rect;
const u8To16 = @import("utils").u8To16;

const Self = @This();

const max_width: i32 = 500;
const h_padding: i32 = 6;
const v_padding: i32 = 3;

gpa: Allocator,
wm: *WindowManager,
surface: *wl.Surface,
shell_surface: *river.ShellSurfaceV1,
node: *river.NodeV1,

currently_visible: bool = false,
pending_show: ?PendingShow = null,
pending_hide: bool = false,

const PendingShow = struct {
    buffer: *Buffer,
    x: i32,
    y: i32,
    width: i32,
};

pub fn create(gpa: Allocator, wm: *WindowManager) !*Self {
    const surface = try wm.wl_compositor.createSurface();
    errdefer surface.destroy();
    const input_region = try wm.wl_compositor.createRegion();
    surface.setInputRegion(input_region);
    input_region.destroy();
    const shell_surface = try wm.rwm.getShellSurface(surface);
    errdefer shell_surface.destroy();
    const node = try shell_surface.getNode();
    errdefer node.destroy();
    const self = try gpa.create(Self);
    self.* = .{
        .gpa = gpa,
        .wm = wm,
        .surface = surface,
        .shell_surface = shell_surface,
        .node = node,
    };
    wm.buffer_pool.surface_count += 1;
    return self;
}

pub fn destroy(self: *Self) void {
    // remove from pending lists
    var i: usize = self.wm.pending_labels.items.len;
    while (i > 0) {
        i -= 1;
        if (self.wm.pending_labels.items[i] == self)
            _ = self.wm.pending_labels.swapRemove(i);
    }
    var j: usize = self.wm.pending_render_order.items.len;
    while (j > 0) {
        j -= 1;
        if (self.wm.pending_render_order.items[j] == self.node)
            _ = self.wm.pending_render_order.orderedRemove(j);
    }
    self.wm.buffer_pool.surface_count -= 1;
    self.node.destroy();
    self.shell_surface.destroy();
    self.surface.destroy();
    self.gpa.destroy(self);
}

const accent_width: i32 = 4;

pub fn measureWidth(font: *fcft.Font, app_id: []const u8, title: []const u8) i32 {
    const text_w = if (app_id.len > 0 and title.len > 0)
        measureText(font, "[] ") + measureText(font, app_id) + measureText(font, title)
    else if (app_id.len > 0)
        measureText(font, app_id)
    else
        measureText(font, title);
    return h_padding + text_w + h_padding;
}

pub fn prepare(
    self: *Self,
    rect: Rect,
    app_id: []const u8,
    title: []const u8,
    y_offset: i32,
    highlight: bool,
    override_width: ?i32,
) !void {
    const wm = self.wm;

    const width: i32 = @min(max_width, @min(override_width orelse measureWidth(wm.font, app_id, title), rect.width));
    if (width <= 0) {
        try self.hide();
        return;
    }

    const label_height = wm.labelHeight();
    const buffer = try wm.buffer_pool.nextBuffer(self.gpa, wm.wl_shm, width, label_height);

    const bg_color = wm.config.label_background_color;
    const bg = pixman.Color{
        .red = @as(u16, bg_color.r) * 0x101,
        .green = @as(u16, bg_color.g) * 0x101,
        .blue = @as(u16, bg_color.b) * 0x101,
        .alpha = @as(u16, bg_color.a) * 0x101,
    };
    _ = pixman.Image.fillRectangles(.src, buffer.pixman_image, &bg, 1, &[1]pixman.Rectangle16{
        .{ .x = 0, .y = 0, .width = @intCast(width), .height = @intCast(label_height) },
    });

    if (highlight) {
        const highlight_color = wm.config.label_highlight_color;
        const accent = pixman.Color{ .red = u8To16(highlight_color.r), .green = u8To16(highlight_color.g), .blue = u8To16(highlight_color.b), .alpha = u8To16(highlight_color.a) };
        _ = pixman.Image.fillRectangles(.src, buffer.pixman_image, &accent, 1, &[1]pixman.Rectangle16{
            .{ .x = 0, .y = v_padding, .width = accent_width, .height = @intCast(label_height - 2 * v_padding) },
        });
    }

    const baseline: i32 = @divTrunc(label_height + wm.font.ascent - wm.font.descent, 2);
    const color = wm.config.label_font_color;
    const text_color = pixman.Color{
        .red = @as(u16, color.r) * 0x101,
        .green = @as(u16, color.g) * 0x101,
        .blue = @as(u16, color.b) * 0x101,
        .alpha = @as(u16, color.a) * 0x101,
    };

    if (app_id.len > 0 and title.len > 0) {
        var pen_x = buffer.renderText(wm.font, "[", h_padding, baseline, text_color);
        pen_x = buffer.renderText(wm.font, app_id, pen_x, baseline, text_color);
        pen_x = buffer.renderText(wm.font, "] ", pen_x, baseline, text_color);
        _ = buffer.renderText(wm.font, title, pen_x, baseline, text_color);
    } else {
        const label = if (app_id.len > 0) app_id else title;
        _ = buffer.renderText(wm.font, label, h_padding, baseline, text_color);
    }

    const x = rect.x + @as(i32, @intCast(rect.width)) - width;
    self.pending_show = .{
        .buffer = buffer,
        .x = x,
        .y = rect.y + y_offset,
        .width = width,
    };
    self.pending_hide = false;
    try wm.pending_labels.append(self.gpa, self);
}

pub fn hide(self: *Self) !void {
    self.pending_show = null;
    if (self.currently_visible) {
        self.pending_hide = true;
        try self.wm.pending_labels.append(self.gpa, self);
    }
}

pub fn applyPendingRender(self: *Self) void {
    if (self.pending_show) |ps| {
        defer self.pending_show = null;
        self.node.setPosition(ps.x, ps.y);
        self.surface.attach(ps.buffer.wl_buffer, 0, 0);
        self.surface.damage(0, 0, @intCast(ps.width), @intCast(self.wm.labelHeight()));
        self.shell_surface.syncNextCommit();
        self.surface.commit();
        self.currently_visible = true;
    } else if (self.pending_hide) {
        self.pending_hide = false;
        self.surface.attach(null, 0, 0);
        self.shell_surface.syncNextCommit();
        self.surface.commit();
        self.currently_visible = false;
    }
}
