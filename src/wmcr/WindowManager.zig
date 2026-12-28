const std = @import("std");
const mem = std.mem;
const posix = std.posix;
const linux = std.os.linux;
const log = std.log.scoped(.WindowManager);
const assert = std.debug.assert;

const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;
const xkb = @import("xkbcommon");

const Output = @import("Output.zig");
const WorkspaceOutput = @import("WorkspaceOutput.zig");
const Seat = @import("Seat.zig");
const Window = @import("Window.zig");
const Workspace = @import("Workspace.zig");
const Config = @import("Config.zig");
const InputManager = @import("InputManager.zig");
const XkbBinding = @import("XkbBinding.zig");
const PointerBinding = @import("PointerBinding.zig");
const OverlayLabel = @import("OverlayLabel.zig");
const BufferPool = @import("BufferPool.zig");
const cmd = @import("cmd.zig");
const fatal = @import("utils").fatal;
const oom = @import("utils").oom;
const u8To32 = @import("utils").u8To32;
const Rect = @import("utils").Rect;
const spawnProcess = @import("utils").spawnProcess;
const fcft = @import("fcft");

const Self = @This();

pub fn labelHeight(self: *const Self) i32 {
    const v_padding: i32 = 3;
    return self.font.ascent - self.font.descent + 2 * v_padding;
}

gpa: mem.Allocator,
environ_map: *std.process.Environ.Map,
display: *wl.Display,
rwm: *river.WindowManagerV1,
xkb_bindings: *river.XkbBindingsV1,
layer_shell: *river.LayerShellV1,
wl_compositor: *wl.Compositor,
wl_shm: *wl.Shm,

// There's always a workspace, if the last workspace is closed, a new one is created
workspaces: std.ArrayList(*Workspace) = .empty,
workspace_count: i32 = 0,

// Most recently used ordering for the workspaces
// The first workspace in this list is the current workspace
mru_workspaces: std.DoublyLinkedList = .{},

seats: std.ArrayList(*Seat) = .empty,
outputs: std.ArrayList(*Output) = .empty,

mode: []const u8,

// This map is only used to destroy the global Window object on WindowV1.closed
windows_by_object: std.AutoHashMapUnmanaged(*river.WindowV1, *Window) = .{},

windows_by_id: std.StringHashMapUnmanaged(*Window) = .{},

config: *Config,
input_manager: *InputManager,
font: *fcft.Font,
buffer_pool: BufferPool = .{},

// This is build when preparing for the render sequence and emptied after the render sequence
pending_render_order: std.ArrayList(*river.NodeV1) = .empty,
pending_labels: std.ArrayList(*OverlayLabel) = .empty,

pending_window_close: ?*river.WindowV1 = null,

pending_xkb_bindings_enable: std.ArrayList(*XkbBinding) = .empty,
pending_xkb_bindings_disable: std.ArrayList(*XkbBinding) = .empty,
pending_pointer_bindings_enable: std.ArrayList(*PointerBinding) = .empty,
pending_pointer_bindings_disable: std.ArrayList(*PointerBinding) = .empty,

// XkbBinding for only the Super key pressed by itself,
// not as a modifier
// TODO: https://codeberg.org/river/river/issues/1447
super_binding: ?*river.XkbBindingV1 = null,
pending_enable_super_binding: bool = true,
// This variable is updated whenever super is pressed/released
super_pressed: bool = false,

should_exit: bool = false,

repeat_timer_fd: posix.fd_t,
repeat_binding: ?*XkbBinding = null,

label_timer_fd: posix.fd_t,

pub fn create(
    gpa: mem.Allocator,
    environ_map: *std.process.Environ.Map,
    display: *wl.Display,
    rwm: *river.WindowManagerV1,
    xkb_bindings: *river.XkbBindingsV1,
    layer_shell: *river.LayerShellV1,
    wl_compositor: *wl.Compositor,
    wl_shm: *wl.Shm,
    input_manager_object: *river.InputManagerV1,
) !*Self {
    const config = try Config.create(gpa, environ_map);

    var font_spec: [256]u8 = undefined;
    const font_spec_z = try std.fmt.bufPrintSentinel(&font_spec, "{s}", .{config.label_font}, 0);
    const font_names = [_][*:0]const u8{font_spec_z};
    const font = try fcft.Font.fromName(@constCast(&font_names), null);
    errdefer font.destroy();

    const timerfd_rc = linux.timerfd_create(.MONOTONIC, .{ .NONBLOCK = true, .CLOEXEC = true });
    if (posix.errno(timerfd_rc) != .SUCCESS) return error.TimerfdFailed;
    const repeat_timer_fd: posix.fd_t = @intCast(timerfd_rc);
    errdefer _ = posix.system.close(repeat_timer_fd);

    const label_timerfd_rc = linux.timerfd_create(.MONOTONIC, .{ .NONBLOCK = true, .CLOEXEC = true });
    if (posix.errno(label_timerfd_rc) != .SUCCESS) return error.TimerfdFailed;
    const label_timer_fd: posix.fd_t = @intCast(label_timerfd_rc);
    errdefer _ = posix.system.close(label_timer_fd);

    const wm = try gpa.create(Self);
    wm.* = .{
        .gpa = gpa,
        .environ_map = environ_map,
        .display = display,
        .rwm = rwm,
        .xkb_bindings = xkb_bindings,
        .layer_shell = layer_shell,
        .wl_compositor = wl_compositor,
        .wl_shm = wl_shm,
        .config = config,
        .font = font,
        .input_manager = try InputManager.create(gpa, input_manager_object, config),
        .mode = try gpa.dupe(u8, "normal"),
        .repeat_timer_fd = repeat_timer_fd,
        .label_timer_fd = label_timer_fd,
    };

    // Default workspace
    try wm.newWorkspace(null);

    rwm.setListener(*Self, rwmListener, wm);
    _ = display.roundtrip();

    // Default key binding: exit on Control+Alt Delete
    try XkbBinding.create(
        wm,
        "normal",
        .{ .ctrl = true, .mod1 = true },
        @fromBackingInt(@intCast(xkb.Keysym.Delete)),
        .{ .exit = .{} },
        false,
    );
    wm.rwm.manageDirty();

    const super_binding = try xkb_bindings.getXkbBinding(
        wm.getSeat().river_seat,
        xkb.Keysym.Super_L,
        .{},
    );
    super_binding.setListener(*Self, superBindingListener, wm);
    wm.super_binding = super_binding;

    return wm;
}

