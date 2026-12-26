const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const posix = std.posix;
const log = std.log.scoped(.main);

const wayland = @import("wayland");
const wl = wayland.client.wl;

const fatal = @import("utils").fatal;
const Ipc = @import("Ipc.zig");

const Self = @This();

allocator: mem.Allocator,
display: *wl.Display,
ipc: Ipc,
poll_fds: std.ArrayList(posix.pollfd) = .empty,

// entries 0..3 are the fixed fds, the rest are the ipc clients in order
const fixed_fd_count = 4;

pub fn init(allocator: mem.Allocator, display: *wl.Display, ipc: Ipc) Self {
    return Self{
        .allocator = allocator,
        .display = display,
        .ipc = ipc,
    };
}

pub fn deinit(self: *Self) void {
    self.poll_fds.deinit(self.allocator);
}

pub fn run(self: *Self) !void {
    defer self.deinit();

    const revents_in = posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR;

    // wayland socket at index 0
    try self.poll_fds.append(self.allocator, .{
        .fd = self.display.getFd(),
        .events = posix.POLL.IN,
        .revents = 0,
    });

    // IPC listen socket at index 1
    try self.poll_fds.append(self.allocator, .{
        .fd = self.ipc.fd,
        .events = posix.POLL.IN,
        .revents = 0,
    });

    // binding repeat timer at index 2
    try self.poll_fds.append(self.allocator, .{
        .fd = self.ipc.wm.repeat_timer_fd,
        .events = posix.POLL.IN,
        .revents = 0,
    });

    // label timeout timer at index 3
    try self.poll_fds.append(self.allocator, .{
        .fd = self.ipc.wm.label_timer_fd,
        .events = posix.POLL.IN,
        .revents = 0,
    });

    while (!self.ipc.wm.should_exit) {
        // rebuild the IPC client fd
        self.poll_fds.shrinkRetainingCapacity(fixed_fd_count);
        for (self.ipc.clients.items) |*conn| {
            const events: i16 = if (conn.writePending())
                posix.POLL.IN | posix.POLL.OUT
            else
                posix.POLL.IN;
            try self.poll_fds.append(self.allocator, .{
                .fd = conn.fd,
                .events = events,
                .revents = 0,
            });
        }

        flush_wayland_and_prepare_read(self.display);

        _ = try posix.poll(self.poll_fds.items, -1);

        for (self.poll_fds.items, 0..) |pollfd, i| {
            if (i >= fixed_fd_count) {
                if (pollfd.revents & (revents_in | posix.POLL.OUT) != 0) {
                    try self.ipc.handleClientEvent(i - fixed_fd_count, pollfd.revents);
                }
                continue;
            }
            switch (i) {
                0 => {
                    if (pollfd.revents & revents_in != 0) {
                        _ = self.display.readEvents();
                        _ = self.display.dispatchPending();
                    } else {
                        self.display.cancelRead();
                    }
                },

                1 => {
                    if (pollfd.revents & revents_in != 0) {
                        try self.ipc.accept();
                    }
                },

                2 => {
                    if (pollfd.revents & revents_in != 0) {
                        try self.ipc.wm.fireRepeat();
                    }
                },

                3 => {
                    if (pollfd.revents & revents_in != 0) {
                        self.ipc.wm.fireLabelTimeout();
                    }
                },

                else => unreachable,
            }
        }

        try self.ipc.emitFrames();

        self.ipc.sweep();
    }
}

/// The following function is adapted from https://codeberg.org/ifreund/waylock
///
/// Original license:
/// =============================================================================
/// Copyright 2022 Isaac Freund
///
/// Permission to use, copy, modify, and /or distribute this software for any
/// purpose with or without fee is hereby granted, provided that the above
/// copyright notice and this permission notice appear in all copies.
///
/// THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH
/// REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY
/// AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT,
/// INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES WHATSOEVER RESULTING FROM
/// LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE
/// OR OTHER TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR
/// PERFORMANCE OF THIS SOFTWARE.
/// =============================================================================
///
/// This function does the following:
///  1. Dispatch buffered wayland events to their listener callbacks.
///  2. Prepare the wayland connection for reading.
///  3. Send all buffered wayland requests to the server.
/// After this function has been called, either wl.Display.readEvents() or
/// wl.Display.cancelRead() read must be called.
fn flush_wayland_and_prepare_read(display: *wl.Display) void {
    while (!display.prepareRead()) {
        const errno = display.dispatchPending();
        if (errno != .SUCCESS) {
            fatal(.event_loop, "failed to dispatch pending wayland events: E{s}", .{@tagName(errno)});
        }
    }

    while (true) {
        const errno = display.flush();
        switch (errno) {
            .SUCCESS => return,
            .PIPE => {
                // libwayland uses this error to indicate that the wayland server
                // closed its side of the wayland socket. We want to continue to
                // read any buffered messages from the server though as there is
                // likely a protocol error message we'd like libwayland to log.
                _ = display.readEvents();
                fatal(.event_loop, "connection to wayland server unexpectedly terminated", .{});
            },
            .AGAIN => {
                // The socket buffer is full, so wait for it to become writable again.
                var wayland_out = [_]posix.pollfd{.{
                    .fd = display.getFd(),
                    .events = posix.POLL.OUT,
                    .revents = 0,
                }};
                _ = posix.poll(&wayland_out, -1) catch |err| {
                    fatal(.event_loop, "poll() failed: {s}", .{@errorName(err)});
                };
                // No need to check for POLLHUP/POLLERR here, just fall
                // through to the next flush() to handle them in one place.
            },
            else => {
                fatal(.event_loop, "failed to flush wayland requests: E{s}", .{@tagName(errno)});
            },
        }
    }
}
