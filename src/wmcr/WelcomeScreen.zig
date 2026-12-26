const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.WelcomeScreen);

const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;
const pixman = @import("pixman");

const Buffer = @import("Buffer.zig");
const measureText = Buffer.measureText;
const WindowManager = @import("WindowManager.zig");

const Self = @This();

const line1 = "No init found or init is not executable";
const line2 = "Press Control+Alt+Delete to exit.";
const h_padding: i32 = 20;
const v_padding: i32 = 16;
const line_spacing: i32 = 6;

gpa: Allocator,
surface: *wl.Surface,
shell_surface: *river.ShellSurfaceV1,
buffer: Buffer,

pub fn create(gpa: Allocator, wm: *WindowManager) !*Self {
    const font = wm.font;

    const text_w = @max(measureText(font, line1), measureText(font, line2));
    const width: i32 = h_padding + text_w + h_padding;
    const baseline1: i32 = v_padding + font.ascent;
    const baseline2: i32 = baseline1 + font.descent + line_spacing + font.ascent;
    const height: i32 = baseline2 + font.descent + v_padding;

    const surface = try wm.wl_compositor.createSurface();
    errdefer surface.destroy();
    const shell_surface = try wm.rwm.getShellSurface(surface);
    errdefer shell_surface.destroy();

    var buffer = try Buffer.init(wm.wl_shm, width, height);
    errdefer buffer.deinit();

    const bg = pixman.Color{ .red = 0x1a1a, .green = 0x1a1a, .blue = 0x1a1a, .alpha = 0xffff };
    _ = pixman.Image.fillRectangles(.src, buffer.pixman_image, &bg, 1, &[1]pixman.Rectangle16{
        .{ .x = 0, .y = 0, .width = @intCast(width), .height = @intCast(height) },
    });

    const white = pixman.Color{ .red = 0xffff, .green = 0xffff, .blue = 0xffff, .alpha = 0xffff };
    _ = buffer.renderText(font, line1, h_padding, baseline1, white);
    _ = buffer.renderText(font, line2, h_padding, baseline2, white);

    const self = try gpa.create(Self);
    self.* = .{
        .gpa = gpa,
        .surface = surface,
        .shell_surface = shell_surface,
        .buffer = buffer,
    };

    surface.attach(self.buffer.wl_buffer, 0, 0);
    surface.damage(0, 0, width, height);
    surface.commit();

    log.info("welcome screen rendered", .{});

    return self;
}

pub fn destroy(self: *Self) void {
    self.shell_surface.destroy();
    self.surface.destroy();
    self.buffer.deinit();
    self.gpa.destroy(self);
}
