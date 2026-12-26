const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const log = std.log.scoped(.Context);
const assert = std.debug.assert;

const wayland = @import("wayland");
const river = wayland.client.river;

const WindowManager = @import("WindowManager.zig");
const Window = @import("Window.zig");
const Output = @import("Output.zig");
const ContextOutput = @import("ContextOutput.zig");

const Self = @This();

window_manager: *WindowManager,
gpa: Allocator,

id: i32,
name: []u8,

// Because a context spans all outputs we have these
// ContextOutput structs that represent an output per context
// These stay alive even if the output is removed
// Unordered, wm.outputs defines the output order
context_outputs: std.ArrayList(*ContextOutput) = .empty,
// Currently focused output, if there is an output connected there's always a
// focused output so if this is null means no output connected
focused: ?*ContextOutput = null,
// Place to keep windows if no output connected
// This is empty if an output is connected
haven: std.ArrayList(*Window) = .empty,

mru_node: std.DoublyLinkedList.Node = .{},

pub fn create(wm: *WindowManager, name_borrowed: ?[]const u8) !*Self {
    const gpa = wm.gpa;

    var id = wm.context_count;
    const name = blk: {
        if (name_borrowed) |n| {
            if (wm.contextExists(n)) return error.ContextExists;
            break :blk try gpa.dupe(u8, n);
        } else {
            var slice = try std.fmt.allocPrint(gpa, "ctx{d}", .{id});
            while (wm.contextExists(slice)) {
                gpa.free(slice);
                id += 1;
                slice = try std.fmt.allocPrint(gpa, "ctx{d}", .{id});
            }
            break :blk slice;
        }
    };
    wm.context_count = id + 1;

    const new_context = try gpa.create(Self);
    new_context.* = .{
        .window_manager = wm,
        .gpa = gpa,
        .id = id,
        .name = name,
    };

    log.debug("context {s} created", .{name});
    return new_context;
}

pub fn findContextOutput(self: *Self, window: *Window) ?*ContextOutput {
    for (window.context_windows.items) |cw| {
        if (cw.context_output.context == self) return cw.context_output;
    }
    return null;
}

pub fn detachWindow(self: *Self, window: *Window) void {
    if (self.findContextOutput(window)) |co| co.detachWindow(window);
}

