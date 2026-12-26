const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = mem.Allocator;
const log = std.log.scoped(.Output);
const Hash = std.hash.Wyhash;

const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;
const PresentationMode = river.OutputV1.PresentationMode;

const WindowManager = @import("WindowManager.zig");
const WorkspaceOutput = @import("WorkspaceOutput.zig");
const CaptureOverlay = @import("CaptureOverlay.zig");
const oom = @import("utils").oom;
const Rect = @import("utils").Rect;

const Self = @This();

wm: *WindowManager,
gpa: Allocator,
river_output: *river.OutputV1,
layer_shell: *river.LayerShellOutputV1,
capture_overlay: *CaptureOverlay,
wl_output: ?*wl.Output = null,

width: ?i32 = null,
height: ?i32 = null,
x: ?i32 = null,
y: ?i32 = null,

non_exclusive_area_width: ?i32 = null,
non_exclusive_area_height: ?i32 = null,
non_exclusive_area_x: ?i32 = null,
non_exclusive_area_y: ?i32 = null,

capture_sessions: u32 = 0,

name: ?[]const u8 = null,
make: ?[]const u8 = null,
model: ?[]const u8 = null,
description: ?[]const u8 = null,

pending_presentation: ?PresentationMode = null,
applied_presentation: PresentationMode = .vsync,

pub fn create(wm: *WindowManager, river_output: *river.OutputV1) !void {
    const layer_shell = try wm.layer_shell.getOutput(river_output);
    const capture_overlay = try CaptureOverlay.create(wm.gpa, wm);

    const gpa = wm.gpa;
    const new_output = try gpa.create(Self);
    new_output.* = .{
        .wm = wm,
        .gpa = gpa,
        .river_output = river_output,
        .layer_shell = layer_shell,
        .capture_overlay = capture_overlay,
    };

    river_output.setListener(*Self, outputListener, new_output);
    layer_shell.setListener(*Self, layerShellListener, new_output);
}

fn init(self: *Self) !void {
    try self.wm.outputs.append(self.gpa, self);
    self.wm.sortOutputs();

    const output_id = self.id();

    for (self.wm.workspaces.items) |workspace| {
        // Re-use existing WorkspaceOutput if this output was previously connected
        var wo: ?*WorkspaceOutput = null;
        for (workspace.workspace_outputs.items) |existing| {
            if (existing.output == null and mem.eql(u8, &existing.output_id, &output_id)) {
                wo = existing;
                break;
            }
        }

        if (wo) |reconnected| {
            reconnected.output = self;
            try reconnected.reloadFromMemory(workspace);
            log.debug("WorkspaceOutput reconnected for output {s}", .{self.name.?});
        } else {
            const new_wo = try WorkspaceOutput.create(workspace, self);
            try workspace.workspace_outputs.append(self.gpa, new_wo);
            wo = new_wo;
            log.debug("WorkspaceOutput created for new output {s}", .{self.name.?});
        }

        // First connected output: take focus and drain haven
        if (workspace.focused == null) {
            workspace.focused = wo.?;
            for (workspace.haven.items) |w| {
                try wo.?.attachWindow(w);
            }
            workspace.haven.clearRetainingCapacity();
        }
    }

    self.wm.rwm.manageDirty();
}

fn remove(self: *Self) !void {
    const wm = self.wm;
    log.debug("output removed: {s}", .{self.name orelse "<unnamed>"});

    for (wm.workspaces.items) |workspace| {
        try workspace.outputRemoved(self);
    }

    for (wm.outputs.items, 0..) |o, i| {
        if (o == self) {
            _ = wm.outputs.orderedRemove(i);
            break;
        }
    }

    self.destroy();
}

pub fn destroy(self: *Self) void {
    if (self.make) |m| self.gpa.free(m);
    if (self.model) |m| self.gpa.free(m);
    if (self.name) |n| self.gpa.free(n);
    if (self.description) |d| self.gpa.free(d);
    if (self.wl_output) |o| o.release();
    self.capture_overlay.destroy();
    self.layer_shell.destroy();
    self.river_output.destroy();
    self.gpa.destroy(self);
}

/// Output area minus what layer-shell clients reserved
/// null until river has sent the dimensions
pub fn usableRect(self: *const Self) ?Rect {
    return .{
        .x = self.non_exclusive_area_x orelse self.x orelse return null,
        .y = self.non_exclusive_area_y orelse self.y orelse return null,
        .width = self.non_exclusive_area_width orelse self.width orelse return null,
        .height = self.non_exclusive_area_height orelse self.height orelse return null,
    };
}

/// Function to sort Outputs
/// left to right
/// top to bottom for same x
/// if x and y are not known yet sort last
/// stable
pub fn lessThan(_: void, a: *Self, b: *Self) bool {
    const ax = a.x orelse return false;
    const bx = b.x orelse return true;
    if (ax != bx) return ax < bx;
    return (a.y orelse 0) < (b.y orelse 0);
}

pub fn id(self: Self) [16]u8 {
    var buf: [16]u8 = undefined;
    const int = Hash.hash(0, self.description orelse self.name.?);
    // hash can be shorter than the buffer so we need pad
    _ = std.fmt.printInt(&buf, int, 16, .lower, .{ .width = 16, .fill = '0' });
    return buf;
}

fn outputListener(_: *river.OutputV1, event: river.OutputV1.Event, self: *Self) void {
    switch (event) {
        .removed => self.remove() catch oom(),
        .wl_output => |ev| {
            const registry = self.wm.display.getRegistry() catch oom();
            defer registry.destroy();
            const wl_output = registry.bind(ev.name, wl.Output, 4) catch oom();
            wl_output.setListener(*Self, wlOutputListener, self);
            self.wl_output = wl_output;
        },
        .position => |ev| {
            self.x = ev.x;
            self.y = ev.y;
            self.wm.sortOutputs();
        },
        .dimensions => |ev| {
            self.width = ev.width;
            self.height = ev.height;
            // Retry pending routed windows when a usable rect exists.
            self.wm.rwm.manageDirty();
        },
        .capture_sessions => |ev| {
            self.capture_sessions = ev.count;
        },
    }
}

fn wlOutputListener(_: *wl.Output, event: wl.Output.Event, self: *Self) void {
    switch (event) {
        .geometry => |ev| {
            if (self.make) |s| self.gpa.free(s);
            self.make = self.gpa.dupe(u8, mem.span(ev.make)) catch oom();
            if (self.model) |s| self.gpa.free(s);
            self.model = self.gpa.dupe(u8, mem.span(ev.model)) catch oom();
        },
        .mode => {},
        .done => {
            // wl.Output.done can be resend e.g. if output is repositioned
            for (self.wm.outputs.items) |o| {
                if (o == self) return;
            }
            self.init() catch oom();
        },

        .scale => {},
        .name => |ev| {
            if (self.name) |s| self.gpa.free(s);
            self.name = self.gpa.dupe(u8, mem.span(ev.name)) catch oom();
        },
        .description => |ev| {
            if (self.description) |s| self.gpa.free(s);
            self.description = self.gpa.dupe(u8, mem.span(ev.description)) catch oom();
        },
    }
}

fn layerShellListener(_: *river.LayerShellOutputV1, event: river.LayerShellOutputV1.Event, self: *Self) void {
    switch (event) {
        .non_exclusive_area => |ev| {
            self.non_exclusive_area_x = ev.x;
            self.non_exclusive_area_y = ev.y;
            self.non_exclusive_area_width = ev.width;
            self.non_exclusive_area_height = ev.height;
        },
    }
}