pub fn destroy(self: *Self) void {
    for (self.workspaces.items) |x| {
        x.destroy();
    }
    self.workspaces.deinit(self.gpa);

    var it = self.windows_by_object.valueIterator();
    while (it.next()) |window| {
        window.*.destroy();
    }
    self.windows_by_object.deinit(self.gpa);
    self.windows_by_id.deinit(self.gpa);

    for (self.outputs.items) |x| {
        x.destroy();
    }
    self.outputs.deinit(self.gpa);

    for (self.seats.items) |x| {
        x.destroy();
    }
    self.seats.deinit(self.gpa);

    self.config.destroy();
    self.input_manager.destroy();
    self.font.destroy();
    self.buffer_pool.deinit(self.gpa);
    self.layer_shell.destroy();
    self.xkb_bindings.destroy();

    self.gpa.free(self.mode);

    if (self.super_binding) |b| b.destroy();

    _ = posix.system.close(self.repeat_timer_fd);
    _ = posix.system.close(self.label_timer_fd);

    self.pending_render_order.deinit(self.gpa);
    self.pending_labels.deinit(self.gpa);
    self.pending_xkb_bindings_enable.deinit(self.gpa);
    self.pending_xkb_bindings_disable.deinit(self.gpa);
    self.pending_pointer_bindings_enable.deinit(self.gpa);
    self.pending_pointer_bindings_disable.deinit(self.gpa);

    self.gpa.destroy(self);
}

pub fn sortOutputs(self: *Self) void {
    mem.sort(*Output, self.outputs.items, {}, Output.lessThan);
}

pub fn outputByName(self: *Self, name: []const u8) ?*Output {
    for (self.outputs.items) |o| {
        const n = o.name orelse continue;
        if (mem.eql(u8, n, name)) return o;
    }
    return null;
}

pub fn outputById(self: *Self, id: [16]u8) ?*Output {
    for (self.outputs.items) |o| {
        const oid = o.id();
        if (mem.eql(u8, &oid, &id)) return o;
    }
    return null;
}

fn targetWorkspaceOutput(self: *Self, workspace: *Workspace, target: cmd.Action.OutputTarget) ?*WorkspaceOutput {
    const output: *Output = switch (target) {
        .direction => return null,
        .id => |id| self.outputById(id) orelse {
            log.warn("no output {s}", .{id});
            return null;
        },
        .name => |name| self.outputByName(name) orelse {
            log.warn("no output '{s}'", .{name});
            return null;
        },
    };
    return workspace.workspaceOutputForOutput(output);
}

fn createWorkspace(self: *Self, name: ?[]const u8) !*Workspace {
    const workspace = try Workspace.create(self, name);
    try self.workspaces.append(self.gpa, workspace);

    for (self.outputs.items) |output| {
        const workspace_output = try WorkspaceOutput.create(workspace, output);
        try workspace.workspace_outputs.append(self.gpa, workspace_output);

        log.debug("WorkspaceOutput created for new new workspace and output {s}", .{output.name.?});

        // Keep the output focused from the previous workspace
        if (self.currentWorkspace()) |current| {
            if (current.focused) |focused| {
                if (mem.eql(u8, &focused.output_id, &workspace_output.output_id)) {
                    workspace.focused = workspace_output;
                }
            }
        }
    }

    if (workspace.focused == null and workspace.workspace_outputs.items.len > 0) {
        workspace.focused = workspace.workspace_outputs.items[0];
    }

    self.mru_workspaces.append(&workspace.mru_node);

    return workspace;
}

fn newWorkspace(self: *Self, name: ?[]const u8) !void {
    const previous_workspace = self.currentWorkspace();
    if (previous_workspace) |pc| {
        try pc.hideAll();
    }

    const workspace = try self.createWorkspace(name);
    self.updateMruWorkspace(workspace);
}

fn updateMruWorkspace(self: *Self, workspace: *Workspace) void {
    if (workspace.mru_node.prev != null or workspace.mru_node.next != null or self.mru_workspaces.first == &workspace.mru_node) {
        self.mru_workspaces.remove(&workspace.mru_node);
    }
    self.mru_workspaces.prepend(&workspace.mru_node);
}

pub fn currentWorkspace(self: *Self) ?*Workspace {
    const node = self.mru_workspaces.first orelse return null;
    return @fieldParentPtr("mru_node", node);
}

pub fn getSeat(self: Self) *Seat {
    if (self.seats.items.len == 0) {
        fatal(.WindowManager, "No seat", .{});
    }
    return self.seats.items[0];
}

