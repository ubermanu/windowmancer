const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const log = std.log.scoped(.Workspace);
const assert = std.debug.assert;

const wayland = @import("wayland");
const river = wayland.client.river;

const WindowManager = @import("WindowManager.zig");
const Window = @import("Window.zig");
const Output = @import("Output.zig");
const WorkspaceOutput = @import("WorkspaceOutput.zig");

const Self = @This();

window_manager: *WindowManager,
gpa: Allocator,

id: i32,
name: []u8,

// Because a workspace spans all outputs we have these
// WorkspaceOutput structs that represent an output per workspace
// These stay alive even if the output is removed
// Unordered, wm.outputs defines the output order
workspace_outputs: std.ArrayList(*WorkspaceOutput) = .empty,
// Currently focused output, if there is an output connected there's always a
// focused output so if this is null means no output connected
focused: ?*WorkspaceOutput = null,
// Place to keep windows if no output connected
// This is empty if an output is connected
haven: std.ArrayList(*Window) = .empty,

mru_node: std.DoublyLinkedList.Node = .{},

pub fn create(wm: *WindowManager, name_borrowed: ?[]const u8) !*Self {
    const gpa = wm.gpa;

    var id = wm.workspace_count;
    const name = blk: {
        if (name_borrowed) |n| {
            if (wm.workspaceExists(n)) return error.WorkspaceExists;
            break :blk try gpa.dupe(u8, n);
        } else {
            var slice = try std.fmt.allocPrint(gpa, "workspace{d}", .{id});
            while (wm.workspaceExists(slice)) {
                gpa.free(slice);
                id += 1;
                slice = try std.fmt.allocPrint(gpa, "workspace{d}", .{id});
            }
            break :blk slice;
        }
    };
    wm.workspace_count = id + 1;

    const new_workspace = try gpa.create(Self);
    new_workspace.* = .{
        .window_manager = wm,
        .gpa = gpa,
        .id = id,
        .name = name,
    };

    log.info("workspace '{s}' created", .{name});
    return new_workspace;
}

pub fn findWorkspaceOutput(self: *Self, window: *Window) ?*WorkspaceOutput {
    for (window.workspace_windows.items) |ww| {
        if (ww.workspace_output.workspace == self) return ww.workspace_output;
    }
    return null;
}

pub fn detachWindow(self: *Self, window: *Window) void {
    if (self.findWorkspaceOutput(window)) |wo| wo.detachWindow(window);
}

pub fn newWindow(self: *Self, window: *Window) !void {
    if (self.focused) |focused| {
        try focused.attachWindow(window);
    } else {
        try self.haven.append(self.gpa, window);
        log.debug("no focused WorkspaceOutput on {s}, new window sent to haven", .{self.name});
    }
}

pub fn sendWindowNext(self: *Self) !void {
    const source = self.focused orelse return;
    const target = self.nextLiveOutput(source) orelse return;
    const window = source.focusedWindow() orelse return;
    try self.sendWindow(window, source, target);
}

pub fn sendWindowPrevious(self: *Self) !void {
    const source = self.focused orelse return;
    const target = self.prevLiveOutput(source) orelse return;
    const window = source.focusedWindow() orelse return;
    try self.sendWindow(window, source, target);
}

pub fn sendWindowTo(self: *Self, target: *WorkspaceOutput) !void {
    const source = self.focused orelse return;
    if (source == target) return;
    const window = source.focusedWindow() orelse return;
    try self.sendWindow(window, source, target);
}

pub fn focusNextOutput(self: *Self) void {
    self.focused = self.nextLiveOutput(self.focused orelse return) orelse self.focused;
}

pub fn focusPreviousOutput(self: *Self) void {
    self.focused = self.prevLiveOutput(self.focused orelse return) orelse self.focused;
}

/// We don't know the order here so we need this lookup.
pub fn workspaceOutputForOutput(self: *Self, output: *Output) ?*WorkspaceOutput {
    for (self.workspace_outputs.items) |wo| {
        if (wo.output == output) return wo;
    }
    return null;
}

/// WorkspaceOutput of the first output in global order.
pub fn firstLiveOutput(self: *Self) ?*WorkspaceOutput {
    for (self.window_manager.outputs.items) |output| {
        if (self.workspaceOutputForOutput(output)) |wo| return wo;
    }
    return null;
}

fn nextLiveOutput(self: *Self, from: *WorkspaceOutput) ?*WorkspaceOutput {
    const outputs = self.window_manager.outputs.items;
    const from_output = from.output orelse return null;
    const start: usize = for (outputs, 0..) |o, i| {
        if (o == from_output) break i;
    } else return null;
    var i: usize = (start + 1) % outputs.len;
    while (i != start) : (i = (i + 1) % outputs.len) {
        if (self.workspaceOutputForOutput(outputs[i])) |wo| return wo;
    }
    return null;
}

fn prevLiveOutput(self: *Self, from: *WorkspaceOutput) ?*WorkspaceOutput {
    const outputs = self.window_manager.outputs.items;
    const n = outputs.len;
    const from_output = from.output orelse return null;
    const start: usize = for (outputs, 0..) |o, i| {
        if (o == from_output) break i;
    } else return null;
    var i: usize = (start + n - 1) % n;
    while (i != start) : (i = (i + n - 1) % n) {
        if (self.workspaceOutputForOutput(outputs[i])) |wo| return wo;
    }
    return null;
}

