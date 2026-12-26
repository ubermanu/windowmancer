const std = @import("std");
const posix = std.posix;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const oom = @import("utils").oom;
const Canvas = @import("Canvas.zig");
const Keyboard = @import("Keyboard.zig");

pub const Key = struct {
    name: Name,
    shift: bool = false,
    /// The key is held down, and this is not its first event.
    repeat: bool = false,

    pub const Name = union(enum) {
        escape,
        enter,
        up,
        down,
        left,
        right,
        home,
        end,
        page_up,
        page_down,
        tab,
        backspace,
        delete,
        /// Ctrl+Backspace or Ctrl+W.
        delete_word,
        /// Printable UTF-8, composed by xkb. Valid during the call only.
        text: []const u8,
    };
};

pub const Next = enum { nothing, redraw, close };

pub const Options = struct {
    namespace: [:0]const u8,
    /// Readable when the screen has new data. Surface empties it, then calls `woken`.
    wake_fd: ?std.posix.fd_t = null,
};

/// Covers the focused output, takes the keyboard, and returns once the screen answers `close`
/// or the compositor closes the surface. The surface is gone from the output by then.
///
/// `screen` is a pointer to a struct with:
///   fn draw(self, canvas: *Canvas) void   starts from the pixels of an older frame, or none
///   fn key(self, key: Key) Next           repeats while the key is held
///   fn click(self, x: i32, y: i32) Next
///   fn scroll(self, x: i32, y: i32, amount: i32) Next   15 for a wheel notch, down is positive
///   fn woken(self) Next
pub fn run(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, screen: anytype, options: Options) !void {
    var session: Session(@TypeOf(screen)) = .{
        .gpa = gpa,
        .io = io,
        .screen = screen,
        .environ = environ,
        .display = try wl.Display.connect(null),
        .keyboard = undefined,
        .canvas = undefined,
    };
    defer session.display.disconnect();
    session.keyboard = try .init(environ);
    defer session.keyboard.deinit();
    session.canvas = .init(gpa, io, environ);
    defer session.canvas.deinit();
    defer session.freeOutputs();
    try session.open(options.namespace);
    defer session.close();
    try session.loop(options.wake_fd);
}

const left_button = 0x110;