fn rwmListener(rwm: *river.WindowManagerV1, event: river.WindowManagerV1.Event, self: *Self) void {
    switch (event) {
        .unavailable => {
            fatal(.WindowManager, "Error binding river-window-manager-v1. Perhaps another window manager is already running?", .{});
        },

        .finished => {
            rwm.destroy();
        },

        .manage_start => {
            log.debug("event: manage_start, current workspace: {any}", .{self.currentWorkspace().?.workspace_outputs});
            defer log.debug("request manage_finish sent", .{});
            defer self.rwm.manageFinish();

            // Set default output for layer surfaces
            if (self.currentWorkspace().?.focused) |wo| {
                if (wo.output) |output| {
                    output.layer_shell.setDefault();
                }
            }

            // Close window if pending for close
            if (self.pending_window_close) |w| {
                w.close();
                self.pending_window_close = null;
                // We can return here, the compositor will initiate a another manage sequence
                // afterwards due to the window close
                return;
            }

            // Apply workspace rules before calculating the layout.
            var windows = self.windows_by_object.valueIterator();
            while (windows.next()) |window| {
                const w = window.*;
                if (w.workspace_rule_applied) continue;
                // Mark first to avoid retrying on every manage sequence.
                w.workspace_rule_applied = true;
                const routed = self.routeWorkspaceRule(w) catch |err| {
                    log.err("failed to route window by workspace rule: {}", .{err});
                    while (w.workspace_windows.items.len > 0) {
                        w.workspace_windows.items[0].workspace_output.detachWindow(w);
                    }
                    self.currentWorkspace().?.newWindow(w) catch |e|
                        log.err("failed to attach window to current workspace: {}", .{e});
                    continue;
                };
                if (routed) w.routed_commit_pending = true;
            }

            // Prepare workspace
            for (self.workspaces.items) |workspace| workspace.computeLayout();
            const current = self.currentWorkspace().?;
            current.commit() catch oom();

            var pending_it = self.windows_by_object.valueIterator();
            while (pending_it.next()) |window| {
                const w = window.*;
                if (!w.routed_commit_pending) continue;
                if (w.workspace_windows.items.len == 0) {
                    w.routed_commit_pending = false;
                    continue;
                }

                var in_current = false;
                for (w.workspace_windows.items) |ww| {
                    if (ww.workspace_output.workspace == current) {
                        in_current = true;
                        break;
                    }
                }
                if (in_current) {
                    // already committed (and shown) above
                    w.routed_commit_pending = false;
                    continue;
                }

                const ww = w.workspace_windows.items[0];
                if (!w.fullscreen and ww.mode == .tiled and ww.tiled_rect == null) continue;
                ww.commit();
                w.pending_render = w.pending_render orelse .{};
                w.pending_render.?.visibility = .hide;
                w.routed_commit_pending = false;
            }

            var it = self.windows_by_object.valueIterator();
            while (it.next()) |window| {
                const w = window.*;
                defer w.pending_manage = null;

                if (w.pending_manage) |pending| {
                    if (pending.width != null and pending.height != null) {
                        w.river_window.proposeDimensions(pending.width.?, pending.height.?);
                    }
                    if (pending.focus) {
                        const seat = self.getSeat();
                        seat.river_seat.focusWindow(w.river_window);
                    }

                    if (pending.tiled) {
                        w.river_window.setTiled(Window.all_edges);
                    } else {
                        w.river_window.setTiled(Window.no_edges);
                    }
                    if (pending.fullscreen) |output| {
                        w.river_window.fullscreen(output);
                    }
                    if (pending.exit_fullscreen) {
                        w.river_window.exitFullscreen();
                    }
                    if (pending.inform_fullscreen) {
                        w.river_window.informFullscreen();
                    }
                    if (pending.inform_not_fullscreen) {
                        w.river_window.informNotFullscreen();
                    }
                    switch (pending.decoration) {
                        .ssd => w.river_window.useSsd(),
                        .csd => w.river_window.useCsd(),
                    }
                }
            }

            // Manage key bindings
            for (self.pending_xkb_bindings_enable.items) |binding| {
                binding.object.enable();
                binding.state = .enabled;
            }
            for (self.pending_xkb_bindings_disable.items) |binding| {
                binding.object.disable();
                binding.state = .disabled;
            }
            for (self.pending_pointer_bindings_enable.items) |binding| {
                binding.object.enable();
                binding.state = .enabled;
            }
            for (self.pending_pointer_bindings_disable.items) |binding| {
                binding.object.disable();
                binding.state = .disabled;
            }
            self.pending_xkb_bindings_enable.clearRetainingCapacity();
            self.pending_xkb_bindings_disable.clearRetainingCapacity();
            self.pending_pointer_bindings_enable.clearRetainingCapacity();
            self.pending_pointer_bindings_disable.clearRetainingCapacity();

            // extra binding for just the super key
            if (self.pending_enable_super_binding) {
                if (self.super_binding) |b| {
                    b.enable();
                    self.pending_enable_super_binding = false;
                }
            }

            // Manage seat
            const seat = self.getSeat();
            if (seat.pending_manage) |pending_manage| {
                if (pending_manage.op_start_pointer) {
                    seat.river_seat.opStartPointer();
                }
                if (pending_manage.op_end) {
                    if (seat.interactive_op == .@"move-window") {
                        if (self.currentWorkspace()) |workspace| {
                            if (workspace.focused) |source_wo| {
                                if (workspace.workspaceOutputAtPoint(seat.pointer_x, seat.pointer_y)) |target_wo| {
                                    if (target_wo != source_wo) {
                                        if (source_wo.focusedWindow()) |w| {
                                            workspace.sendWindow(w, source_wo, target_wo) catch oom();
                                            workspace.focused = target_wo;
                                        }
                                    }
                                }
                            }
                        }
                    }
                    seat.river_seat.opEnd();
                    seat.op_dx = null;
                    seat.op_dy = null;
                    seat.interactive_op = null;
                    seat.window_quadrant = null;
                    seat.drag_last_swap = null;
                    seat.scroll_workspace_output = null;
                }
            }
            seat.pending_manage = null;
        },

        .render_start => {
            log.debug("event: render_start", .{});
            defer rwm.renderFinish();

            // Commit overlay surfaces
            for (self.pending_labels.items) |o| o.applyPendingRender();
            self.pending_labels.clearRetainingCapacity();

            // Render Windows
            var it = self.windows_by_object.valueIterator();
            while (it.next()) |window| {
                const w = window.*;
                defer w.renderFrame() catch oom();
                if (w.pending_render) |pending| {
                    defer w.pending_render = null;

                    if (pending.visibility) |visibility| {
                        switch (visibility) {
                            .show => {
                                w.river_window.show();
                                w.shown = true;
                            },
                            .hide => {
                                w.river_window.hide();
                                w.shown = false;
                                // Position and borders do not matter if hidden anyway
                                continue;
                            },
                        }
                    }
                    if (pending.x != null and pending.y != null) {
                        w.river_node.setPosition(pending.x.?, pending.y.?);
                    }
                    if (pending.border_state) |border_state| {
                        w.border_state = border_state;
                        const c = w.borderColor().premultiplied();
                        w.river_window.setBorders(
                            Window.all_edges,
                            if (self.config.border_radius == 0) self.config.border_width else 0,
                            u8To32(c.r),
                            u8To32(c.g),
                            u8To32(c.b),
                            u8To32(c.a),
                        );
                    }
                    if (pending.clip_box) |box| {
                        w.river_window.setClipBox(box.x, box.y, box.width, box.height);
                    }
                }
            }

            // Presentation mode (tearing) per output
            for (self.outputs.items) |output| {
                if (output.pending_presentation) |mode| {
                    defer output.pending_presentation = null;
                    if (mode != output.applied_presentation) {
                        output.river_output.setPresentationMode(mode);
                        output.applied_presentation = mode;
                        log.debug("presentation mode for output {?s}: {s}", .{ output.name, @tagName(mode) });
                    }
                }
            }

            // Render order
            for (self.pending_render_order.items, 0..) |n, i| {
                if (i == 0) {
                    n.placeTop();
                } else {
                    n.placeBelow(self.pending_render_order.items[i - 1]);
                }
            }
            self.pending_render_order.clearRetainingCapacity();

            // Capture overlay indicator
            const show_capture = self.config.capture_indicator == .bar and self.anyCaptureActive();
            for (self.outputs.items) |output| {
                if (show_capture) {
                    output.capture_overlay.prepare(barFrame(output)) catch oom();
                } else {
                    output.capture_overlay.hide();
                }
                output.capture_overlay.applyPendingRender();
            }
        },

        .session_locked => self.switchMode("locked") catch oom(),

        .session_unlocked => self.switchMode("normal") catch oom(),

        .window => |ev| {
            log.debug("event: window {}", .{ev.id});
            Window.create(self, ev.id) catch oom();
        },

        .output => |ev| {
            log.debug("event: output {}", .{ev.id});
            Output.create(self, ev.id) catch oom();
        },

        .seat => |ev| {
            log.debug("event: seat {}", .{ev.id});
            const seat = Seat.create(self, ev.id) catch oom();
            self.seats.append(self.gpa, seat) catch oom();
        },
    }
}