pub fn workspaceOutputAtPoint(self: *Self, x: i32, y: i32) ?*WorkspaceOutput {
    for (self.workspace_outputs.items) |wo| {
        const output = wo.output orelse continue;
        if (x >= output.x.? and x < output.x.? + output.width.? and y >= output.y.? and y < output.y.? + output.height.?) return wo;
    }
    return null;
}

/// Move the focused tiled window to the pointer without floating it: swap it with
/// the window under the pointer, or send it to the output under the pointer.
/// last_swap prevents swapping back while the pointer is still over the same window.
pub fn dragTiled(self: *Self, x: i32, y: i32, last_swap: *?*Window) !void {
    const source = self.focused orelse return;
    const dragged = source.stack.focusedWorkspaceWindow() orelse return;
    if (dragged.window.fullscreen) return;
    const target_output = self.workspaceOutputAtPoint(x, y) orelse return;

    if (target_output != source) {
        try self.sendWindow(dragged.window, source, target_output);
        self.focused = target_output;
        last_swap.* = null;
        return;
    }

    var it = source.stack.iteratorTiled();
    while (it.next()) |ww| {
        const r = ww.tiled_rect orelse continue;
        if (ww.visibility != .visible) continue;
        if (x < r.x or x >= r.x + r.width or y < r.y or y >= r.y + r.height) continue;
        if (ww == dragged) {
            last_swap.* = null;
        } else if (last_swap.* != ww.window) {
            last_swap.* = ww.window;
            try self.swapWindows(dragged.window, ww.window);
        }
        return;
    }
}

pub fn sendWindow(
    self: *Self,
    window: *Window,
    source: *WorkspaceOutput,
    target: *WorkspaceOutput,
) !void {
    const workspace_window = source.stack.fetchRemove(self.gpa, window) orelse return;
    workspace_window.workspace_output = target;
    try target.stack.insertAfter(self.gpa, workspace_window);
}

/// Swap two windows in-place, can be accross outputs.
pub fn swapWindows(self: *Self, a: *Window, b: *Window) !void {
    if (a == b) return;

    const wo_a = self.findWorkspaceOutput(a) orelse return;
    const wo_b = self.findWorkspaceOutput(b) orelse return;

    const ww_a = wo_a.stack.object_map.get(a.river_window).?.workspace_window;
    const ww_b = wo_b.stack.object_map.get(b.river_window).?.workspace_window;

    // pure tiling operation, floating windows has no place to swap
    if (ww_a.mode != .tiled or ww_b.mode != .tiled) return;

    const focus_moves_to: ?*WorkspaceOutput = blk: {
        const wo = self.focused orelse break :blk null;
        const focused = wo.stack.focusedWindow() orelse break :blk null;
        if (focused == a and wo == wo_a) break :blk wo_b;
        if (focused == b and wo == wo_b) break :blk wo_a;
        break :blk null;
    };

    a.fullscreen = false;
    b.fullscreen = false;

    if (wo_a == wo_b) {
        wo_a.stack.swap(ww_a, ww_b);
    } else {
        try wo_a.stack.swapAcross(self.gpa, &wo_b.stack, ww_a, ww_b);
        ww_a.workspace_output = wo_b;
        ww_b.workspace_output = wo_a;
    }

    if (focus_moves_to) |wo| self.focused = wo;
}

pub fn focus(self: *Self, river_window: *river.WindowV1, interactive_op: bool) void {
    for (self.workspace_outputs.items) |wo| {
        if (wo.stack.object_map.get(river_window) != null) {
            wo.stack.focusByRiverWindow(river_window, interactive_op);

            const window = wo.stack.focusedWindow() orelse return;
            window.pending_manage = window.pending_manage orelse .{};
            window.pending_manage.?.focus = true;

            self.focused = wo;
            return;
        }
    }
}

pub fn outputRemoved(self: *Self, output: *Output) !void {
    const wo = self.workspaceOutputForOutput(output) orelse return;

    var target: ?*WorkspaceOutput = null;
    for (self.window_manager.outputs.items) |o| {
        if (o == output) continue;
        target = self.workspaceOutputForOutput(o);
        if (target != null) break;
    }

    try wo.toMemory();

    var it = wo.stack.iteratorLayout();
    while (it.next()) |node| {
        const w = node.workspace_window.window;
        if (target) |t| {
            const ww = wo.stack.fetchRemove(self.gpa, w) orelse continue;
            ww.workspace_output = t;
            try t.stack.insertAfter(self.gpa, ww);
        } else {
            if (wo.stack.fetchRemove(self.gpa, w)) |ww| ww.destroy(self.gpa);
            if (w.pending_render == null) w.pending_render = .{};
            w.pending_render.?.visibility = .hide;
            try self.haven.append(self.gpa, w);
        }
    }

    if (self.focused == wo) self.focused = target;

    wo.output = null;
}

pub fn destroy(self: *Self) void {
    for (self.workspace_outputs.items) |o| {
        o.destroy();
    }
    self.workspace_outputs.deinit(self.gpa);
    self.haven.deinit(self.gpa);
    self.gpa.free(self.name);
    self.gpa.destroy(self);
}

pub fn computeLayout(self: *Self) void {
    for (self.workspace_outputs.items) |workspace_output| {
        if (workspace_output.output == null) continue;
        workspace_output.computeLayout();
    }
}

pub fn commit(self: *Self) !void {
    for (self.workspace_outputs.items) |workspace_output| {
        if (workspace_output.output == null) continue;
        try workspace_output.commit();
    }
}

pub fn hideAll(self: *Self) !void {
    for (self.workspace_outputs.items) |workspace_output| {
        try workspace_output.hideAll();
    }
}
