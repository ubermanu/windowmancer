const std = @import("std");
const mem = std.mem;
const assert = std.debug.assert;
const Build = std.Build;

const manifest = @import("build.zig.zon");
const version = manifest.version;

const Translator = @import("translate_c").Translator;
const Scanner = @import("wayland").Scanner;

pub fn build(b: *Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const man_pages = b.option(
        bool,
        "man-pages",
        "Set to true to build man pages. Requires scdoc. Defaults to true if scdoc is found.",
    ) orelse (b.findProgram(.{ .names = &.{"scdoc"} }) != null);

    const full_version = blk: {
        if (mem.endsWith(u8, version, "-dev")) {
            var ret: u8 = undefined;

            const git_describe_long = b.runAllowFail(
                &.{ "git", "-C", b.fmt("{f}", .{b.root}), "describe", "--long" },
                &ret,
                .inherit,
            ) catch break :blk version;

            var it = mem.splitScalar(u8, mem.trim(u8, git_describe_long, &std.ascii.whitespace), '-');
            _ = it.next().?; // previous tag
            const commit_count = it.next().?;
            const commit_hash = it.next().?;
            assert(it.next() == null);
            assert(commit_hash[0] == 'g');

            // Follow semantic versioning, e.g. 0.2.0-dev.42+d1cf95b
            break :blk b.fmt(version ++ ".{s}+{s}", .{ commit_count, commit_hash[1..] });
        } else {
            break :blk version;
        }
    };

    const options = b.addOptions();
    options.addOption([]const u8, "version", full_version);

    const scanner = Scanner.create(b, .{});

    //scanner.addSystemProtocol("staging/ext-data-control/ext-data-control-v1.xml");
    scanner.addCustomProtocol(b.path("protocol/river-window-management-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-xkb-bindings-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-layer-shell-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-input-management-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/xdg-shell.xml"));
    scanner.addCustomProtocol(b.path("protocol/wlr-layer-shell-unstable-v1.xml"));

    // Pass the maximum version implemented by your wayland server or client.
    // Requests, events, enums, etc. from newer versions will not be generated,
    // ensuring forwards compatibility with newer protocol xml.
    scanner.generate("wl_compositor", 5);
    scanner.generate("wl_shm", 1);
    scanner.generate("wl_output", 4);
    scanner.generate("wl_seat", 7);
    scanner.generate("xdg_wm_base", 3);
    scanner.generate("zwlr_layer_shell_v1", 4);
    scanner.generate("river_window_manager_v1", 5);
    scanner.generate("river_xkb_bindings_v1", 2);
    scanner.generate("river_layer_shell_v1", 1);
    scanner.generate("river_input_manager_v1", 1);

    const wayland = b.createModule(.{ .root_source_file = scanner.result });

    const xkbcommon = b.dependency("xkbcommon", .{}).module("xkbcommon");
    const pixman = b.dependency("pixman", .{}).module("pixman");
    const fcft = b.dependency("fcft", .{}).module("fcft");

    const translate_c = b.dependency("translate_c", .{});

    const trans: Translator = .init(translate_c, .{
        .c_source_file = b.path("src/wmcr/c.h"),
        .target = target,
        .optimize = optimize,
        .link_system_libs = &.{
            .{ .name = "libevdev" },
        },
    });

    const socket_config = b.createModule(.{
        .root_source_file = b.path("src/common/SocketConfig.zig"),
        .target = target,
        .optimize = optimize,
    });

    const utils = b.createModule(.{
        .root_source_file = b.path("src/common/utils.zig"),
        .target = target,
        .optimize = optimize,
    });

    const wmcr = b.addExecutable(.{
        .name = "wmcr",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wmcr/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "c", .module = trans.mod },
            },
        }),
    });

    wmcr.root_module.addImport("wayland", wayland);
    wmcr.root_module.addImport("xkbcommon", xkbcommon);
    wmcr.root_module.addImport("pixman", pixman);
    wmcr.root_module.addImport("fcft", fcft);

    wmcr.root_module.addImport("SocketConfig", socket_config);
    wmcr.root_module.addImport("utils", utils);

    wmcr.root_module.linkSystemLibrary("wayland-client", .{});
    wmcr.root_module.linkSystemLibrary("xkbcommon", .{});
    wmcr.root_module.linkSystemLibrary("libevdev", .{});
    wmcr.root_module.linkSystemLibrary("pixman-1", .{});
    wmcr.root_module.linkSystemLibrary("fcft", .{});

    wmcr.root_module.addOptions("build_options", options);

    b.installArtifact(wmcr);

    const wmcrctl = b.addExecutable(.{
        .name = "wmcrctl",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wmcrctl/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    b.installArtifact(wmcrctl);

    const workspace_module = b.createModule(.{
        .root_source_file = b.path("src/workspace/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "wayland", .module = wayland },
            .{ .name = "xkbcommon", .module = xkbcommon },
            .{ .name = "pixman", .module = pixman },
            .{ .name = "fcft", .module = fcft },
            .{ .name = "utils", .module = utils },
        },
    });
    for ([_][]const u8{ "wayland-client", "wayland-cursor", "xkbcommon", "pixman-1", "fcft" }) |library| {
        workspace_module.linkSystemLibrary(library, .{});
    }
    const workspace = b.addExecutable(.{ .name = "wmcr-workspace", .root_module = workspace_module });
    // wmcrctl starts it, from this path next to its own folder.
    b.getInstallStep().dependOn(&b.addInstallArtifact(workspace, .{ .dest_dir = .{ .override = .{ .custom = "libexec/windowmancer" } } }).step);

    const test_step = b.step("test", "Run the unit tests");
    for ([_]*Build.Module{ workspace_module, utils, wmcrctl.root_module, wmcr.root_module }) |module| {
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    }

    if (man_pages) {
        inline for (.{
            "wmcrctl",
            "wmcr",
        }) |page| {
            // Workaround for https://github.com/ziglang/zig/issues/16369
            // Even passing a buffer to std.Build.Step.Run appears to be racy and occasionally deadlocks.
            const scdoc = b.addSystemCommand(&.{ "/bin/sh", "-c", "scdoc < doc/" ++ page ++ ".1.scd" });
            // This makes the caching work for the Workaround, and the extra argument is ignored by /bin/sh.
            scdoc.addFileArg(b.path("doc/" ++ page ++ ".1.scd"));

            const stdout = scdoc.captureStdOut(.{});
            b.getInstallStep().dependOn(&b.addInstallFile(stdout, "share/man/man1/" ++ page ++ ".1").step);
        }
    }
}