pub fn doAction(self: *Self, action: cmd.Action) !void {
    var manage = true;
    switch (action) {
        .window => |window| {
            switch (window) {
                .focus => |f| {
                    switch (f) {
                        .direction => |dir| {
                            if (self.currentWorkspace().?.focused) |wo| {
                                switch (dir) {
                                    .next => wo.focusNextWindow(),
                                    .prev => wo.focusPreviousWindow(),
                                }
                            }
                        },
                        .id => |id| {
                            const w = self.windows_by_id.get(id[0..]) orelse {
                                log.warn("no window {s}", .{id});
                                return;
                            };
                            self.currentWorkspace().?.focus(w.river_window, false);
                        },
                    }
                },
                .swap => |swap| {
                    switch (swap) {
                        .direction => |dir| switch (dir) {
                            .next => {
                                if (self.currentWorkspace().?.focused) |wo| {
                                    wo.swapNextWindow();
                                }
                            },
                            .prev => {
                                if (self.currentWorkspace().?.focused) |wo| {
                                    wo.swapPreviousWindow();
                                }
                            },
                        },
                        .ids => |ids| {
                            const workspace = self.currentWorkspace() orelse return;
                            const a = self.windows_by_id.get(ids.a[0..]) orelse {
                                log.warn("no window {s}", .{ids.a});
                                return;
                            };
                            const b = if (ids.b) |id| self.windows_by_id.get(id[0..]) orelse {
                                log.warn("no window {s}", .{id});
                                return;
                            } else blk: {
                                const wo = workspace.focused orelse return;
                                break :blk wo.stack.focusedWindow() orelse return;
                            };
                            try workspace.swapWindows(a, b);
                        },
                    }
                },
                .zoom => {
                    const workspace = self.currentWorkspace() orelse return;
                    const wo = workspace.focused orelse return;
                    const focus_first = wo.stack.focusedWindow() orelse return;
                    const focus_first_id = focus_first.id orelse return;
                    const layout_first = if (wo.stack.layout_first) |node| node.workspace_window.window else return;
                    const layout_first_id = layout_first.id orelse return;
                    if (mem.eql(u8, &layout_first_id, &focus_first_id)) {
                        wo.swapNextWindow();
                    } else {
                        try workspace.swapWindows(layout_first, focus_first);
                    }
                },
                .send => |target| {
                    const workspace = self.currentWorkspace() orelse return;
                    switch (target) {
                        .direction => |dir| switch (dir) {
                            .next => try workspace.sendWindowNext(),
                            .prev => try workspace.sendWindowPrevious(),
                        },
                        else => {
                            const wo = self.targetWorkspaceOutput(workspace, target) orelse return;
                            try workspace.sendWindowTo(wo);
                        },
                    }
                },
                .attach => |id| {
                    const workspace = self.currentWorkspace() orelse return;
                    const w = self.windows_by_id.get(id[0..]) orelse return;
                    const wo = workspace.focused orelse return;
                    try wo.attachWindow(w);
                    workspace.focus(w.river_window, false);
                },
                .detach => |maybe_id| {
                    if (maybe_id) |id| {
                        if (self.currentWorkspace()) |workspace| {
                            if (self.windows_by_id.get(id[0..])) |w| {
                                workspace.detachWindow(w);
                            }
                        }
                    } else {
                        if (self.currentWorkspace().?.focused) |wo| {
                            wo.detachFocusedWindow();
                        }
                    }
                },
                .toggle => |id| {
                    if (self.currentWorkspace()) |workspace| {
                        if (self.windows_by_id.get(id[0..])) |w| {
                            if (workspace.findWorkspaceOutput(w) != null) {
                                workspace.detachWindow(w);
                            } else if (workspace.focused) |focused_wo| {
                                try focused_wo.attachWindow(w);
                            }
                        }
                    }
                },
                .close => |maybe_id| {
                    const w: *Window = if (maybe_id) |id| blk: {
                        break :blk self.windows_by_id.get(id[0..]) orelse {
                            log.warn("no window {s}", .{id});
                            return;
                        };
                    } else blk: {
                        const wo = self.currentWorkspace().?.focused orelse return;
                        break :blk wo.focusedWindow() orelse return;
                    };
                    self.pending_window_close = w.river_window;
                },
                .float => {
                    if (self.currentWorkspace().?.focused) |wo| {
                        wo.toggleFloat();
                    }
                },
                .fullscreen => {
                    if (self.currentWorkspace().?.focused) |wo| {
                        wo.toggleFullscreen();
                    }
                },
                .merge => |side| {
                    if (self.currentWorkspace().?.focused) |wo| {
                        switch (side) {
                            .left => wo.mergeLeftWindow(),
                            .right => wo.mergeRightWindow(),
                        }
                    }
                },
                .split => |side| {
                    if (self.currentWorkspace().?.focused) |wo| {
                        switch (side) {
                            .left => wo.splitLeftWindow(),
                            .right => wo.splitRightWindow(),
                        }
                    }
                },
                .resize => |r| {
                    if (self.currentWorkspace().?.focused) |wo| {
                        const width: ?[]const u8 = if (r.dimension == .width) r.value else null;
                        const height: ?[]const u8 = if (r.dimension == .height) r.value else null;
                        try wo.resizeByValue(width, height);
                    }
                },
            }
        },
        .output => |output| {
            switch (output) {
                .focus => |target| {
                    const workspace = self.currentWorkspace() orelse return;
                    switch (target) {
                        .direction => |dir| switch (dir) {
                            .next => workspace.focusNextOutput(),
                            .prev => workspace.focusPreviousOutput(),
                        },
                        else => {
                            const wo = self.targetWorkspaceOutput(workspace, target) orelse return;
                            workspace.focused = wo;
                        },
                    }
                },
            }
        },
        .workspace => |workspace_action| {
            switch (workspace_action) {
                .@"switch" => |sw| {
                    switch (sw) {
                        .last => {
                            if (self.mru_workspaces.first) |cur| {
                                if (cur.next) |last_active| {
                                    const last_workspace: *Workspace = @fieldParentPtr("mru_node", last_active);
                                    try self.currentWorkspace().?.hideAll();
                                    self.updateMruWorkspace(last_workspace);
                                    log.info("switched to workspace '{s}'", .{last_workspace.name});
                                }
                            }
                        },
                        .name => |name| for (self.workspaces.items) |workspace| {
                            if (mem.eql(u8, name, workspace.name)) {
                                try self.currentWorkspace().?.hideAll();
                                self.updateMruWorkspace(workspace);
                                log.info("switched to workspace '{s}'", .{workspace.name});
                                break;
                            }
                        } else {
                            log.warn("no workspace '{s}'", .{name});
                        },
                    }
                },
                .new => |name| try self.newWorkspace(name),
                .rename => |rename| {
                    const workspace = if (rename.old_name) |old| blk: {
                        for (self.workspaces.items) |c| {
                            if (mem.eql(u8, old, c.name)) break :blk c;
                        }
                        log.warn("no workspace '{s}'", .{old});
                        return;
                    } else self.currentWorkspace() orelse return;
                    if (self.workspaceExists(rename.name)) return error.WorkspaceExists;
                    const new_name = try self.gpa.dupe(u8, rename.name);
                    log.info("workspace '{s}' renamed to '{s}'", .{ workspace.name, new_name });
                    self.gpa.free(workspace.name);
                    workspace.name = new_name;
                },
                .close => |maybe_name| {
                    const workspace: *Workspace = blk: {
                        if (maybe_name) |name| {
                            for (self.workspaces.items) |c| {
                                if (mem.eql(u8, name, c.name)) {
                                    if (c.mru_node.prev != null or
                                        c.mru_node.next != null or
                                        self.mru_workspaces.first == &c.mru_node)
                                    {
                                        self.mru_workspaces.remove(&c.mru_node);
                                    }
                                    break :blk c;
                                }
                            }
                            log.warn("no workspace '{s}'", .{name});
                            return;
                        }
                        break :blk @fieldParentPtr("mru_node", self.mru_workspaces.popFirst().?);
                    };
                    try workspace.hideAll();
                    for (self.workspaces.items, 0..) |c, i| {
                        if (c == workspace) {
                            _ = self.workspaces.orderedRemove(i);
                            break;
                        }
                    }
                    log.info("workspace '{s}' closed", .{workspace.name});
                    workspace.destroy();
                    if (self.currentWorkspace() == null) {
                        try self.newWorkspace(null);
                    }
                },
            }
        },
        .layout => |layout| {
            switch (layout) {
                .set => |args| {
                    if (self.currentWorkspace().?.focused) |wo| {
                        try wo.setLayoutParam(args.name, args.key, args.value);
                    }
                },
                .@"switch" => |mode| {
                    switch (mode) {
                        .next => {
                            if (self.currentWorkspace().?.focused) |wo| {
                                wo.switchLayoutNext();
                            }
                        },
                        .prev => {
                            if (self.currentWorkspace().?.focused) |wo| {
                                wo.switchLayoutPrev();
                            }
                        },
                        .name => |str| {
                            if (self.currentWorkspace().?.focused) |wo| {
                                try wo.switchLayoutByName(str);
                            }
                        },
                    }
                },
            }
        },
        .config => |config| {
            switch (config) {
                .kv => |args| {
                    if (std.mem.eql(u8, args.key, "label-font")) {
                        try self.loadFont(args.value);
                        try self.config.setParam(args.key, args.value);
                    } else if (std.mem.eql(u8, args.key, "label-font-color") or
                        std.mem.eql(u8, args.key, "label-background-color") or
                        std.mem.eql(u8, args.key, "label-highlight-color"))
                    {
                        try self.config.setParam(args.key, args.value);
                        self.rwm.manageDirty();
                    } else {
                        try self.config.setParam(args.key, args.value);
                    }

                    if (std.mem.eql(u8, args.key, "cursor-theme") or
                        std.mem.eql(u8, args.key, "cursor-size"))
                    {
                        try self.environ_map.put("XCURSOR_THEME", self.config.cursor_theme);

                        var size_buf: [10]u8 = undefined;
                        const size = try std.fmt.bufPrint(&size_buf, "{d}", .{self.config.cursor_size});
                        try self.environ_map.put("XCURSOR_SIZE", size);

                        try self.getSeat().setCursorTheme();
                    }
                },
                .layout_kv => |args| try self.config.setLayoutParam(args.layout, args.key, args.value),
                .repeat => |args| {
                    self.config.repeat_rate = args.rate;
                    self.config.repeat_delay = args.delay;
                    self.input_manager.applyRepeatInfo();
                },
            }
        },
        .exec => |args| {
            spawnProcess(args);
            manage = false;
        },
        .sh => |arg| {
            spawnProcess(&.{ "/bin/sh", "-c", arg });
            manage = false;
        },
        .mode => |op| {
            switch (op) {
                .declare => |name| {
                    if (self.config.modes.get(name) != null) {
                        log.info("mode {s} already exist", .{name});
                        return;
                    }
                    const mode = try self.gpa.create(Config.Mode);
                    mode.* = .{};
                    try self.config.modes.put(
                        self.gpa,
                        try self.gpa.dupe(u8, name),
                        mode,
                    );
                },
                .enter => |new_mode| {
                    if (mem.eql(u8, self.mode, "locked")) return error.LeaveLockedMode;
                    if (mem.eql(u8, new_mode, "locked")) return error.EnterLockedMode;
                    if (mem.eql(u8, new_mode, self.mode)) return;
                    if (self.config.modes.get(new_mode) == null) return error.ModeNotExisting;
                    try self.switchMode(new_mode);
                },
            }
        },
        .exit => |opts| {
            if (opts.windowmancer_only) {
                self.should_exit = true;
            } else {
                self.rwm.exitSession();
            }
        },
    }
    if (manage) {
        self.rwm.manageDirty();
    }
}

