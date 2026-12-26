const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const log = std.log.scoped(.PointerBinding);
const Hash = std.hash.Wyhash;

const wayland = @import("wayland");
const river = wayland.client.river;
const Modifiers = river.SeatV1.Modifiers;

const Action = @import("cmd.zig").Action;
const InteractivePointerAction = @import("cmd.zig").InteractivePointerAction;
const PointerAction = @import("cmd.zig").PointerAction;
const Seat = @import("Seat.zig");
const fatal = @import("utils").fatal;

const Self = @This();

const State = enum {
    enabled,
    disabled,
    pending_enable,
    pending_disable,
};

gpa: Allocator,
seat: *Seat,

mode: []u8,
modifiers: Modifiers,
event_code: u32,
//release: bool,
pointer_action: PointerAction,

state: State = .pending_enable,

object: *river.PointerBindingV1 = undefined,

pub fn create(
    seat: *Seat,
    mode_borrowed: []const u8,
    modifiers: Modifiers,
    event_code: u32,
    pointer_action: PointerAction,
) !*Self {
    const gpa = seat.gpa;

    const mode = try gpa.dupe(u8, mode_borrowed);
    errdefer gpa.free(mode);

    const binding = try gpa.create(Self);
    errdefer gpa.destroy(binding);
    binding.* = .{
        .gpa = gpa,
        .seat = seat,
        .modifiers = modifiers,
        .pointer_action = pointer_action,
        .mode = mode,
        .event_code = event_code,
    };

    binding.object = try seat.river_seat.getPointerBinding(
        event_code,
        modifiers,
    );

    binding.object.setListener(*Self, pointerBindingListener, binding);

    log.debug("pointer binding created", .{});
    return binding;
}

pub fn destroy(self: *Self) void {
    self.object.destroy();
    self.gpa.free(self.mode);
    if (self.pointer_action == .action) self.pointer_action.action.deinit(self.gpa);
    self.gpa.destroy(self);
}

fn pointerBindingListener(_: *river.PointerBindingV1, event: river.PointerBindingV1.Event, self: *Self) void {
    switch (event) {
        .pressed => {
            switch (self.pointer_action) {
                .interactive_pointer_action => |ipa| {
                    switch (ipa) {
                        .@"move-window", .@"resize-window" => {
                            // the river.SeatV1.window_interaction does not work once a
                            // pointer operation has started so we need to set the focus as well
                            // the `true` flag denotes exactly this case
                            if (self.seat.current_window) |current_window| {
                                self.seat.wm.currentWorkspace().?.focus(current_window, true);
                            } else return;
                            const workspace = self.seat.wm.currentWorkspace().?;
                            const window = workspace.focused.?.focusedWorkspaceWindow() orelse unreachable;

                            self.seat.window_quadrant = window.getQuadrant(self.seat.pointer_x, self.seat.pointer_y);
                        },
                        .scroll => {
                            const workspace = self.seat.wm.currentWorkspace().?;
                            self.seat.scroll_workspace_output = workspace.workspaceOutputAtPoint(
                                self.seat.pointer_x,
                                self.seat.pointer_y,
                            ) orelse return;
                        },
                    }

                    self.seat.pending_manage = self.seat.pending_manage orelse .{};
                    self.seat.pending_manage.?.op_start_pointer = true;

                    self.seat.interactive_op = ipa;
                },
                .action => |action| {
                    self.seat.wm.doAction(action) catch |err| switch (err) {
                        error.OutOfMemory,
                        error.NoFont,
                        => |e| fatal(.PointerBinding, "{s}", .{@errorName(e)}),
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
                        => |e| log.err("error executing binding action: {s}", .{@errorName(e)}),
                    };
                },
            }
        },
        .released => {
            if (self.pointer_action == .interactive_pointer_action) {
                self.seat.pending_manage = self.seat.pending_manage orelse .{};
                self.seat.pending_manage.?.op_end = true;
            }
        },
    }
}

pub const Key = struct {
    modifiers: Modifiers,
    event_code: u32,
};

pub const HashContext = struct {
    pub fn hash(_: @This(), key: Key) u64 {
        var h = Hash.init(99);
        std.hash.autoHash(&h, @as(u32, @bitCast(key.modifiers)));
        std.hash.autoHash(&h, key.event_code);
        return h.final();
    }

    pub fn eql(_: @This(), a: Key, b: Key) bool {
        return a.modifiers == b.modifiers and a.event_code == b.event_code;
    }
};
