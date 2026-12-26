const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const log = std.log.scoped(.XkbBinding);

const wayland = @import("wayland");
const river = wayland.client.river;
const Modifiers = river.SeatV1.Modifiers;
const xkb = @import("xkbcommon");
const Keysym = xkb.Keysym;
const Hash = std.hash.Wyhash;
const fatal = @import("utils").fatal;

const Action = @import("cmd.zig").Action;

const WindowManager = @import("WindowManager.zig");
const XkbBinding = @import("XkbBinding.zig");

const Self = @This();

const State = enum {
    enabled,
    disabled,
};

gpa: Allocator,
wm: *WindowManager,

mode: []u8,
modifiers: Modifiers,
keysym: Keysym,
action: Action,
repeat: bool,

state: State = .disabled,

object: *river.XkbBindingV1,

pub fn create(
    wm: *WindowManager,
    mode_borrowed: []const u8,
    modifiers: Modifiers,
    keysym: Keysym,
    action: Action,
    repeat: bool,
) !void {
    const gpa = wm.gpa;

    const mode_name = try gpa.dupe(u8, mode_borrowed);
    errdefer gpa.free(mode_name);

    const mode = wm.config.modes.get(mode_name) orelse return error.ModeNotExisting;

    const xkb_binding = try wm.xkb_bindings.getXkbBinding(
        wm.getSeat().river_seat,
        @backingInt(keysym),
        modifiers,
    );

    const binding = try gpa.create(Self);
    errdefer gpa.destroy(binding);
    binding.* = .{
        .gpa = gpa,
        .wm = wm,
        .modifiers = modifiers,
        .keysym = keysym,
        .action = action,
        .mode = mode_name,
        .repeat = repeat,
        .object = xkb_binding,
    };

    xkb_binding.setListener(*Self, xkbBindingListener, binding);

    const key = Key{
        .modifiers = modifiers,
        .keysym = keysym,
    };

    const gop = try mode.xkb_bindings.getOrPut(gpa, key);
    if (gop.found_existing) {
        log.warn("overriding existing binding in mode '{s}'", .{mode_name});
        inline for (&.{ &wm.pending_xkb_bindings_enable, &wm.pending_xkb_bindings_disable }) |pending| {
            if (std.mem.findScalar(*XkbBinding, pending.items, gop.value_ptr.*)) |pending_index| {
                _ = pending.swapRemove(pending_index);
            }
        }
        gop.value_ptr.*.destroy();
    }
    gop.value_ptr.* = binding;

    if (mem.eql(u8, mode_name, wm.mode)) {
        try wm.pending_xkb_bindings_enable.append(gpa, binding);
    }

    log.debug("binding created", .{});
}

pub fn destroy(self: *Self) void {
    self.action.deinit(self.gpa);
    self.gpa.free(self.mode);
    self.object.destroy();
    self.gpa.destroy(self);
}

fn xkbBindingListener(_: *river.XkbBindingV1, event: river.XkbBindingV1.Event, self: *Self) void {
    switch (event) {
        .pressed => {
            log.debug("pressed, action {any}", .{self.action});
            self.wm.doAction(self.action) catch |err| switch (err) {
                error.OutOfMemory,
                error.NoFont,
                => |e| fatal(.XkbBinding, "{s}", .{@errorName(e)}),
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
            if (self.repeat) self.wm.armRepeat(self);
        },
        .released => {
            log.debug("released", .{});
            if (self.repeat) self.wm.disarmRepeat();
        },
        .stop_repeat => {
            log.debug("stop_repeat", .{});
            if (self.repeat) self.wm.disarmRepeat();
        },
    }
}

pub const Key = struct {
    modifiers: Modifiers,
    keysym: Keysym,
};

pub const HashContext = struct {
    pub fn hash(_: @This(), key: Key) u64 {
        var h = Hash.init(99);
        std.hash.autoHash(&h, @as(u32, @bitCast(key.modifiers)));
        std.hash.autoHash(&h, @backingInt(key.keysym));
        return h.final();
    }

    pub fn eql(_: @This(), a: Key, b: Key) bool {
        return a.modifiers == b.modifiers and a.keysym == b.keysym;
    }
};