pub fn doConfigAction(self: *Self, config_action: cmd.ConfigAction) !void {
    switch (config_action) {
        .binding => |binding| {
            switch (binding) {
                .set => |binding_args| {
                    try XkbBinding.create(
                        self,
                        binding_args.mode,
                        binding_args.modifiers,
                        binding_args.keysym,
                        binding_args.action,
                        binding_args.repeat,
                    );
                },
                .unset => |unset_args| {
                    const mode = self.config.modes.get(unset_args.mode) orelse return;
                    const key = XkbBinding.Key{
                        .modifiers = unset_args.modifiers,
                        .keysym = unset_args.keysym,
                    };
                    if (mode.xkb_bindings.fetchRemove(key)) |entry| {
                        entry.value.destroy();
                    }
                },
            }
        },
        .@"pointer-binding" => |pointer_binding| {
            switch (pointer_binding) {
                .set => |pointer_binding_args| {
                    const b = try PointerBinding.create(
                        self.getSeat(),
                        pointer_binding_args.mode,
                        pointer_binding_args.modifiers,
                        pointer_binding_args.event_code,
                        pointer_binding_args.pointer_action,
                    );

                    var mode = self.config.modes.get(pointer_binding_args.mode) orelse {
                        b.destroy();
                        return error.ModeNotExisting;
                    };
                    const key = PointerBinding.Key{
                        .modifiers = b.modifiers,
                        .event_code = b.event_code,
                    };

                    const gop = try mode.pointer_bindings.getOrPut(self.gpa, key);
                    if (gop.found_existing) {
                        log.warn("overriding existing pointer binding in mode '{s}'", .{b.mode});
                        inline for (&.{ &self.pending_pointer_bindings_enable, &self.pending_pointer_bindings_disable }) |pending| {
                            if (std.mem.findScalar(*PointerBinding, pending.items, gop.value_ptr.*)) |pending_index| {
                                _ = pending.swapRemove(pending_index);
                            }
                        }
                        gop.value_ptr.*.destroy();
                    }
                    gop.value_ptr.* = b;

                    if (mem.eql(u8, b.mode, self.mode)) {
                        try self.pending_pointer_bindings_enable.append(self.gpa, b);
                    }
                },
                .unset => |unset_args| {
                    const mode = self.config.modes.get(unset_args.mode) orelse return;
                    const key = PointerBinding.Key{
                        .modifiers = unset_args.modifiers,
                        .event_code = unset_args.event_code,
                    };
                    if (mode.pointer_bindings.fetchRemove(key)) |entry| {
                        entry.value.destroy();
                    }
                },
            }
        },
        .rule => |rule| {
            switch (rule) {
                .add => |args| {
                    const window_rule: Config.WindowRule = .{
                        .app_id = args.app_id,
                        .title = args.title,
                    };
                    const list = self.config.rules.getPtr(args.kind.ruleListId());

                    log.debug("adding rule: kind={s}, app_id={?s}, title={?s}, args={any}", .{
                        @tagName(args.kind),
                        args.app_id,
                        args.title,
                        args.args,
                    });

                    try list.put(self.gpa, window_rule, .{
                        .polarity = args.kind.positive(),
                        .args = args.args,
                    });
                },
                .del => |args| {
                    const window_rule: Config.WindowRule = .{
                        .app_id = args.app_id,
                        .title = args.title,
                    };
                    const list = self.config.rules.getPtr(args.kind.ruleListId());
                    list.remove(self.gpa, window_rule);
                },
            }
        },
    }
    self.rwm.manageDirty();
}