pub fn newWindow(self: *Self, window: *Window) !void {
    if (self.focused) |focused| {
        try focused.attachWindow(window);
    } else {
        try self.haven.append(self.gpa, window);
        log.debug("no focused ContextOutput on {s}, new window sent to haven", .{self.name});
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

pub fn sendWindowTo(self: *Self, target: *ContextOutput) !void {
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
pub fn contextOutputForOutput(self: *Self, output: *Output) ?*ContextOutput {
    for (self.context_outputs.items) |co| {
        if (co.output == output) return co;
    }
    return null;
}

/// ContextOutput of the first output in global order.
pub fn firstLiveOutput(self: *Self) ?*ContextOutput {
    for (self.window_manager.outputs.items) |output| {
        if (self.contextOutputForOutput(output)) |co| return co;
    }
    return null;
}

fn nextLiveOutput(self: *Self, from: *ContextOutput) ?*ContextOutput {
    const outputs = self.window_manager.outputs.items;
    const from_output = from.output orelse return null;
    const start: usize = for (outputs, 0..) |o, i| {
        if (o == from_output) break i;
    } else return null;
    var i: usize = (start + 1) % outputs.len;
    while (i != start) : (i = (i + 1) % outputs.len) {
        if (self.contextOutputForOutput(outputs[i])) |co| return co;
    }
    return null;
}

fn prevLiveOutput(self: *Self, from: *ContextOutput) ?*ContextOutput {
    const outputs = self.window_manager.outputs.items;
    const n = outputs.len;
    const from_output = from.output orelse return null;
    const start: usize = for (outputs, 0..) |o, i| {
        if (o == from_output) break i;
    } else return null;
    var i: usize = (start + n - 1) % n;
    while (i != start) : (i = (i + n - 1) % n) {
        if (self.contextOutputForOutput(outputs[i])) |co| return co;
    }
    return null;
}

pub fn contextOutputAtPoint(self: *Self, x: i32, y: i32) ?*ContextOutput {
    for (self.context_outputs.items) |co| {
        const output = co.output orelse continue;
        if (x >= output.x.? and x < output.x.? + output.width.? and y >= output.y.? and y < output.y.? + output.height.?) return co;
    }
    return null;
}

/// Move the focused tiled window to the pointer without floating it: swap it with
/// the window under the pointer, or send it to the output under the pointer.
/// last_swap prevents swapping back while the pointer is still over the same window.
pub fn dragTiled(self: *Self, x: i32, y: i32, last_swap: *?*Window) !void {
    const source = self.focused orelse return;
    const dragged = source.stack.focusedContextWindow() orelse return;
    if (dragged.window.fullscreen) return;
    const target_output = self.contextOutputAtPoint(x, y) orelse return;

    if (target_output != source) {
        try self.sendWindow(dragged.window, source, target_output);
        self.focused = target_output;
        last_swap.* = null;
        return;
    }

    var it = source.stack.iteratorTiled();
    while (it.next()) |cw| {
        const r = cw.tiled_rect orelse continue;
        if (cw.visibility != .visible) continue;
        if (x < r.x or x >= r.x + r.width or y < r.y or y >= r.y + r.height) continue;
        if (cw == dragged) {
            last_swap.* = null;
        } else if (last_swap.* != cw.window) {
            last_swap.* = cw.window;
            try self.swapWindows(dragged.window, cw.window);
        }
        return;
    }
}

pub fn sendWindow(
    self: *Self,
    window: *Window,
    source: *ContextOutput,
    target: *ContextOutput,
) !void {
    const ctx_window = source.stack.fetchRemove(self.gpa, window) orelse return;
    ctx_window.context_output = target;
    try target.stack.insertAfter(self.gpa, ctx_window);
}

/// Swap two windows in-place, can be accross outputs.
pub fn swapWindows(self: *Self, a: *Window, b: *Window) !void {
    if (a == b) return;

    const co_a = self.findContextOutput(a) orelse return;
    const co_b = self.findContextOutput(b) orelse return;

    const cw_a = co_a.stack.object_map.get(a.river_window).?.ctx_window;
    const cw_b = co_b.stack.object_map.get(b.river_window).?.ctx_window;

    // pure tiling operation, floating windows has no place to swap
    if (cw_a.mode != .tiled or cw_b.mode != .tiled) return;

    const focus_moves_to: ?*ContextOutput = blk: {
        const co = self.focused orelse break :blk null;
        const focused = co.stack.focusedWindow() orelse break :blk null;
        if (focused == a and co == co_a) break :blk co_b;
        if (focused == b and co == co_b) break :blk co_a;
        break :blk null;
    };

    a.fullscreen = false;
    b.fullscreen = false;

    if (co_a == co_b) {
        co_a.stack.swap(cw_a, cw_b);
    } else {
        try co_a.stack.swapAcross(self.gpa, &co_b.stack, cw_a, cw_b);
        cw_a.context_output = co_b;
        cw_b.context_output = co_a;
    }

    if (focus_moves_to) |co| self.focused = co;
}

pub fn focus(self: *Self, river_window: *river.WindowV1, interactive_op: bool) void {
    for (self.context_outputs.items) |co| {
        if (co.stack.object_map.get(river_window) != null) {
            co.stack.focusByRiverWindow(river_window, interactive_op);

            const window = co.stack.focusedWindow() orelse return;
            window.pending_manage = window.pending_manage orelse .{};
            window.pending_manage.?.focus = true;

            self.focused = co;
            return;
        }
    }
}

pub fn outputRemoved(self: *Self, output: *Output) !void {
    const co = self.contextOutputForOutput(output) orelse return;

    var target: ?*ContextOutput = null;
    for (self.window_manager.outputs.items) |o| {
        if (o == output) continue;
        target = self.contextOutputForOutput(o);
        if (target != null) break;
    }

    try co.toMemory();

    var it = co.stack.iteratorLayout();
    while (it.next()) |node| {
        const w = node.ctx_window.window;
        if (target) |t| {
            const cw = co.stack.fetchRemove(self.gpa, w) orelse continue;
            cw.context_output = t;
            try t.stack.insertAfter(self.gpa, cw);
        } else {
            if (co.stack.fetchRemove(self.gpa, w)) |cw| cw.destroy(self.gpa);
            if (w.pending_render == null) w.pending_render = .{};
            w.pending_render.?.visibility = .hide;
            try self.haven.append(self.gpa, w);
        }
    }

    if (self.focused == co) self.focused = target;

    co.output = null;
}

pub fn destroy(self: *Self) void {
    for (self.context_outputs.items) |o| {
        o.destroy();
    }
    self.context_outputs.deinit(self.gpa);
    self.haven.deinit(self.gpa);
    self.gpa.free(self.name);
    self.gpa.destroy(self);
}

pub fn computeLayout(self: *Self) void {
    for (self.context_outputs.items) |context_output| {
        if (context_output.output == null) continue;
        context_output.computeLayout();
    }
}

pub fn commit(self: *Self) !void {
    for (self.context_outputs.items) |context_output| {
        if (context_output.output == null) continue;
        try context_output.commit();
    }
}

pub fn hideAll(self: *Self) !void {
    for (self.context_outputs.items) |context_output| {
        try context_output.hideAll();
    }
}
