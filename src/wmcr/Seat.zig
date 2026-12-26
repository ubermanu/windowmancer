const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const log = std.log.scoped(.Seat);

const wayland = @import("wayland");
const river = wayland.client.river;
const Modifiers = river.SeatV1.Modifiers;

const oom = @import("utils").oom;

const WindowManager = @import("WindowManager.zig");
const Window = @import("Window.zig");
const PointerBinding = @import("PointerBinding.zig");
const InteractivePointerAction = @import("cmd.zig").InteractivePointerAction;
const WorkspaceWindow = @import("WorkspaceWindow.zig");
const WorkspaceOutput = @import("WorkspaceOutput.zig");

const Self = @This();

wm: *WindowManager,
gpa: Allocator,
river_seat: *river.SeatV1,
pending_manage: ?PendingManage = null,

// Current window under pointer
current_window: ?*river.WindowV1 = null,

// Current pointer position
pointer_x: i32 = undefined,
pointer_y: i32 = undefined,

// Values from the last op_delta event
// Only valid during a pointer operation
op_dx: ?i32 = null,
op_dy: ?i32 = null,

// Only valuid during a pointer operation
interactive_op: ?InteractivePointerAction = null,

// Quadrant for an interactive window resize
// Set at the beginning of a poiner operation and only valid during the operation
window_quadrant: ?WorkspaceWindow.Quadrant = null,

// Target output for an interactive scroll operation
// Set at the beginning of a pointer operation and only valid during the operation
scroll_workspace_output: ?*WorkspaceOutput = null,

// Last window swapped with during an interactive move of a tiled window
drag_last_swap: ?*Window = null,

pub fn setCursorTheme(self: *Self) !void {
    const z_theme = try self.gpa.dupeSentinel(u8, self.wm.config.cursor_theme, 0);
    defer self.gpa.free(z_theme);
    self.river_seat.setXcursorTheme(z_theme.ptr, self.wm.config.cursor_size);
}

pub fn create(wm: *WindowManager, river_seat: *river.SeatV1) !*Self {
    const self = try wm.gpa.create(Self);
    self.* = .{
        .wm = wm,
        .gpa = wm.gpa,
        .river_seat = river_seat,
    };

    try self.setCursorTheme();
    river_seat.setListener(*Self, seatListener, self);

    return self;
}

pub fn destroy(self: *Self) void {
    self.river_seat.destroy();
    self.gpa.destroy(self);
}

fn seatListener(_: *river.SeatV1, event: river.SeatV1.Event, self: *Self) void {
    switch (event) {
        .removed => unreachable,
        .wl_seat => {},
        .pointer_leave => {
            self.current_window = null;
        },
        .pointer_enter => |ev| {
            self.current_window = ev.window;
        },
        .window_interaction => |ev| {
            self.wm.currentWorkspace().?.focus(ev.window.?, false);
        },
        .shell_surface_interaction => {},
        .op_delta => |ev| {
            const ddx = ev.dx - (self.op_dx orelse 0);
            const ddy = ev.dy - (self.op_dy orelse 0);

            switch (self.interactive_op.?) {
                .@"move-window" => {
                    const workspace = self.wm.currentWorkspace().?;
                    if (workspace.focused) |wo| {
                        const ww = wo.stack.focusedWorkspaceWindow();
                        if (ww != null and ww.?.mode == .tiled) {
                            workspace.dragTiled(self.pointer_x, self.pointer_y, &self.drag_last_swap) catch oom();
                        } else {
                            wo.moveByDelta(ddx, ddy);
                        }
                    }
                },
                .@"resize-window" => {
                    if (self.wm.currentWorkspace().?.focused) |wo| {
                        wo.resizeByDelta(ddx, ddy, self.window_quadrant) catch oom();
                    }
                },
                .scroll => {
                    if (self.scroll_workspace_output) |wo| {
                        wo.scrollByDelta(ddx, ddy);
                    }
                },
            }

            self.op_dx = ev.dx;
            self.op_dy = ev.dy;
        },
        .op_release => {},
        .pointer_position => |ev| {
            self.pointer_x = ev.x;
            self.pointer_y = ev.y;
        },
    }
}

const PendingManage = struct {
    op_start_pointer: bool = false,
    op_end: bool = false,
};
