const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const log = std.log.scoped(.Workspace);

const wayland = @import("wayland");
const river = wayland.client.river;

const Window = @import("Window.zig");
const Output = @import("Output.zig");
const Workspace = @import("Workspace.zig");
const WorkspaceWindow = @import("WorkspaceWindow.zig");
const WindowStack = @import("WindowStack.zig");
const OverlayLabel = @import("OverlayLabel.zig");
const layout = @import("layout.zig");
const Columns = @import("layouts/Columns.zig");
const Rect = @import("utils").Rect;
const NumberValue = @import("utils").NumberValue;

const Self = @This();

// When an output is removed, we keep this struct in case the same output
// is reconnected. The output is matched with the output_id field/output.id().
// On output removal, the output pointer is set to null and the window stack
// is emptied and preserved in window_memory by window identifier.

// Parent Output
output: ?*Output,
output_id: [16]u8,

// Parent Workspace
workspace: *Workspace,

gpa: Allocator,

active_layout: layout.Layout,
layouts: layout.Layouts,

layout_digest: u64 = 0,
labels_until: i64 = 0,

window_memory: std.ArrayList([32]u8) = .empty,

// This is implemented as a multi-doubly-linked-list so it can have multiple orderings for
// * layout/tiling order
// * focus order/history
stack: WindowStack = .{},

// growing list of slots that get reassigned to windows every commit
labels: std.ArrayList(*OverlayLabel) = .empty,

pub fn create(workspace: *Workspace, output: *Output) !*Self {
    const gpa = workspace.gpa;

    const config = workspace.window_manager.config;

    const workspace_output = try gpa.create(Self);
    workspace_output.* = .{
        .gpa = gpa,
        .workspace = workspace,
        .output = output,
        .output_id = output.id(),
        .active_layout = config.default_layout,
        .layouts = .{
            .stacktile = .init(config.layouts.stacktile),
            .monocle = .init(config.layouts.monocle),
            .columns = .init(config.layouts.columns),
            .scrolling = .init(config.layouts.scrolling),
            .@"2x2" = .init(config.layouts.@"2x2"),
        },
    };
    return workspace_output;
}

pub fn destroy(self: *Self) void {
    for (self.labels.items) |l| l.destroy();
    self.labels.deinit(self.gpa);
    self.window_memory.deinit(self.gpa);
    self.stack.deinit(self.gpa);
    self.gpa.destroy(self);
}

fn labelSlot(self: *Self, i: usize) !*OverlayLabel {
    while (self.labels.items.len <= i) {
        const l = try OverlayLabel.create(self.gpa, self.workspace.window_manager);
        errdefer l.destroy();
        try self.labels.append(self.gpa, l);
    }
    return self.labels.items[i];
}

pub fn attachWindow(self: *Self, window: *Window) !void {
    // a window is attached to a workspace at most once, on one of its outputs
    for (window.workspace_windows.items) |ww| {
        if (ww.workspace_output.workspace == self.workspace) return;
    }
    const workspace_window = try WorkspaceWindow.create(self.gpa, window, self);
    errdefer workspace_window.destroy(self.gpa);
    try self.stack.insertAfter(self.gpa, workspace_window);
    if (window.id) |id| log.info("window {s} attached to workspace '{s}'", .{ id, self.workspace.name });
}

pub fn detachWindow(self: *Self, window: *Window) void {
    _ = self.stack.removeByRiverWindow(self.gpa, window.river_window);
    window.pending_render = window.pending_render orelse .{};
    window.pending_render.?.visibility = .hide;
    if (window.id) |id| log.info("window {s} detached from workspace '{s}'", .{ id, self.workspace.name });
}

pub fn detachFocusedWindow(self: *Self) void {
    if (self.stack.focusedWorkspaceWindow()) |ww| {
        self.detachWindow(ww.window);
    }
}

pub fn windowClosed(self: *Self, w: *river.WindowV1) void {
    _ = self.stack.removeByRiverWindow(self.gpa, w);
}

pub fn focusNextWindow(self: *Self) void {
    self.stack.focusNext();
}

pub fn focusPreviousWindow(self: *Self) void {
    self.stack.focusPrevious();
}

pub fn swapNextWindow(self: *Self) void {
    self.stack.swapNext();
}

pub fn swapPreviousWindow(self: *Self) void {
    self.stack.swapPrevious();
}

pub fn mergeRightWindow(self: *Self) void {
    self.stack.mergeRight();
}

pub fn mergeLeftWindow(self: *Self) void {
    self.stack.mergeLeft();
}

