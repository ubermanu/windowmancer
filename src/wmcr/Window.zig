const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = mem.Allocator;
const log = std.log.scoped(.Window);

const wayland = @import("wayland");
const river = wayland.client.river;
const PresentationMode = river.OutputV1.PresentationMode;

const WindowManager = @import("WindowManager.zig");
const WorkspaceWindow = @import("WorkspaceWindow.zig");
const Output = @import("Output.zig");
const WindowFrame = @import("WindowFrame.zig");
const oom = @import("utils").oom;
const Rect = @import("utils").Rect;
const Color = @import("utils").Color;

const Self = @This();

wm: *WindowManager,
gpa: Allocator,
river_window: *river.WindowV1,
river_node: *river.NodeV1,

app_id: ?[]const u8 = null,
title: ?[]const u8 = null,
// This is the ext-foreign-toplevel-list-v1 identifier
// wlroots implements this as a 32-digit hex string
id: ?[32]u8 = null,
unreliable_pid: ?i32 = null,

width: i32 = 0,
height: i32 = 0,

// dimension hints
min_width: i32 = 0,
min_height: i32 = 0,
max_width: i32 = 0,
max_height: i32 = 0,
has_parent: bool = false,

fullscreen: bool = false,
applied_fullscreen_output: ?*river.OutputV1 = null,

presentation_hint: PresentationMode = .vsync,

capture_sessions: u32 = 0,

// WorkspaceWindows representing this window, one per workspace it is
// attached to.
workspace_windows: std.ArrayList(*WorkspaceWindow) = .empty,
workspace_rule_applied: bool = false,
routed_commit_pending: bool = false,

frame: ?*WindowFrame = null,
shown: bool = true,
border_state: BorderState = .unfocused,

// These are pending changes to be committed via the protocol,
// set to null after the manage/render sequence
pending_manage: ?PendingManage = null,
pending_render: ?PendingRender = null,

pub fn create(wm: *WindowManager, river_window: *river.WindowV1) !void {
    const river_node = try river_window.getNode();
    const gpa = wm.gpa;
    const new_window = try gpa.create(Self);
    new_window.* = .{
        .wm = wm,
        .gpa = gpa,
        .river_window = river_window,
        .river_node = river_node,
    };
    river_window.setListener(*Self, windowListener, new_window);

    try wm.windows_by_object.put(gpa, river_window, new_window);

    try wm.currentWorkspace().?.newWindow(new_window);
    log.debug("window created and attached to workspace {s}", .{wm.currentWorkspace().?.name});
}

pub fn destroy(self: *Self) void {
    if (self.frame) |frame| frame.destroy();
    self.workspace_windows.deinit(self.gpa);
    if (self.app_id) |app_id| self.gpa.free(app_id);
    if (self.title) |title| self.gpa.free(title);
    self.river_node.destroy();
    self.river_window.destroy();
    self.gpa.destroy(self);
}

fn windowListener(river_window: *river.WindowV1, event: river.WindowV1.Event, self: *Self) void {
    switch (event) {
        .closed => {
            // Remove window from all workspaces
            for (self.wm.workspaces.items) |workspace| {
                for (workspace.workspace_outputs.items) |workspace_output| {
                    workspace_output.windowClosed(river_window);
                }
                // If no output is connected, window is in haven
                for (workspace.haven.items, 0..) |hw, i| {
                    if (hw == self) {
                        _ = workspace.haven.orderedRemove(i);
                        break;
                    }
                }
            }
            // Remove from global maps and destroy
            assert(self.wm.windows_by_object.remove(river_window));
            assert(self.wm.windows_by_id.remove(self.id.?[0..]));
            self.destroy();
        },
        .dimensions_hint => |ev| {
            self.min_width = ev.min_width;
            self.min_height = ev.min_height;
            self.max_width = ev.max_width;
            self.max_height = ev.max_height;
            if (self.hasFixedSize()) {
                self.setFloating(true);
                // Re-apply window rule just in case it got overridden
                self.ensureFloatState();
            }
        },
        .dimensions => |ev| {
            self.width = ev.width;
            self.height = ev.height;
            self.onDimensions(ev.width, ev.height);
        },
        .app_id => |ev| {
            if (ev.app_id) |x| {
                if (self.app_id) |s| self.gpa.free(s);
                self.app_id = self.gpa.dupe(u8, mem.span(x)) catch oom();
                self.ensureFloatState();
            }
        },
        .title => |ev| {
            if (ev.title) |x| {
                if (self.title) |s| self.gpa.free(s);
                self.title = self.gpa.dupe(u8, mem.span(x)) catch oom();
                self.ensureFloatState();
            }
        },
        .parent => |ev| {
            self.has_parent = ev.parent != null;
            if (self.has_parent) {
                self.setFloating(true);
                // Re-apply window rule just in case it got overridden
                self.ensureFloatState();
            }
        },
        .decoration_hint => {},
        .pointer_move_requested => {},
        .pointer_resize_requested => {},
        .show_window_menu_requested => {},
        .maximize_requested => {},
        .unmaximize_requested => {},
        .fullscreen_requested => self.fullscreen = true,
        .exit_fullscreen_requested => self.fullscreen = false,
        .minimize_requested => {},
        .unreliable_pid => |ev| {
            self.unreliable_pid = ev.unreliable_pid;
        },
        .identifier => |ev| {
            var id: [32]u8 = undefined;
            @memcpy(&id, ev.identifier);
            self.id = id;
            self.wm.windows_by_id.put(self.gpa, self.id.?[0..], self) catch oom();
        },
        .presentation_hint => |ev| {
            self.presentation_hint = ev.hint;
            log.debug("presentation_hint for {?s}: {s}", .{ self.app_id, @tagName(ev.hint) });
        },
        .capture_sessions => |ev| {
            self.capture_sessions = ev.count;
        },
    }
}

