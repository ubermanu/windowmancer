const std = @import("std");
const posix = std.posix;
const assert = std.debug.assert;
const mem = std.mem;
const log = std.log.scoped(.main);
const builtin = @import("builtin");

const build_options = @import("build_options");
const version = build_options.version;

const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const WindowManager = @import("WindowManager.zig");
const EventLoop = @import("EventLoop.zig");
const Ipc = @import("Ipc.zig");
const SocketConfig = @import("SocketConfig");
const Output = @import("Output.zig");
const WelcomeScreen = @import("WelcomeScreen.zig");

const util = @import("utils");
const fatal = @import("utils").fatal;
const oom = @import("utils").oom;
const spawnProcess = @import("utils").spawnProcess;
const flags = @import("utils").flags;
const fcft = @import("fcft");

const usage =
    \\Usage: wmcr [options]
    \\  or   river -c wmcr
    \\
    \\Options:
    \\  -h, --help           Print this help message and exit.
    \\  --version            Print the version number and exit.
    \\
    \\Environment:
    \\  WINDOWMANCER_INIT_PATH  Path to init executable, checked before XDG defaults.
    \\  WINDOWMANCER_LOG_LEVEL  Set the log level to error, warning, info, or debug.
    \\  WAYLAND_DISPLAY         Used to connect to the Wayland socket. Set by river.
;

pub const std_options: std.Options = .{
    // Tell std.log to leave all log level filtering to us.
    .log_level = .debug,
    .logFn = logFn,
};

const WaylandGlobals = struct {
    rwm: ?*river.WindowManagerV1 = null,
    xkb_bindings: ?*river.XkbBindingsV1 = null,
    layer_shell: ?*river.LayerShellV1 = null,
    input_manager: ?*river.InputManagerV1 = null,
    compositor: ?*wl.Compositor = null,
    shm: ?*wl.Shm = null,
};