fn Session(comptime Screen: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        io: std.Io,
        screen: Screen,
        environ: *const std.process.Environ.Map,
        display: *wl.Display,
        keyboard: Keyboard,
        canvas: Canvas,

        compositor: ?*wl.Compositor = null,
        shm: ?*wl.Shm = null,
        layer_shell: ?*zwlr.LayerShellV1 = null,
        seat: ?*wl.Seat = null,
        outputs: std.ArrayList(*Output) = .empty,
        wl_keyboard: ?*wl.Keyboard = null,
        wl_pointer: ?*wl.Pointer = null,

        surface: *wl.Surface = undefined,
        layer_surface: *zwlr.LayerSurfaceV1 = undefined,
        buffers: [2]?Buffer = .{ null, null },
        width: i32 = 0,
        height: i32 = 0,
        /// The one that shows the surface.
        output: ?*wl.Output = null,
        scale: i32 = 1,
        frame: ?*wl.Callback = null,
        dirty: bool = false,
        done: bool = false,

        repeat_delay: std.Io.Duration = .fromMilliseconds(600),
        /// Zero turns the repeat off.
        repeat_interval: std.Io.Duration = .fromMilliseconds(40),
        repeat: ?Repeat = null,

        pointer_x: i32 = 0,
        pointer_y: i32 = 0,
        wheel: Wheel = .{},
        cursor_theme: ?*wl.CursorTheme = null,
        cursor_surface: ?*wl.Surface = null,

        const Output = struct { session: *Self, wl_output: *wl.Output, scale: i32 = 1 };
        const Repeat = struct { code: u32, key: Key, at: std.Io.Timestamp };

        fn open(self: *Self, namespace: [:0]const u8) !void {
            const registry = try self.display.getRegistry();
            defer registry.destroy();
            registry.setListener(*Self, onRegistry, self);
            for (0..2) |_| if (self.display.roundtrip() != .SUCCESS) return error.Disconnected;

            const compositor = self.compositor orelse return error.MissingWaylandGlobal;
            const layer_shell = self.layer_shell orelse return error.MissingWaylandGlobal;
            if (self.shm == null or self.seat == null) return error.MissingWaylandGlobal;
            for (self.outputs.items) |output| self.scale = @max(self.scale, output.scale);

            self.surface = try compositor.createSurface();
            self.layer_surface = try layer_shell.getLayerSurface(self.surface, null, .overlay, namespace);
            self.surface.setListener(*Self, onSurface, self);
            self.layer_surface.setListener(*Self, onLayerSurface, self);
            self.layer_surface.setAnchor(.{ .top = true, .bottom = true, .left = true, .right = true });
            self.layer_surface.setExclusiveZone(-1);
            self.layer_surface.setKeyboardInteractivity(.exclusive);
            self.surface.commit();
        }

        fn close(self: *Self) void {
            self.done = true;
            self.layer_surface.destroy();
            self.surface.destroy();
            if (self.cursor_surface) |surface| surface.destroy();
            if (self.cursor_theme) |theme| theme.destroy();
            _ = self.display.roundtrip();
            for (&self.buffers) |*slot| if (slot.*) |*buffer| buffer.deinit();
        }

        fn freeOutputs(self: *Self) void {
            for (self.outputs.items) |output| self.gpa.destroy(output);
            self.outputs.deinit(self.gpa);
        }

        fn loop(self: *Self, wake_fd: ?posix.fd_t) !void {
            var fds = [_]posix.pollfd{
                .{ .fd = self.display.getFd(), .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = wake_fd orelse -1, .events = posix.POLL.IN, .revents = 0 },
            };
            while (true) {
                while (!self.display.prepareRead()) try self.dispatch();
                if (self.done) return self.display.cancelRead();
                self.draw() catch |err| {
                    self.display.cancelRead();
                    return err;
                };
                fds[0].events = switch (self.display.flush()) {
                    .AGAIN => posix.POLL.IN | posix.POLL.OUT,
                    else => posix.POLL.IN,
                };
                _ = posix.poll(&fds, self.timeout()) catch |err| {
                    self.display.cancelRead();
                    return err;
                };
                if (fds[0].revents & ~@as(i16, posix.POLL.OUT) != 0) {
                    if (self.display.readEvents() != .SUCCESS) return error.Disconnected;
                } else {
                    self.display.cancelRead();
                }
                try self.dispatch();
                if (fds[1].revents != 0) {
                    var bytes: [4096]u8 = undefined;
                    const count = posix.read(fds[1].fd, &bytes) catch |err| switch (err) {
                        error.WouldBlock => continue,
                        else => 0,
                    };
                    if (count == 0) fds[1].fd = -1 else if (!self.done) self.apply(self.screen.woken());
                }
                self.fireRepeat();
            }
        }

        fn dispatch(self: *Self) !void {
            if (self.display.dispatchPending() != .SUCCESS) return error.Disconnected;
        }

        fn apply(self: *Self, next: Next) void {
            switch (next) {
                .nothing => {},
                .redraw => self.dirty = true,
                .close => self.done = true,
            }
        }

        fn draw(self: *Self) !void {
            if (!self.dirty or self.frame != null or self.width == 0 or self.height == 0) return;
            const buffer = try self.freeBuffer() orelse return;
            self.canvas.target(buffer.pixels(), self.width, self.height, self.scale);
            self.screen.draw(&self.canvas);

            self.frame = try self.surface.frame();
            self.frame.?.setListener(*Self, onFrame, self);
            self.surface.setBufferScale(self.scale);
            self.surface.attach(buffer.wl_buffer, 0, 0);
            self.surface.damage(0, 0, self.width, self.height);
            self.surface.commit();
            buffer.busy = true;
            self.dirty = false;
        }

        fn freeBuffer(self: *Self) !?*Buffer {
            const width = self.width * self.scale;
            const height = self.height * self.scale;
            for (&self.buffers) |*slot| {
                if (slot.*) |*buffer| {
                    if (buffer.busy) continue;
                    if (buffer.width == width and buffer.height == height) return buffer;
                    buffer.deinit();
                    slot.* = null;
                }
                slot.* = try .init(self.shm.?, width, height);
                const buffer = &slot.*.?;
                buffer.wl_buffer.setListener(*Buffer, Buffer.onEvent, buffer);
                return buffer;
            }
            return null;
        }

        fn timeout(self: *Self) i32 {
            const repeat = self.repeat orelse return -1;
            const left = std.Io.Timestamp.now(self.io, .awake).durationTo(repeat.at).nanoseconds;
            return @intCast(std.math.clamp(@divFloor(left, std.time.ns_per_ms) + 1, 0, 60_000));
        }

        fn fireRepeat(self: *Self) void {
            const repeat = if (self.repeat) |*repeat| repeat else return;
            const now: std.Io.Timestamp = .now(self.io, .awake);
            if (self.done or now.compare(.lt, repeat.at)) return;
            repeat.at = repeat.at.addDuration(self.repeat_interval);
            if (repeat.at.compare(.lt, now)) repeat.at = now;
            self.apply(self.screen.key(repeat.key));
        }

        fn onRegistry(registry: *wl.Registry, event: wl.Registry.Event, self: *Self) void {
            switch (event) {
                .global => |global| self.bind(registry, global.name, global.interface, global.version) catch oom(),
                .global_remove => {},
            }
        }

        fn bind(self: *Self, registry: *wl.Registry, name: u32, interface: [*:0]const u8, version: u32) !void {
            const offered = std.mem.span(interface);
            inline for (.{
                .{ "compositor", wl.Compositor },
                .{ "shm", wl.Shm },
                .{ "layer_shell", zwlr.LayerShellV1 },
                .{ "seat", wl.Seat },
            }) |entry| {
                const field, const T = entry;
                if (@field(self, field) == null and std.mem.eql(u8, offered, std.mem.span(T.interface.name))) {
                    @field(self, field) = try registry.bind(name, T, @min(version, T.generated_version));
                    if (T == wl.Seat) self.seat.?.setListener(*Self, onSeat, self);
                    return;
                }
            }
            if (!std.mem.eql(u8, offered, std.mem.span(wl.Output.interface.name))) return;
            const output = try self.gpa.create(Output);
            errdefer self.gpa.destroy(output);
            output.* = .{ .session = self, .wl_output = try registry.bind(name, wl.Output, @min(version, wl.Output.generated_version)) };
            try self.outputs.append(self.gpa, output);
            output.wl_output.setListener(*Output, onOutput, output);
        }

        fn onOutput(_: *wl.Output, event: wl.Output.Event, output: *Output) void {
            switch (event) {
                .scale => |scale| {
                    output.scale = scale.factor;
                    output.session.followScale();
                },
                else => {},
            }
        }

        fn onSurface(_: *wl.Surface, event: wl.Surface.Event, self: *Self) void {
            switch (event) {
                .enter => |enter| {
                    self.output = enter.output;
                    self.followScale();
                },
                .leave => {},
            }
        }

        fn followScale(self: *Self) void {
            for (self.outputs.items) |output| {
                if (output.wl_output != self.output or output.scale == self.scale) continue;
                self.scale = output.scale;
                self.dirty = true;
            }
        }

        fn onLayerSurface(layer_surface: *zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event, self: *Self) void {
            switch (event) {
                .configure => |configure| {
                    layer_surface.ackConfigure(configure.serial);
                    self.width = @intCast(configure.width);
                    self.height = @intCast(configure.height);
                    self.dirty = true;
                },
                .closed => self.done = true,
            }
        }

        fn onFrame(callback: *wl.Callback, _: wl.Callback.Event, self: *Self) void {
            callback.destroy();
            self.frame = null;
        }

        fn onSeat(seat: *wl.Seat, event: wl.Seat.Event, self: *Self) void {
            const capabilities = switch (event) {
                .capabilities => |c| c.capabilities,
                .name => return,
            };
            if (capabilities.keyboard and self.wl_keyboard == null) {
                self.wl_keyboard = seat.getKeyboard() catch oom();
                self.wl_keyboard.?.setListener(*Self, onKeyboard, self);
            } else if (!capabilities.keyboard) if (self.wl_keyboard) |keyboard| {
                keyboard.release();
                self.wl_keyboard = null;
                self.dropKeys();
            };
            if (capabilities.pointer and self.wl_pointer == null) {
                self.wl_pointer = seat.getPointer() catch oom();
                self.wl_pointer.?.setListener(*Self, onPointer, self);
            } else if (!capabilities.pointer) if (self.wl_pointer) |pointer| {
                pointer.release();
                self.wl_pointer = null;
            };
        }

        fn dropKeys(self: *Self) void {
            self.repeat = null;
            self.keyboard.reset();
        }

        fn onKeyboard(_: *wl.Keyboard, event: wl.Keyboard.Event, self: *Self) void {
            switch (event) {
                .keymap => |keymap| {
                    defer _ = posix.system.close(keymap.fd);
                    if (keymap.format != .xkb_v1 or keymap.size == 0) return;
                    const source = posix.mmap(null, keymap.size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, keymap.fd, 0) catch |err|
                        return log.err("cannot read the keymap: {t}", .{err});
                    defer posix.munmap(source);
                    self.keyboard.setKeymap(std.mem.trimEnd(u8, source[0..keymap.size], "\x00")) catch |err|
                        log.err("cannot use the keymap: {t}", .{err});
                },
                .enter => {},
                .leave => self.dropKeys(),
                .modifiers => |m| self.keyboard.setModifiers(m.mods_depressed, m.mods_latched, m.mods_locked, m.group),
                .repeat_info => |info| {
                    self.repeat_delay = .fromMilliseconds(info.delay);
                    self.repeat_interval = if (info.rate > 0) .fromNanoseconds(@divTrunc(std.time.ns_per_s, info.rate)) else .zero;
                },
                .key => |key| switch (key.state) {
                    .pressed => self.pressKey(key.key),
                    .released => if (self.repeat) |repeat| {
                        if (repeat.code == key.key) self.repeat = null;
                    },
                    else => {},
                },
            }
        }

        fn pressKey(self: *Self, code: u32) void {
            const repeats = self.keyboard.repeats(code);
            const key = self.keyboard.press(code) orelse {
                if (repeats) self.repeat = null;
                return;
            };
            self.repeat = if (repeats and self.repeat_interval.nanoseconds > 0) .{
                .code = code,
                .key = .{ .name = key.name, .shift = key.shift, .repeat = true },
                .at = std.Io.Timestamp.now(self.io, .awake).addDuration(self.repeat_delay),
            } else null;
            if (!self.done) self.apply(self.screen.key(key));
        }

        fn onPointer(pointer: *wl.Pointer, event: wl.Pointer.Event, self: *Self) void {
            switch (event) {
                .enter => |enter| {
                    self.showCursor(pointer, enter.serial) catch |err| log.warn("cannot show the cursor: {t}", .{err});
                    self.movePointer(enter.surface_x, enter.surface_y);
                },
                .motion => |motion| self.movePointer(motion.surface_x, motion.surface_y),
                .button => |button| if (button.button == left_button and button.state == .pressed and !self.done) {
                    self.apply(self.screen.click(self.pointer_x, self.pointer_y));
                },
                .axis => |axis| if (axis.axis == .vertical_scroll) {
                    self.wheel.distance += axis.value.toDouble();
                },
                .axis_discrete => |axis| if (axis.axis == .vertical_scroll) {
                    self.wheel.notches += axis.discrete;
                },
                .frame => {
                    const amount = self.wheel.take();
                    if (amount != 0 and !self.done) self.apply(self.screen.scroll(self.pointer_x, self.pointer_y, amount));
                },
                else => {},
            }
        }

        fn showCursor(self: *Self, pointer: *wl.Pointer, serial: u32) !void {
            const theme = self.cursor_theme orelse theme: {
                const name = if (self.environ.get("XCURSOR_THEME")) |name| try self.gpa.dupeSentinel(u8, name, 0) else null;
                defer if (name) |n| self.gpa.free(n);
                const size = std.fmt.parseInt(u8, self.environ.get("XCURSOR_SIZE") orelse "", 10) catch 24;
                self.cursor_theme = try .load(if (name) |n| n.ptr else null, @as(i32, size) * self.scale, self.shm.?);
                break :theme self.cursor_theme.?;
            };
            const cursor = theme.getCursor("default") orelse theme.getCursor("left_ptr") orelse return error.NoCursor;
            const image = cursor.images[0];
            const divisor: u32 = @intCast(self.scale);
            const scale = if (image.width % divisor == 0 and image.height % divisor == 0) divisor else 1;
            if (self.cursor_surface == null) self.cursor_surface = try self.compositor.?.createSurface();
            const surface = self.cursor_surface.?;
            surface.setBufferScale(@intCast(scale));
            surface.attach(try image.getBuffer(), 0, 0);
            surface.damage(0, 0, std.math.maxInt(i32), std.math.maxInt(i32));
            surface.commit();
            pointer.setCursor(serial, surface, @intCast(image.hotspot_x / scale), @intCast(image.hotspot_y / scale));
        }

        fn movePointer(self: *Self, x: wayland.client.wl.Fixed, y: wayland.client.wl.Fixed) void {
            self.pointer_x = x.toInt();
            self.pointer_y = y.toInt();
        }
    };
}