pub fn splitRightWindow(self: *Self) void {
    self.stack.splitRight();
}

pub fn splitLeftWindow(self: *Self) void {
    self.stack.splitLeft();
}

pub fn toggleFloat(self: *Self) void {
    const ww = self.stack.focusedWorkspaceWindow() orelse return;
    switch (ww.mode) {
        .tiled => self.stack.setMode(ww, .floating),
        .floating => self.stack.setMode(ww, .tiled),
    }
}

pub fn toggleFullscreen(self: *Self) void {
    const ww = self.stack.focusedWorkspaceWindow() orelse return;
    ww.window.fullscreen = !ww.window.fullscreen;
}

/// The floating rect of the window, floated first if it is tiled.
/// Null until the window has reported its dimensions.
fn floatingRect(self: *Self, ww: *WorkspaceWindow) ?*Rect {
    if (ww.mode == .tiled) {
        ww.floating_rect = ww.tiled_rect orelse return null;
        self.stack.setMode(ww, .floating);
    }
    return if (ww.floating_rect) |*rect| rect else null;
}

pub fn moveByDelta(self: *Self, dx: i32, dy: i32) void {
    const ww = self.stack.focusedWorkspaceWindow() orelse return;
    if (ww.window.fullscreen) return;

    const rect = self.floatingRect(ww) orelse return;

    rect.x += dx;
    rect.y += dy;
}

pub fn resizeByValue(self: *Self, width: ?[]const u8, height: ?[]const u8) !void {
    const ww = self.stack.focusedWorkspaceWindow() orelse return;
    if (ww.window.fullscreen) return;
    if (ww.mode == .tiled) {
        if (width) |s| if (mem.cutSuffix(u8, s, "%")) |percent| return self.setShare(.width, percent);
        if (height) |s| if (mem.cutSuffix(u8, s, "%")) |percent| return self.setShare(.height, percent);
    }

    var target = ww.rect() orelse return;
    const current = target;

    if (width) |s| try NumberValue.setIntFromString(&target.width, s);
    if (height) |s| try NumberValue.setIntFromString(&target.height, s);

    try self.resizeByDelta(target.width - current.width, target.height - current.height, null);
}

pub fn resizeByDelta(self: *Self, dx: i32, dy: i32, quadrant: ?WorkspaceWindow.Quadrant) !void {
    const ww = self.stack.focusedWorkspaceWindow() orelse return;
    if (ww.window.fullscreen) return;

    if (ww.mode == .tiled and try self.resizeTiled(dx, dy, quadrant)) return;

    const rect = self.floatingRect(ww) orelse return;

    // if quadrant is null, resize bottom/right edge
    switch (quadrant orelse .se) {
        .nw => {
            rect.x += dx;
            rect.y += dy;
            rect.width -= dx;
            rect.height -= dy;
        },
        .ne => {
            rect.y += dy;
            rect.width += dx;
            rect.height -= dy;
        },
        .sw => {
            rect.x += dx;
            rect.width -= dx;
            rect.height += dy;
        },
        .se => {
            rect.width += dx;
            rect.height += dy;
        },
    }

    if (rect.width < 1) rect.width = 1;
    if (rect.height < 1) rect.height = 1;
}

pub fn scrollByDelta(self: *Self, dx: i32, dy: i32) void {
    switch (self.active_layout) {
        inline else => |tag| {
            const lay = &@field(self.layouts, @tagName(tag));
            if (@hasDecl(@TypeOf(lay.*), "scroll")) {
                lay.scroll(dx, dy);
            }
        },
    }
}

fn setShare(self: *Self, dimension: Columns.Dimension, percent_text: []const u8) !void {
    if (mem.startsWith(u8, percent_text, "+")) return error.InvalidValue;
    const percent = std.fmt.parseFloat(f32, percent_text) catch return error.InvalidValue;
    if (!(percent > 0 and percent <= 100)) return error.InvalidValue;
    if (self.active_layout != .columns) return error.InvalidValue;
    const area = (self.output orelse return).usableRect() orelse return;
    try self.layouts.columns.setShare(&self.stack, self.gpa, dimension, percent, area, self.workspace.window_manager.config.border_width);
}