pub fn main(init: std.process.Init) anyerror!void {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buffer: [64]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    var stderr_buffer: [64]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    const args = try init.minimal.args.toSlice(gpa);
    defer gpa.free(args);

    const result = flags.parser(&.{
        .{ .kind = .boolean, .opt = .{ .both = .{ .short = 'h', .long = "help" } } },
        .{ .kind = .boolean, .opt = .{ .long = "version" } },
    }).parse(args[1..]) catch {
        try stderr.writeAll(usage);
        try stderr.flush();
        std.process.exit(1);
    };

    if (result.flags.help) {
        try stdout.writeAll(usage);
        try stdout_writer.flush();
        std.process.exit(0);
    }

    if (result.args.len != 0) {
        log.err("unknown option '{s}'", .{result.args[0]});
        try stderr.writeAll(usage);
        try stderr_writer.flush();
        std.process.exit(1);
    }

    if (result.flags.version) {
        try stdout.writeAll(version ++ "\n");
        try stdout_writer.flush();
        std.process.exit(0);
    }

    if (init.minimal.environ.getPosix("WINDOWMANCER_LOG_LEVEL")) |level| {
        if (mem.eql(u8, level, "error")) {
            runtime_log_level = .err;
        } else if (mem.eql(u8, level, "warning")) {
            runtime_log_level = .warn;
        } else if (mem.eql(u8, level, "info")) {
            runtime_log_level = .info;
        } else if (mem.eql(u8, level, "debug")) {
            runtime_log_level = .debug;
        } else {
            fatal(.main, "invalid log level '{s}'", .{level});
        }
    }

    var wayland_globals = WaylandGlobals{};

    const display = wl.Display.connect(null) catch |err| switch (err) {
        error.ConnectFailed => fatal(.main, "Cannot connect to the Wayland socket. Is river running and the WAYLAND_DISPLAY environment variable set?", .{}),
    };
    defer display.disconnect();

    const registry = try display.getRegistry();
    defer registry.destroy();
    registry.setListener(*WaylandGlobals, registryListener, &wayland_globals);
    _ = display.roundtrip();

    const rwm = requireGlobal(wayland_globals.rwm, river.WindowManagerV1);
    const xkb_bindings = requireGlobal(wayland_globals.xkb_bindings, river.XkbBindingsV1);
    const layer_shell = requireGlobal(wayland_globals.layer_shell, river.LayerShellV1);
    const input_manager = requireGlobal(wayland_globals.input_manager, river.InputManagerV1);
    const compositor = requireGlobal(wayland_globals.compositor, wl.Compositor);
    const shm = requireGlobal(wayland_globals.shm, wl.Shm);

    _ = fcft.init(.auto, false, .warning);
    defer fcft.fini();

    const wm = try WindowManager.create(gpa, init.environ_map, display, rwm, xkb_bindings, layer_shell, compositor, shm, input_manager);
    defer wm.destroy();

    var socket_config = try SocketConfig.init(gpa);
    defer socket_config.deinit();

    const ipc = try Ipc.init(gpa, wm, socket_config.socket_path);

    // without this a disconnecting client can crash windowmancer with SIGPIPE while we
    // write its reply
    posix.sigaction(posix.SIG.PIPE, &.{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, null);

    const startup_command = try initPath(gpa, io, init.minimal.environ);
    defer if (startup_command) |cmd| gpa.free(cmd);
    if (startup_command) |cmd| spawnProcess(&[_][]const u8{cmd});

    const welcome_screen = if (startup_command == null)
        try WelcomeScreen.create(gpa, wm)
    else
        null;
    defer if (welcome_screen) |ws| ws.destroy();

    var event_loop = EventLoop.init(gpa, display, ipc);
    try event_loop.run();
}

fn bindGlobal(registry: *wl.Registry, global: anytype, comptime T: type, out: *?*T) void {
    if (mem.orderZ(u8, global.interface, T.interface.name) != .eq) return;
    if (global.version < T.generated_version) fatal(
        .main,
        "{s} version {d} or later required, river offers version {d}.",
        .{ T.interface.name, T.generated_version, global.version },
    );
    out.* = registry.bind(global.name, T, T.generated_version) catch oom();
}

fn requireGlobal(maybe: anytype, comptime T: type) *T {
    return maybe orelse fatal(
        .main,
        "river does not support the {s} protocol.",
        .{T.interface.name},
    );
}

fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, globals: *WaylandGlobals) void {
    switch (event) {
        .global => |global| {
            bindGlobal(registry, global, river.WindowManagerV1, &globals.rwm);
            bindGlobal(registry, global, river.XkbBindingsV1, &globals.xkb_bindings);
            bindGlobal(registry, global, river.LayerShellV1, &globals.layer_shell);
            bindGlobal(registry, global, river.InputManagerV1, &globals.input_manager);
            bindGlobal(registry, global, wl.Compositor, &globals.compositor);
            bindGlobal(registry, global, wl.Shm, &globals.shm);
        },
        .global_remove => {},
    }
}

/// Adpated from https://codeberg.org/river/river
/// SPDX-FileCopyrightText: © 2020 The River Developers
/// SPDX-License-Identifier: GPL-3.0-only
fn initPath(gpa: mem.Allocator, io: std.Io, environ: std.process.Environ) !?[:0]const u8 {
    const path = blk: {
        if (environ.getPosix("WINDOWMANCER_INIT_PATH")) |init_path| {
            break :blk try gpa.dupeSentinel(u8, init_path, 0);
        } else if (environ.getPosix("XDG_CONFIG_HOME")) |xdg_config_home| {
            break :blk try std.fs.path.joinZ(gpa, &[_][]const u8{ xdg_config_home, "windowmancer/init" });
        } else if (environ.getPosix("HOME")) |home| {
            break :blk try std.fs.path.joinZ(gpa, &[_][]const u8{ home, ".config/windowmancer/init" });
        } else {
            log.err("cannot find init executable", .{});
            return null;
        }
    };

    std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch |err| {
        log.err("failed to run init executable {s}: {s}", .{ path, @errorName(err) });
        gpa.free(path);
        return null;
    };

    return path;
}

/// Set the default log level based on the build mode.
var runtime_log_level: std.log.Level = switch (builtin.mode) {
    .Debug => .debug,
    .ReleaseSafe, .ReleaseFast, .ReleaseSmall => .info,
};

fn logFn(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.EnumLiteral),
    comptime format: []const u8,
    args: anytype,
) void {
    if (@backingInt(level) > @backingInt(runtime_log_level)) return;
    util.defaultLog(level, scope, format, args);
}

test {
    _ = @import("WorkspaceOutput.zig");
}