/// What one pointer frame scrolls. A mouse may report any distance for a notch, a touchpad reports no notches.
const Wheel = struct {
    distance: f64 = 0,
    notches: i32 = 0,
    /// Less than one unit, kept for the next frame.
    rest: f64 = 0,

    const notch = 15;

    fn take(self: *Wheel) i32 {
        if (self.notches != 0) {
            defer self.* = .{};
            return self.notches * notch;
        }
        const total = self.rest + self.distance;
        const amount: i32 = @intFromFloat(total);
        self.* = .{ .rest = total - @as(f64, @floatFromInt(amount)) };
        return amount;
    }
};

test "a wheel notch scrolls by 15, whatever distance the mouse reports" {
    var wheel: Wheel = .{ .distance = 10, .notches = 1, .rest = -0.5 };
    try std.testing.expectEqual(15, wheel.take());
    try std.testing.expectEqual(0, wheel.take());
    wheel.distance = -53;
    wheel.notches = -2;
    try std.testing.expectEqual(-30, wheel.take());
}

test "small touchpad moves add up" {
    var wheel: Wheel = .{};
    var total: i32 = 0;
    for (0..60) |_| {
        wheel.distance = 0.25;
        total += wheel.take();
    }
    try std.testing.expectEqual(15, total);
}