fn switchMode(self: *Self, new_mode: []const u8) !void {
    // set bindings from previous mode to disable
    var it_xkb = self.config.modes.get(self.mode).?.xkb_bindings.valueIterator();
    while (it_xkb.next()) |b| {
        try self.pending_xkb_bindings_disable.append(self.gpa, b.*);
    }
    var it_pointer = self.config.modes.get(self.mode).?.pointer_bindings.valueIterator();
    while (it_pointer.next()) |b| {
        try self.pending_pointer_bindings_disable.append(self.gpa, b.*);
    }

    // set bindings from new mode to enable
    it_xkb = self.config.modes.get(new_mode).?.xkb_bindings.valueIterator();
    while (it_xkb.next()) |b| {
        try self.pending_xkb_bindings_enable.append(self.gpa, b.*);
    }
    it_pointer = self.config.modes.get(new_mode).?.pointer_bindings.valueIterator();
    while (it_pointer.next()) |b| {
        try self.pending_pointer_bindings_enable.append(self.gpa, b.*);
    }

    self.gpa.free(self.mode);
    self.mode = try self.gpa.dupe(u8, new_mode);
}

pub fn matchRule(self: *Self, id: Config.RuleListId, window: *Window) ?Config.RuleValue {
    return self.config.rules.getPtr(id).match(window.app_id, window.title);
}