/// Resize in via the active layout resize hook
fn resizeTiled(self: *Self, dx: i32, dy: i32, quadrant: ?WorkspaceWindow.Quadrant) !bool {
    const area = (self.output orelse return false).usableRect() orelse return false;
    const bw = self.workspace.window_manager.config.border_width;

    // Normalize the grabbed edge into a signed grow, so growing the window is
    // always +gx/+gy regardless of which corner is being dragged.
    const q = quadrant orelse .se;
    const gx: i32 = switch (q) {
        .nw, .sw => -dx,
        .ne, .se => dx,
    };
    const gy: i32 = switch (q) {
        .nw, .ne => -dy,
        .sw, .se => dy,
    };

    switch (self.active_layout) {
        inline else => |tag| {
            const lay = &@field(self.layouts, @tagName(tag));
            if (@hasDecl(@TypeOf(lay.*), "resize")) {
                try lay.resize(&self.stack, self.gpa, gx, gy, quadrant, area, bw);
                return true;
            }
        },
    }
    return false;
}

pub fn commit(self: *Self) !void {
    if (self.labels_until > self.workspace.window_manager.nowMs()) {
        self.workspace.window_manager.armLabelTimer();
    }

    var it = self.stack.iteratorLayout();
    while (it.next()) |node| node.workspace_window.commit();

    if (self.workspace.focused != null and self.workspace.focused == self) {
        if (self.focusedWindow()) |focused| {
            focused.pending_manage = focused.pending_manage orelse .{};
            focused.pending_manage.?.focus = true;
        }
    }

    try self.computeRenderOrder();
    try self.commitTileState();

    // Presentation mode is determined by
    // Top-most fullscreen window if present and else last-focused window
    // Window Rules override the window's hint
    // fallback to vsync
    if (self.output) |output| {
        const window: ?*Window = blk: {
            var out: ?*Window = null;
            var focus_it = self.stack.iteratorFocus();
            while (focus_it.next()) |node| {
                const w = node.workspace_window.window;
                if (w.fullscreen) break :blk w;
                if (out == null) out = w;
            }
            break :blk out;
        };
        output.pending_presentation = blk: {
            const w = window orelse break :blk .vsync;
            const wm = self.workspace.window_manager;
            const tear = wm.matchRule(.tearing, w) orelse break :blk w.presentation_hint;
            break :blk if (tear.polarity) .async else .vsync;
        };
    }
}

pub fn computeLayout(self: *Self) void {
    const area = (self.output orelse return).usableRect() orelse return;
    const bw = self.workspace.window_manager.config.border_width;

    var count: usize = 0;
    var it = self.stack.iteratorLayout();
    while (it.next()) |node| {
        const ww = node.workspace_window;
        if (ww.mode == .tiled) {
            ww.layout_index = count;
            count += 1;
        } else {
            ww.layout_index = null;
            ww.visibility = .visible;
        }
    }

    switch (self.active_layout) {
        inline else => |tag| @field(self.layouts, @tagName(tag)).compute(&self.stack, area, bw, self.workspace.window_manager.labelHeight()),
    }

    // clip windows partially outside of output area
    // hide windows fully outside of output area
    var clip_it = self.stack.iteratorLayout();
    while (clip_it.next()) |node| {
        const ww = node.workspace_window;
        if (ww.mode != .tiled) continue;
        const rect = ww.tiled_rect orelse continue;
        ww.visibility = classifyRect(rect, area, bw);
    }

    // label groups
    var group_tops: [256]?*WorkspaceWindow = @splat(null);
    var focus_it = self.stack.iteratorFocus();
    while (focus_it.next()) |node| {
        const ww = node.workspace_window;
        if (ww.mode != .tiled) continue;
        const g = ww.label_group orelse continue;
        if (group_tops[g] == null) group_tops[g] = ww;
    }

    var group_it = self.stack.iteratorLayout();
    while (group_it.next()) |node| {
        const ww = node.workspace_window;
        if (ww.mode != .tiled) continue;
        const g = ww.label_group orelse continue;
        if (group_tops[g] != ww) ww.visibility = .occluded;
    }

    self.refreshLabelDeadline();
}

fn labelDigest(self: *const Self) u64 {
    var hasher = std.hash.Wyhash.init(0);
    var it = self.stack.iteratorLayout();
    while (it.next()) |node| {
        const ww = node.workspace_window;
        if (ww.mode != .tiled) continue;
        const g = ww.label_group orelse continue;
        if (ww.window.id) |id| hasher.update(&id);
        std.hash.autoHash(&hasher, g);
        std.hash.autoHash(&hasher, ww.layout_index);
        std.hash.autoHash(&hasher, ww.visibility != .occluded);
    }
    return hasher.final();
}