const Buffer = struct {
    width: i32,
    height: i32,
    memory: []align(std.heap.page_size_min) u8,
    wl_buffer: *wl.Buffer,
    busy: bool = false,

    fn init(shm: *wl.Shm, width: i32, height: i32) !Buffer {
        const size = width * height * 4;
        const fd = try posix.memfd_createZ("wmcr-workspace", posix.system.MFD.CLOEXEC);
        defer _ = posix.system.close(fd);
        if (posix.system.ftruncate(fd, size) < 0) return error.OutOfMemory;
        const memory = try posix.mmap(null, @intCast(size), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        errdefer posix.munmap(memory);
        const pool = try shm.createPool(fd, size);
        defer pool.destroy();
        return .{
            .width = width,
            .height = height,
            .memory = memory,
            .wl_buffer = try pool.createBuffer(0, width, height, width * 4, .argb8888),
        };
    }

    fn deinit(self: *Buffer) void {
        self.wl_buffer.destroy();
        posix.munmap(self.memory);
    }

    fn pixels(self: *Buffer) []u32 {
        return @ptrCast(self.memory);
    }

    fn onEvent(_: *wl.Buffer, event: wl.Buffer.Event, self: *Buffer) void {
        switch (event) {
            .release => self.busy = false,
        }
    }
};

const log = std.log.scoped(.surface);