fn anyCaptureActive(self: *Self) bool {
    var it = self.windows_by_object.valueIterator();
    while (it.next()) |w| if (w.*.capture_sessions > 0) return true;
    for (self.outputs.items) |o| if (o.capture_sessions > 0) return true;
    return false;
}

// reserved layer-shell area of an output (output rect minus non_exclusive_area)
// one rect per edge. Top/bottom span full width, left/right only the height between the former
fn barFrame(output: *Output) [4]?Rect {
    const ox = output.x orelse return .{ null, null, null, null };
    const oy = output.y orelse return .{ null, null, null, null };
    const ow = output.width orelse return .{ null, null, null, null };
    const oh = output.height orelse return .{ null, null, null, null };
    const ix = output.non_exclusive_area_x orelse return .{ null, null, null, null };
    const iy = output.non_exclusive_area_y orelse return .{ null, null, null, null };
    const iw = output.non_exclusive_area_width orelse return .{ null, null, null, null };
    const ih = output.non_exclusive_area_height orelse return .{ null, null, null, null };

    const top: Rect = .{ .x = ox, .y = oy, .width = ow, .height = iy - oy };
    const bottom: Rect = .{ .x = ox, .y = iy + ih, .width = ow, .height = (oy + oh) - (iy + ih) };
    const left: Rect = .{ .x = ox, .y = iy, .width = ix - ox, .height = ih };
    const right: Rect = .{ .x = ix + iw, .y = iy, .width = (ox + ow) - (ix + iw), .height = ih };
    return .{
        if (top.height > 0) top else null,
        if (bottom.height > 0) bottom else null,
        if (left.width > 0) left else null,
        if (right.width > 0) right else null,
    };
}