fn refreshLabelDeadline(self: *Self) void {
    const wm = self.workspace.window_manager;
    const digest = self.labelDigest();
    if (digest == self.layout_digest) return;
    self.layout_digest = digest;
    if (wm.config.label_mode == .transient) {
        self.labels_until = wm.nowMs() + @as(i64, wm.config.label_timeout_ms);
    }
}

fn classifyRect(rect: Rect, area: Rect, bw: i32) WorkspaceWindow.Visibility {
    const rx1 = rect.x + rect.width;
    const ry1 = rect.y + rect.height;
    const ax1 = area.x + area.width;
    const ay1 = area.y + area.height;

    if (rect.x >= area.x and rect.y >= area.y and rx1 <= ax1 and ry1 <= ay1) {
        return .visible;
    }

    const ix0 = @max(rect.x, area.x);
    const iy0 = @max(rect.y, area.y);
    const ix1 = @min(rx1, ax1);
    const iy1 = @min(ry1, ay1);

    if (ix1 <= ix0 or iy1 <= iy0) return .offscreen;

    const left = if (rect.x < area.x) ix0 - rect.x else -bw;
    const top = if (rect.y < area.y) iy0 - rect.y else -bw;
    const right = if (rx1 > ax1) ix1 - rect.x else rect.width + bw;
    const bottom = if (ry1 > ay1) iy1 - rect.y else rect.height + bw;

    return .{ .clipped = .{
        .x = left,
        .y = top,
        .width = right - left,
        .height = bottom - top,
    } };
}

/// render order and borders
fn computeRenderOrder(self: *Self) !void {
    var fullscreen_order: std.ArrayList(*river.NodeV1) = .empty;
    defer fullscreen_order.deinit(self.gpa);
    var floating_order: std.ArrayList(*river.NodeV1) = .empty;
    defer floating_order.deinit(self.gpa);
    var tiling_win: std.ArrayList(*river.NodeV1) = .empty;
    defer tiling_win.deinit(self.gpa);

    var i: usize = 0;
    var it = self.stack.iteratorFocus();
    while (it.next()) |node| {
        const ww = node.workspace_window;

        if (ww.window.fullscreen) {
            try fullscreen_order.append(self.gpa, ww.window.river_node);
        } else switch (ww.mode) {
            .floating => try floating_order.append(self.gpa, ww.window.river_node),
            .tiled => try tiling_win.append(self.gpa, ww.window.river_node),
        }

        ww.window.pending_render = ww.window.pending_render orelse .{};
        const focused = !ww.window.fullscreen and i == 0 and
            self.workspace.focused != null and self.workspace.focused == self;
        ww.window.pending_render.?.border_state = if (focused)
            .focused
        else if (ww.window.capture_sessions > 0)
            .captured
        else
            .unfocused;

        i += 1;
    }

    const wm = self.workspace.window_manager;
    try wm.pending_render_order.appendSlice(self.gpa, fullscreen_order.items);
    try wm.pending_render_order.appendSlice(self.gpa, floating_order.items);
    for (self.labels.items) |l| try wm.pending_render_order.append(self.gpa, l.node);
    try wm.pending_render_order.appendSlice(self.gpa, tiling_win.items);
}

fn commitTileState(self: *Self) !void {
    const wm = self.workspace.window_manager;
    const show_labels = switch (wm.config.label_mode) {
        .modifier => wm.super_pressed,
        .transient => self.labels_until > wm.nowMs(),
        .always => true,
        .never => false,
    };

    // A group here is a set of windows that are stacked on top of each other.
    // Per group: max label width for consistent look
    var group_max_width: [256]i32 = @splat(0);
    var mw_it = self.stack.iteratorLayout();
    while (mw_it.next()) |node| {
        const ww = node.workspace_window;
        if (ww.mode != .tiled) continue;
        const g = ww.label_group orelse continue;
        group_max_width[g] = @max(group_max_width[g], OverlayLabel.measureWidth(
            wm.font,
            ww.window.app_id orelse "",
            ww.window.title orelse "",
        ));
    }

    var used: usize = 0;
    var it = self.stack.iteratorLayout();
    while (it.next()) |node| {
        const ww = node.workspace_window;
        if (!show_labels or ww.mode != .tiled) continue;
        const g = ww.label_group orelse continue;
        const r = ww.tiled_rect orelse continue;
        if (r.width <= 0 or r.height <= 0) continue;

        const l = try self.labelSlot(used);
        used += 1;
        try l.prepare(
            .{ .x = r.x, .y = r.y, .width = @intCast(r.width), .height = @intCast(r.height) },
            ww.window.app_id orelse "",
            ww.window.title orelse "",
            ww.label_y_offset,
            ww.visibility != .occluded,
            group_max_width[g],
        );
    }
    for (self.labels.items[used..]) |l| try l.hide();
}