/// Centers floating windows that havn't been positioned yet
fn onDimensions(self: *Self, w: i32, h: i32) void {
    for (self.wm.workspaces.items) |workspace| {
        for (workspace.workspace_outputs.items) |wo| {
            const node = wo.stack.object_map.get(self.river_window) orelse continue;
            const workspace_window = node.workspace_window;
            if (workspace_window.mode != .floating) continue;
            if (workspace_window.floating_rect != null) continue;
            const output = wo.output orelse continue;
            workspace_window.floating_rect = .{
                .x = output.x.? + @divTrunc(output.width.?, 2) - @divTrunc(w, 2),
                .y = output.y.? + @divTrunc(output.height.?, 2) - @divTrunc(h, 2),
                .width = w,
                .height = h,
            };
            workspace_window.commit();
        }
    }
}

/// To be run during a render sequence
pub fn renderFrame(self: *Self) !void {
    const config = self.wm.config;
    if (self.fullscreen or config.border_radius == 0 or config.border_width == 0) {
        if (self.frame) |frame| frame.hide();
        return;
    }
    if (!self.shown or self.width == 0 or self.height == 0) return;

    const frame = self.frame orelse try WindowFrame.create(self.gpa, self.wm, self.river_window);
    self.frame = frame;
    try frame.show(.{
        .width = self.width,
        .height = self.height,
        .border_width = config.border_width,
        .radius = config.border_radius,
        .color = self.borderColor(),
    });
}

pub fn borderColor(self: Self) Color {
    const config = self.wm.config;
    return switch (self.border_state) {
        .focused => config.border_color_focused,
        .captured => config.border_color_captured,
        .unfocused => config.border_color_unfocused,
    };
}

pub fn commitFullscreen(self: *Self, output: *Output) void {
    self.pending_manage = self.pending_manage orelse .{};
    self.pending_manage.?.tiled = false;
    if (self.applied_fullscreen_output != output.river_output) {
        self.pending_manage.?.fullscreen = output.river_output;
        self.pending_manage.?.inform_fullscreen = true;
        self.applied_fullscreen_output = output.river_output;
    }
}

pub fn commitExitFullscreen(self: *Self) void {
    if (self.applied_fullscreen_output != null) {
        self.pending_manage = self.pending_manage orelse .{};
        self.pending_manage.?.exit_fullscreen = true;
        self.pending_manage.?.inform_not_fullscreen = true;
        self.applied_fullscreen_output = null;
    }
}

fn setFloating(self: *Self, floating: bool) void {
    const target: WorkspaceWindow.Mode = if (floating) .floating else .tiled;
    for (self.workspace_windows.items) |ww| {
        if (ww.mode != target) {
            ww.workspace_output.stack.setMode(ww, target);
        }
    }
}

pub fn ensureFloatState(self: *Self) void {
    if (self.wm.matchRule(.float, self)) |float| {
        self.setFloating(float.polarity);
        return;
    }
    if (self.has_parent or self.hasFixedSize()) {
        self.setFloating(true);
    }
}

fn hasFixedSize(self: Self) bool {
    return self.min_width != 0 and self.min_height != 0 and
        (self.min_width == self.max_width or self.min_height == self.max_height);
}

const PendingManage = struct {
    width: ?i32 = null,
    height: ?i32 = null,
    focus: bool = false,
    tiled: bool = true,
    decoration: Decoration = .ssd,
    fullscreen: ?*river.OutputV1 = null,
    exit_fullscreen: bool = false,
    inform_fullscreen: bool = false,
    inform_not_fullscreen: bool = false,
};

const PendingRender = struct {
    x: ?i32 = null,
    y: ?i32 = null,
    visibility: ?Visibility = null,
    border_state: ?BorderState = null,
    clip_box: ?Rect = null,
};

const BorderState = enum {
    focused,
    captured,
    unfocused,
    // TODO
    //urgent,
};

const Decoration = enum { ssd, csd };

const Visibility = enum { show, hide };

pub const all_edges: river.WindowV1.Edges = .{ .top = true, .bottom = true, .left = true, .right = true };
pub const no_edges: river.WindowV1.Edges = .{ .top = false, .bottom = false, .left = false, .right = false };