/// Returns true only if a workspace rule actually routed the window.
pub fn routeWorkspaceRule(self: *Self, window: *Window) !bool {
    const rule = self.matchRule(.workspace, window) orelse {
        return false;
    };

    const names = rule.args orelse return false;

    while (window.workspace_windows.items.len > 0) {
        window.workspace_windows.items[0].workspace_output.detachWindow(window);
    }

    for (names) |name| {
        var target: ?*Workspace = null;
        for (self.workspaces.items) |workspace| {
            if (mem.eql(u8, workspace.name, name)) {
                target = workspace;
                break;
            }
        }
        if (target == null) {
            target = try self.createWorkspace(name);
        }

        const workspace = target.?;

        var output: ?*WorkspaceOutput = null;
        if (workspace.focused) |focused| {
            output = focused;
        } else if (workspace.workspace_outputs.items.len > 0) {
            output = workspace.workspace_outputs.items[0];
        }

        if (output) |wo| {
            try wo.attachWindow(window);
        } else {
            try workspace.newWindow(window);
        }
    }

    // Keep windows routed only to inactive workspaces hidden until switched to.
    var attached_to_current = false;
    if (self.currentWorkspace()) |current| {
        for (window.workspace_windows.items) |ww| {
            if (ww.workspace_output.workspace == current) {
                attached_to_current = true;
                break;
            }
        }
    }
    if (!attached_to_current) {
        window.pending_render = window.pending_render orelse .{};
        window.pending_render.?.visibility = .hide;
    }

    // Restore floating state after routing.
    window.ensureFloatState();
    return true;
}

fn superBindingListener(_: *river.XkbBindingV1, event: river.XkbBindingV1.Event, self: *Self) void {
    switch (event) {
        .pressed => self.super_pressed = true,
        .released => self.super_pressed = false,
        .stop_repeat => {},
    }
}

pub fn armRepeat(self: *Self, binding: *XkbBinding) void {
    // 40/400 are the defaults from river
    const rate = self.config.repeat_rate orelse 40;
    const delay = self.config.repeat_delay orelse 400;

    self.repeat_binding = binding;

    const spec = linux.itimerspec{
        .it_value = .{
            .sec = @intCast(@divTrunc(delay, 1000)),
            .nsec = @intCast(@rem(delay, 1000) * 1_000_000),
        },
        .it_interval = .{
            .sec = 0,
            .nsec = @intCast(@divTrunc(1_000_000_000, rate)),
        },
    };
    _ = linux.timerfd_settime(self.repeat_timer_fd, .{}, &spec, null);
}

pub fn disarmRepeat(self: *Self) void {
    self.repeat_binding = null;
    const spec = linux.itimerspec{
        .it_value = .{ .sec = 0, .nsec = 0 },
        .it_interval = .{ .sec = 0, .nsec = 0 },
    };
    _ = linux.timerfd_settime(self.repeat_timer_fd, .{}, &spec, null);
}

pub fn fireRepeat(self: *Self) !void {
    var count: u64 = undefined;
    _ = posix.system.read(self.repeat_timer_fd, @ptrCast(&count), @sizeOf(u64));

    const binding = self.repeat_binding orelse return;
    for (0..count) |_| {
        self.doAction(binding.action) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.NoFont => return err,
            error.EnterLockedMode,
            error.LeaveLockedMode,
            error.ModeNotExisting,
            error.UnknownLayout,
            error.UnknownLayoutParam,
            error.UnknownConfigParam,
            error.NoSpaceLeft,
            error.InvalidValue,
            error.InvalidCharacter,
            error.Overflow,
            error.WorkspaceExists,
            => |e| log.err("repeat action error: {s}", .{@errorName(e)}),
        };
    }
}

pub fn armLabelTimer(self: *Self) void {
    const ms: u64 = @intCast(@max(0, self.config.label_timeout_ms));
    const spec = linux.itimerspec{
        .it_value = .{
            .sec = @intCast(ms / 1000),
            .nsec = @intCast((ms % 1000) * 1_000_000),
        },
        .it_interval = .{ .sec = 0, .nsec = 0 },
    };
    _ = linux.timerfd_settime(self.label_timer_fd, .{}, &spec, null);
}

pub fn fireLabelTimeout(self: *Self) void {
    var count: u64 = undefined;
    _ = posix.system.read(self.label_timer_fd, @ptrCast(&count), @sizeOf(u64));
    self.rwm.manageDirty();
}

pub fn nowMs(_: *const Self) i64 {
    var ts: linux.timespec = undefined;
    // never show on fail
    if (linux.clock_gettime(.MONOTONIC, &ts) != 0) return std.math.maxInt(i64);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

pub fn workspaceExists(self: Self, name: []const u8) bool {
    for (self.workspaces.items) |c| {
        if (mem.eql(u8, name, c.name)) return true;
    }
    return false;
}

fn loadFont(self: *Self, font_spec_str: []const u8) !void {
    var font_spec: [256]u8 = undefined;
    const font_spec_z = try std.fmt.bufPrintSentinel(&font_spec, "{s}", .{font_spec_str}, 0);
    const font_names = [_][*:0]const u8{font_spec_z};
    const font = try fcft.Font.fromName(@constCast(&font_names), null);
    self.font.destroy();
    self.font = font;
    self.rwm.manageDirty();
}