/// To be run during a render sequence if the user switches away from the workspace
pub fn hideAll(self: *Self) !void {
    var it = self.stack.iteratorLayout();
    while (it.next()) |node| {
        const ww = node.workspace_window;
        if (ww.window.pending_render == null) ww.window.pending_render = .{};
        ww.window.pending_render.?.visibility = .hide;
    }
    for (self.labels.items) |l| try l.hide();
    self.labels_until = 0;
}

pub fn focusedWindow(self: Self) ?*Window {
    return self.stack.focusedWindow();
}

pub fn focusedWorkspaceWindow(self: Self) ?*WorkspaceWindow {
    return self.stack.focusedWorkspaceWindow();
}

pub fn setLayoutParam(self: *Self, name: ?[]const u8, key: []const u8, value: []const u8) !void {
    const target: layout.Layout = if (name) |n|
        std.meta.stringToEnum(layout.Layout, n) orelse return error.UnknownLayout
    else
        self.active_layout;
    try self.layouts.setParam(target, key, value);
}

pub fn switchLayoutByName(self: *Self, str: []const u8) !void {
    const lay = std.meta.stringToEnum(layout.Layout, str) orelse return error.UnknownLayout;
    self.active_layout = lay;
}

pub fn switchLayoutNext(self: *Self) void {
    const count = @typeInfo(layout.Layouts).@"struct".field_names.len;
    const i: usize = @backingInt(self.active_layout);
    self.active_layout = @fromBackingInt(@intCast((i + 1) % count));
}

pub fn switchLayoutPrev(self: *Self) void {
    const count = @typeInfo(layout.Layouts).@"struct".field_names.len;
    const i: usize = @backingInt(self.active_layout);
    self.active_layout = @fromBackingInt(@intCast((i + count - 1) % count));
}

pub fn toMemory(self: *Self) !void {
    var it = self.stack.iteratorLayout();
    while (it.next()) |node| {
        const id = node.workspace_window.window.id orelse continue;
        try self.window_memory.append(self.gpa, id);
    }
}

pub fn reloadFromMemory(self: *Self, workspace: *Workspace) !void {
    defer self.window_memory.clearRetainingCapacity();

    const wm = workspace.window_manager;
    for (self.window_memory.items) |id| {
        const w = wm.windows_by_id.get(id[0..]) orelse continue;

        // Check haven first
        for (workspace.haven.items, 0..) |hw, i| {
            if (hw == w) {
                _ = workspace.haven.orderedRemove(i);
                try self.attachWindow(w);
                break;
            }
        } else {
            // Check other WorkspaceOutputs
            for (workspace.workspace_outputs.items) |wo| {
                if (wo == self) continue;
                if (wo.stack.fetchRemove(self.gpa, w)) |ww| {
                    ww.workspace_output = self;
                    try self.stack.insertAfter(self.gpa, ww);
                    break;
                }
            }
        }
    }
}

fn expectDragIgnoredWithoutRect(mode: WorkspaceWindow.Mode) !void {
    const gpa = std.testing.allocator;
    var window: Window = undefined;
    window.river_window = @ptrFromInt(0x1000);
    window.fullscreen = false;
    window.workspace_windows = .empty;
    defer window.workspace_windows.deinit(gpa);

    var workspace_output: Self = undefined;
    workspace_output.output = null;
    workspace_output.stack = .{};
    defer workspace_output.stack.deinit(gpa);

    const ww = try WorkspaceWindow.create(gpa, &window, &workspace_output);
    try workspace_output.stack.insertAfter(gpa, ww);
    workspace_output.stack.setMode(ww, mode);

    workspace_output.moveByDelta(5, 5);
    try workspace_output.resizeByDelta(5, 5, null);
    try std.testing.expectEqual(mode, ww.mode);
    try std.testing.expectEqual(null, ww.floating_rect);

    workspace_output.stack.setMode(ww, .floating);
    ww.floating_rect = .{ .x = 10, .y = 10, .width = 100, .height = 100 };
    workspace_output.moveByDelta(5, -5);
    try std.testing.expectEqual(Rect{ .x = 15, .y = 5, .width = 100, .height = 100 }, ww.floating_rect.?);
}

test "dragging a window that has no dimensions yet does nothing" {
    try expectDragIgnoredWithoutRect(.floating);
    try expectDragIgnoredWithoutRect(.tiled);
}
