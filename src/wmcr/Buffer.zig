// SPDX-FileCopyrightText: 2026 Ben Buhse <me@benbuhse.email>
//
// SPDX-License-Identifier: GPL-3.0-only

const Buffer = @This();

width: i32,
height: i32,
stride: i32,

busy: bool,
size: i32,
data: ?[]align(std.heap.page_size_min) u8,

wl_buffer: *wl.Buffer,
pixman_image: *pixman.Image,

/// Used to add Buffers to a BufferPool
node: std.DoublyLinkedList.Node = .{},

pub fn init(shm: *wl.Shm, width: i32, height: i32) !Buffer {
    // We use argb8888
    const stride = width * 4;
    const size: i32 = height * stride;

    log.debug("initializing a new buffer with size {d}", .{size});

    // Open a memory-backed file with sealing enabled
    const fd = switch (builtin.target.os.tag) {
        .linux => try posix.memfd_createZ("windowmancer-shm-buffer", os.linux.MFD.CLOEXEC | os.linux.MFD.ALLOW_SEALING),
        .freebsd => try posix.memfd_createZ("windowmancer-shm-buffer", std.c.MFD.CLOEXEC | std.c.MFD.ALLOW_SEALING),
        else => @compileError("target OS not supported"),
    };
    defer _ = posix.system.close(fd);

    // Try to allocate it to the desired size
    if (posix.system.ftruncate(fd, @intCast(size)) < 0) return error.FtruncateFailed;

    // mmap the memory file for the pixman image
    const data = mem.bytesAsSlice(
        u8,
        try posix.mmap(null, @intCast(size), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0),
    );
    errdefer posix.munmap(data);

    // Seal the fd to prevent size changes. The compositor maps the same fd,
    // so without sealing it could access invalid memory if the client resized it.
    _ = posix.system.fcntl(fd, seal.F_ADD_SEALS, seal.SEAL_GROW | seal.SEAL_SHRINK | seal.SEAL_SEAL);

    // Create a Wayland shm buffer for the same memory file.
    const pool = try shm.createPool(fd, size);
    defer pool.destroy();

    const wl_buffer = try pool.createBuffer(0, width, height, stride, .argb8888);
    errdefer wl_buffer.destroy();

    // Create the pixman image.
    const pixman_image = pixman.Image.createBitsNoClear(
        .a8r8g8b8,
        @as(c_int, @intCast(width)),
        @as(c_int, @intCast(height)),
        @as([*c]u32, @ptrCast(data)),
        @as(c_int, @intCast(stride)),
    ) orelse return error.FailedToCreatePixmanImage;

    // The pixman image and the Wayland buffer now share the same memory.
    return .{
        .width = width,
        .height = height,
        .stride = stride,
        .busy = true,
        .size = size,
        .wl_buffer = wl_buffer,
        .data = data,
        .pixman_image = pixman_image,
    };
}

/// Re-initialize this buffer with new dimensions, preserving its position in
/// any intrusive linked list. Equivalent to deinit + init but keeps node intact.
pub fn reinit(buffer: *Buffer, shm: *wl.Shm, width: i32, height: i32) !void {
    const saved_node = buffer.node;
    buffer.deinit();
    buffer.* = try Buffer.init(shm, width, height);
    buffer.node = saved_node;
}

pub fn deinit(buffer: *Buffer) void {
    _ = buffer.pixman_image.unref();
    buffer.wl_buffer.destroy();
    if (buffer.data) |data| posix.munmap(data);
}

// We have to do this later because of the way init() works
pub fn setListener(buffer: *Buffer) void {
    buffer.wl_buffer.setListener(*Buffer, bufferListener, buffer);
}

fn bufferListener(_: *wl.Buffer, event: wl.Buffer.Event, buffer: *Buffer) void {
    switch (event) {
        .release => buffer.busy = false,
    }
}

pub fn measureText(font: *fcft.Font, text: []const u8) i32 {
    var w: i32 = 0;
    var view = std.unicode.Utf8View.initUnchecked(text);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        const glyph = font.rasterizeCharUtf32(@intCast(cp), .none) catch continue;
        w += glyph.advance.x;
    }
    return w;
}

pub fn renderText(buffer: *Buffer, font: *fcft.Font, text: []const u8, x: i32, baseline_y: i32, color: pixman.Color) i32 {
    const fg_img = pixman.Image.createSolidFill(&color) orelse return x;
    defer _ = fg_img.unref();

    var pen_x: i32 = x;
    var view = std.unicode.Utf8View.initUnchecked(text);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        const glyph = font.rasterizeCharUtf32(@intCast(cp), .none) catch continue;
        pixman.Image.composite32(
            .over,
            fg_img,
            glyph.pix,
            buffer.pixman_image,
            0,
            0,
            0,
            0,
            pen_x + glyph.x,
            baseline_y - glyph.y,
            @intCast(glyph.width),
            @intCast(glyph.height),
        );
        pen_x += glyph.advance.x;
    }
    return pen_x;
}

const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const os = std.os;
const posix = std.posix;

const wayland = @import("wayland");
const wl = wayland.client.wl;
const pixman = @import("pixman");
const fcft = @import("fcft");

/// Sealing constants for memfd. Prevents the compositor from accessing
/// invalid memory by locking the fd's size after setup.
const seal = switch (builtin.target.os.tag) {
    .linux => struct {
        // Linux values are missing from stdlib right now,
        // just take the values from fcntl.h
        const F_ADD_SEALS: i32 = 1033;
        const SEAL_SEAL: usize = 0x0001;
        const SEAL_SHRINK: usize = 0x0002;
        const SEAL_GROW: usize = 0x0004;
    },
    .freebsd => struct {
        const F_ADD_SEALS = std.c.F.ADD_SEALS;
        const SEAL_SEAL = std.c.F.SEAL_SEAL;
        const SEAL_SHRINK = std.c.F.SEAL_SHRINK;
        const SEAL_GROW = std.c.F.SEAL_GROW;
    },
    else => @compileError("target OS not supported"),
};
comptime {
    if (@hasField(os.linux.F, "SEAL_SEAL")) {
        @compileError("SEAL_SEAL added to std.os.linux, get rid of the hardcoded values above.");
    }
}

const log = std.log.scoped(.Buffer);
