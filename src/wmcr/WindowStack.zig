const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const log = std.log.scoped(.Workspace);

const wayland = @import("wayland");
const river = wayland.client.river;

const WorkspaceWindow = @import("WorkspaceWindow.zig");
const Window = @import("Window.zig");

const Node = struct {
    const Links = struct {
        prev: ?*Node = null,
        next: ?*Node = null,
    };

    workspace_window: *WorkspaceWindow,

    // column tag: nodes with the same tag form a column
    // must be contiguous in layout order
    column: u32,

    // This weight determines how much vertical space the window gets in a column
    height_weight: f32 = 1.0,

    layout_links: Links = .{},
    focus_links: Links = .{},
};

const Self = @This();

layout_first: ?*Node = null,
layout_last: ?*Node = null,

focus_first: ?*Node = null,
focus_last: ?*Node = null,

tiled_count: usize = 0,

focus_requests: u32 = 0,

column_counter: u32 = 0,

// width per column tag
column_widths: std.AutoHashMapUnmanaged(u32, i32) = .{},

object_map: std.AutoHashMapUnmanaged(*river.WindowV1, *Node) = .{},

pub fn deinit(self: *Self, gpa: Allocator) void {
    self.object_map.deinit(gpa);
    self.column_widths.deinit(gpa);

    var it = self.iteratorLayout();
    while (it.next()) |node| {
        node.workspace_window.destroy(gpa);
        gpa.destroy(node);
    }

    self.layout_first = null;
    self.layout_last = null;
    self.focus_first = null;
    self.focus_last = null;
    self.tiled_count = 0;
}

pub fn setMode(self: *Self, workspace_window: *WorkspaceWindow, new_mode: WorkspaceWindow.Mode) void {
    const old_mode = workspace_window.mode;
    if (old_mode == new_mode) return;

    if (old_mode == .tiled) self.tiled_count -= 1;
    if (new_mode == .tiled) self.tiled_count += 1;

    workspace_window.mode = new_mode;
}

pub fn removeByRiverWindow(self: *Self, gpa: Allocator, river_window: *river.WindowV1) bool {
    const node = self.object_map.get(river_window) orelse return false;
    _ = self.object_map.remove(river_window);
    const workspace_window = node.workspace_window;
    self.removeNode(gpa, node);
    workspace_window.destroy(gpa);
    return true;
}

pub fn fetchRemove(self: *Self, gpa: Allocator, window: *Window) ?*WorkspaceWindow {
    const entry = self.object_map.fetchRemove(window.river_window) orelse return null;
    const node = entry.value;
    const workspace_window = node.workspace_window;
    self.removeNode(gpa, node);
    return workspace_window;
}

/// interactive_op: true if focusing is implicit at the start of
/// an interactive pointer operation
pub fn focusByRiverWindow(self: *Self, river_window: *river.WindowV1, interactive_op: bool) void {
    const node = self.object_map.get(river_window) orelse return;
    if (!interactive_op) self.focus_requests +%= 1;
    self.metaMoveToFirst("focus", node);
}

/// Takes ownership of workspace_window
pub fn insertAfter(self: *Self, gpa: Allocator, workspace_window: *WorkspaceWindow) !void {
    if (self.object_map.contains(workspace_window.window.river_window)) {
        workspace_window.destroy(gpa);
        return;
    }

    const node = try gpa.create(Node);
    errdefer gpa.destroy(node);

    try self.object_map.put(gpa, workspace_window.window.river_window, node);
    errdefer _ = self.object_map.remove(workspace_window.window.river_window);

    node.* = .{ .workspace_window = workspace_window, .column = self.column_counter };
    self.column_counter +%= 1;

    if (self.focus_first) |focused_node| {
        // Don't insert into the middle of a column
        // a new window goes after the focused window's whole column
        self.metaInsertAfter("layout", columnLast(focused_node), node);
    } else {
        self.metaAppend("layout", node);
    }
    self.metaPrepend("focus", node);

    if (node.workspace_window.mode == .tiled) self.tiled_count += 1;
}

pub fn columnWidth(self: *const Self, column: u32) ?i32 {
    return self.column_widths.get(column);
}

pub fn setColumnWidth(self: *Self, gpa: Allocator, column: u32, width: i32) !void {
    try self.column_widths.put(gpa, column, width);
}

/// Tag of the focused window's own column
pub fn focusedColumnTag(self: *const Self) ?u32 {
    const focused = self.focus_first orelse return null;
    return focused.column;
}

/// Tag of the column immediately after the focused window's own column
pub fn nextColumnTag(self: *const Self) ?u32 {
    const focused = self.focus_first orelse return null;
    const next = columnLast(focused).layout_links.next orelse return null;
    return next.column;
}

/// Tag of the column immediately before the focused window's own column
pub fn previousColumnTag(self: *const Self) ?u32 {
    const focused = self.focus_first orelse return null;
    const prev = columnFirst(focused).layout_links.prev orelse return null;
    return prev.column;
}

/// Last node of the column containing `node`
fn columnLast(node: *Node) *Node {
    var last = node;
    while (last.layout_links.next) |next| {
        if (next.column != last.column) break;
        last = next;
    }
    return last;
}

/// First node of the column containing `node`
fn columnFirst(node: *Node) *Node {
    var first = node;
    while (first.layout_links.prev) |prev| {
        if (prev.column != first.column) break;
        first = prev;
    }
    return first;
}

/// Number of windows in the column containing `node`
fn columnSize(node: *Node) usize {
    var count: usize = 1;

    var prev = node.layout_links.prev;
    while (prev) |p| : (prev = p.layout_links.prev) {
        if (p.column != node.column) break;
        count += 1;
    }

    var next = node.layout_links.next;
    while (next) |n| : (next = n.layout_links.next) {
        if (n.column != node.column) break;
        count += 1;
    }

    return count;
}

/// Next tiled window in the same column as `node`, skipping floating ones
fn nextInColumn(node: *Node) ?*Node {
    var next = node.layout_links.next;
    while (next) |n| : (next = n.layout_links.next) {
        if (n.column != node.column) return null;
        if (n.workspace_window.mode == .tiled) return n;
    }
    return null;
}

/// Previous tiled window in the same column as `node`, skipping floating ones
fn previousInColumn(node: *Node) ?*Node {
    var prev = node.layout_links.prev;
    while (prev) |p| : (prev = p.layout_links.prev) {
        if (p.column != node.column) return null;
        if (p.workspace_window.mode == .tiled) return p;
    }
    return null;
}

/// Sum of height_weight across the tiled windows in the column containing `node`
fn columnWeight(node: *Node) f32 {
    var total: f32 = 0;
    var cur: ?*Node = columnFirst(node);
    while (cur) |c| : (cur = c.layout_links.next) {
        if (c.column != node.column) break;
        if (c.workspace_window.mode == .tiled) total += c.height_weight;
    }
    return total;
}

pub fn focusedWindow(self: *const Self) ?*Window {
    if (self.focus_first) |node| {
        return node.workspace_window.window;
    }
    return null;
}

pub fn focusedWorkspaceWindow(self: *const Self) ?*WorkspaceWindow {
    if (self.focus_first) |node| {
        return node.workspace_window;
    }
    return null;
}

/// layout order stable
/// next tiling window from layout order (wrapped) goes on top of focus order
/// from fullscreen window: unfullscreen, then focus next tiled
/// from floating window: leave floating, focus next tiled
pub fn focusNext(self: *Self) void {
    const focused_node = self.focus_first orelse return;
    focused_node.workspace_window.window.fullscreen = false;

    var next = self.metaNextWrap("layout", focused_node);
    while (next) |node| : (next = self.metaNextWrap("layout", node)) {
        if (node == focused_node) return;

        if (node.workspace_window.mode == .tiled) {
            self.metaMoveToFirst("focus", node);
            return;
        }
    }
}

/// see focusNext()
pub fn focusPrevious(self: *Self) void {
    const focused_node = self.focus_first orelse return;
    focused_node.workspace_window.window.fullscreen = false;

    var prev = self.metaPreviousWrap("layout", focused_node);
    while (prev) |node| : (prev = self.metaPreviousWrap("layout", node)) {
        if (node == focused_node) return;

        if (node.workspace_window.mode == .tiled) {
            self.metaMoveToFirst("focus", node);
            return;
        }
    }
}

/// focus order stable
/// swap next tiling window (wrapped) in layout order
/// from fullscreen: unfullscreen, then swap in tiled order
/// from floating no-op
pub fn swapNext(self: *Self) void {
    const focused_node = self.focus_first orelse return;
    focused_node.workspace_window.window.fullscreen = false;

    if (focused_node.workspace_window.mode == .floating) {
        return;
    }

    var next = self.metaNextWrap("layout", focused_node);
    while (next) |node| : (next = self.metaNextWrap("layout", node)) {
        if (node == focused_node) return;

        if (node.workspace_window.mode == .tiled) {
            self.swapWindows(focused_node, node);
            return;
        }
    }
}

/// see swapNext()
pub fn swapPrevious(self: *Self) void {
    const focused_node = self.focus_first orelse return;
    focused_node.workspace_window.window.fullscreen = false;

    if (focused_node.workspace_window.mode == .floating) {
        return;
    }

    var prev = self.metaPreviousWrap("layout", focused_node);
    while (prev) |node| : (prev = self.metaPreviousWrap("layout", node)) {
        if (node == focused_node) return;

        if (node.workspace_window.mode == .tiled) {
            self.swapWindows(focused_node, node);
            return;
        }
    }
}

/// Swap two arbitrary windows in layout order
/// Window moving out of column gets a fresh column
/// Window moving into a column adjusts to column
pub fn swap(self: *Self, a: *WorkspaceWindow, b: *WorkspaceWindow) void {
    if (a == b) return;
    const node_a = self.object_map.get(a.window.river_window) orelse return;
    const node_b = self.object_map.get(b.window.river_window) orelse return;
    self.swapWindows(node_a, node_b);
}

/// Swap window with cross-outputs
pub fn swapAcross(
    self: *Self,
    gpa: Allocator,
    other: *Self,
    a: *WorkspaceWindow,
    b: *WorkspaceWindow,
) !void {
    const node_a = self.object_map.get(a.window.river_window) orelse return;
    const node_b = other.object_map.get(b.window.river_window) orelse return;

    const slot_a = Slot.of(node_a);
    const slot_b = Slot.of(node_b);
    const a_focused = self.focus_first == node_a;
    const b_focused = other.focus_first == node_b;

    _ = self.fetchRemove(gpa, a.window);
    _ = other.fetchRemove(gpa, b.window);

    try other.insertAtSlot(gpa, a, slot_b, a_focused);
    try self.insertAtSlot(gpa, b, slot_a, b_focused);
}

/// Slot of a removed node to insert another window into
const Slot = struct {
    layout_after: ?*Node,
    focus_after: ?*Node,
    column: ?struct { tag: u32, weight: f32 },

    fn of(node: *Node) Slot {
        return .{
            .layout_after = node.layout_links.prev,
            .focus_after = node.focus_links.prev,
            .column = if (columnSize(node) > 1)
                .{ .tag = node.column, .weight = node.height_weight }
            else
                null,
        };
    }
};

fn insertAtSlot(
    self: *Self,
    gpa: Allocator,
    workspace_window: *WorkspaceWindow,
    slot: Slot,
    keep_focus: bool,
) !void {
    const node = try gpa.create(Node);
    errdefer gpa.destroy(node);

    try self.object_map.put(gpa, workspace_window.window.river_window, node);
    errdefer _ = self.object_map.remove(workspace_window.window.river_window);

    node.* = .{
        .workspace_window = workspace_window,
        .column = if (slot.column) |c| c.tag else self.freshColumn(),
        .height_weight = if (slot.column) |c| c.weight else 1.0,
    };

    if (slot.layout_after) |prev| {
        self.metaInsertAfter("layout", prev, node);
    } else {
        self.metaPrepend("layout", node);
    }
    if (slot.focus_after) |prev| {
        if (keep_focus) self.metaPrepend("focus", node) else self.metaInsertAfter("focus", prev, node);
    } else {
        self.metaPrepend("focus", node);
    }

    if (workspace_window.mode == .tiled) self.tiled_count += 1;
}

fn swapWindows(self: *Self, a: *Node, b: *Node) void {
    const size_a = columnSize(a);
    const size_b = columnSize(b);

    if (size_a > 1 or size_b > 1) {
        const tag_a = a.column;
        const weight_a = a.height_weight;
        const tag_b = b.column;
        const weight_b = b.height_weight;

        if (size_a > 1) {
            b.column = tag_a;
            b.height_weight = weight_a;
        } else {
            b.column = self.column_counter;
            self.column_counter +%= 1;
            b.height_weight = 1.0;
        }

        if (size_b > 1) {
            a.column = tag_b;
            a.height_weight = weight_b;
        } else {
            a.column = self.column_counter;
            self.column_counter +%= 1;
            a.height_weight = 1.0;
        }
    }

    self.metaSwapNodes("layout", a, b);
}

fn layoutInsertBefore(self: *Self, before: *Node, node: *Node) void {
    if (before.layout_links.prev) |prev| {
        self.metaInsertAfter("layout", prev, node);
    } else {
        self.metaPrepend("layout", node);
    }
}

fn freshColumn(self: *Self) u32 {
    defer self.column_counter +%= 1;
    return self.column_counter;
}

/// Move the focused window into the top of the next column in layout order.
/// No-op if it's already in the last column, or if floating.
pub fn mergeRight(self: *Self) void {
    const focused = self.focus_first orelse return;
    focused.workspace_window.window.fullscreen = false;
    if (focused.workspace_window.mode == .floating) return;

    const next_col_first = columnLast(focused).layout_links.next orelse return;
    const target = next_col_first.column;

    self.metaRemove("layout", focused);
    self.layoutInsertBefore(next_col_first, focused);

    focused.column = target;
    focused.height_weight = 1.0;
}

/// Move the focused window into the bottom of the previous column in layout order.
/// No-op if it's already in the first column, or if floating.
pub fn mergeLeft(self: *Self) void {
    const focused = self.focus_first orelse return;
    focused.workspace_window.window.fullscreen = false;
    if (focused.workspace_window.mode == .floating) return;

    const prev_col_last = columnFirst(focused).layout_links.prev orelse return;
    const target = prev_col_last.column;

    self.metaRemove("layout", focused);
    self.metaInsertAfter("layout", prev_col_last, focused);

    focused.column = target;
    focused.height_weight = 1.0;
}

/// Split the focused window into its own column, right after its old column.
/// No-op if floating.
pub fn splitRight(self: *Self) void {
    const focused = self.focus_first orelse return;
    focused.workspace_window.window.fullscreen = false;
    if (focused.workspace_window.mode == .floating) return;

    const last = columnLast(focused);
    if (last != focused) {
        self.metaRemove("layout", focused);
        self.metaInsertAfter("layout", last, focused);
    }

    focused.column = self.freshColumn();
    focused.height_weight = 1.0;
}

/// Split the focused window into its own column, right before its old column.
/// No-op if floating.
pub fn splitLeft(self: *Self) void {
    const focused = self.focus_first orelse return;
    focused.workspace_window.window.fullscreen = false;
    if (focused.workspace_window.mode == .floating) return;

    const first = columnFirst(focused);
    if (first != focused) {
        self.metaRemove("layout", focused);
        self.layoutInsertBefore(first, focused);
    }

    focused.column = self.freshColumn();
    focused.height_weight = 1.0;
}

/// A share of 1 is the whole column
pub fn setHeightShare(self: *Self, share: f32) void {
    const focused = self.focus_first orelse return;
    focused.height_weight = share * @as(f32, @floatFromInt(columnSize(focused)));
}

/// Resize focused window height by resizing the weight
/// Anchor decides from which window to take the space (above or below)
pub fn resizeWeight(self: *Self, gy: i32, column_height: i32, anchor: ?WorkspaceWindow.Quadrant) void {
    const focused = self.focus_first orelse return;
    if (focused.workspace_window.mode != .tiled) return;
    if (gy == 0 or column_height <= 0) return;

    const prefer_below = if (anchor) |a| switch (a) {
        .sw, .se => true,
        .nw, .ne => false,
    } else true;

    const neighbor = (if (prefer_below) nextInColumn(focused) else previousInColumn(focused)) orelse
        (if (prefer_below) previousInColumn(focused) else nextInColumn(focused)) orelse return;

    const total_weight = columnWeight(focused);
    if (total_weight <= 0) return;

    var delta = @as(f32, @floatFromInt(gy)) / @as(f32, @floatFromInt(column_height)) * total_weight;

    const min_weight: f32 = 0.1;
    var new_focused = focused.height_weight + delta;
    var new_neighbor = neighbor.height_weight - delta;

    if (new_focused < min_weight) {
        delta = min_weight - focused.height_weight;
        new_focused = min_weight;
        new_neighbor = neighbor.height_weight - delta;
    }
    if (new_neighbor < min_weight) {
        delta = neighbor.height_weight - min_weight;
        new_neighbor = min_weight;
        new_focused = focused.height_weight + delta;
    }

    focused.height_weight = new_focused;
    neighbor.height_weight = new_neighbor;
}

pub fn iteratorLayout(self: *const Self) MetaIterator("layout") {
    return MetaIterator("layout").init(self);
}

pub fn iteratorFocus(self: *const Self) MetaIterator("focus") {
    return MetaIterator("focus").init(self);
}

/// Iterates over tiled windows in layout order, skipping floating
pub fn iteratorTiled(self: *const Self) TiledIterator {
    return .{ .current = self.layout_first };
}

const TiledIterator = struct {
    current: ?*Node,

    pub fn next(self: *@This()) ?*WorkspaceWindow {
        while (self.current) |node| {
            self.current = node.layout_links.next;
            if (node.workspace_window.mode == .tiled) return node.workspace_window;
        }
        return null;
    }
};

/// Iterates over columns in layout order.
pub fn iteratorColumns(self: *const Self) ColumnIterator {
    return .{ .current = self.layout_first, .stack = self };
}

const Column = struct {
    tag: u32,
    width: ?i32,
    first: *Node,
    end: ?*Node,

    pub fn windows(self: Column) ColumnWindowIterator {
        return .{ .current = self.first, .end = self.end };
    }
};

/// Iterates over the tiled windows in one column
const ColumnWindowIterator = struct {
    current: ?*Node,
    end: ?*Node,

    pub fn next(self: *@This()) ?struct { ww: *WorkspaceWindow, height_weight: f32 } {
        while (self.current) |node| {
            if (node == self.end) {
                self.current = null;
                return null;
            }
            self.current = node.layout_links.next;
            if (node.workspace_window.mode == .tiled) {
                return .{ .ww = node.workspace_window, .height_weight = node.height_weight };
            }
        }
        return null;
    }
};

const ColumnIterator = struct {
    current: ?*Node,
    stack: *const Self,

    pub fn next(self: *@This()) ?Column {
        // Skip floating windows to find the start of the next column.
        while (self.current) |n| {
            if (n.workspace_window.mode == .tiled) break;
            self.current = n.layout_links.next;
        } else return null;

        const start = self.current.?;
        const tag = start.column;

        var node: ?*Node = start;
        while (node) |n| : (node = n.layout_links.next) {
            if (n.column != tag) break;
        }
        self.current = node;

        return .{
            .tag = tag,
            .width = self.stack.columnWidth(tag),
            .first = start,
            .end = node,
        };
    }
};

fn MetaIterator(
    comptime name: []const u8,
) type {
    return struct {
        current: ?*Node,

        fn init(self: *const Self) @This() {
            return .{ .current = @field(self, name ++ "_first") };
        }

        pub fn next(it: *@This()) ?*Node {
            const node = it.current orelse return null;
            it.current = @field(node, name ++ "_links").next;
            return node;
        }
    };
}

fn metaInsertAfter(
    self: *Self,
    comptime name: []const u8,
    after: *Node,
    node: *Node,
) void {
    const after_links = &@field(after, name ++ "_links");
    const next = after_links.next;
    const links = &@field(node, name ++ "_links");

    links.prev = after;
    links.next = next;
    after_links.next = node;

    if (next) |n| {
        @field(n, name ++ "_links").prev = node;
    } else {
        @field(self, name ++ "_last") = node;
    }
}

fn metaPreviousWrap(
    self: *Self,
    comptime name: []const u8,
    node: *Node,
) ?*Node {
    const links = &@field(node, name ++ "_links");
    if (links.prev) |n| {
        return n;
    }
    return @field(self, name ++ "_last");
}

fn metaNextWrap(
    self: *Self,
    comptime name: []const u8,
    node: *Node,
) ?*Node {
    const links = &@field(node, name ++ "_links");
    if (links.next) |n| {
        return n;
    }
    return @field(self, name ++ "_first");
}

fn metaAppend(
    self: *Self,
    comptime name: []const u8,
    node: *Node,
) void {
    const last_ptr = @field(self, name ++ "_last");
    const links = &@field(node, name ++ "_links");

    links.prev = last_ptr;
    links.next = null;

    if (last_ptr) |last| {
        @field(last, name ++ "_links").next = node;
        @field(self, name ++ "_last") = node;
    } else {
        @field(self, name ++ "_first") = node;
        @field(self, name ++ "_last") = node;
    }
}

fn metaPrepend(
    self: *Self,
    comptime name: []const u8,
    node: *Node,
) void {
    const first_ptr = @field(self, name ++ "_first");
    const links = &@field(node, name ++ "_links");

    links.prev = null;
    links.next = first_ptr;

    if (first_ptr) |first| {
        @field(first, name ++ "_links").prev = node;
        @field(self, name ++ "_first") = node;
    } else {
        @field(self, name ++ "_first") = node;
        @field(self, name ++ "_last") = node;
    }
}

fn metaRemove(
    self: *Self,
    comptime name: []const u8,
    node: *Node,
) void {
    const links = &@field(node, name ++ "_links");
    const prev_ptr = links.prev;
    const next_ptr = links.next;

    if (prev_ptr) |prev| {
        @field(prev, name ++ "_links").next = next_ptr;
    } else {
        // removing first
        @field(self, name ++ "_first") = next_ptr;
    }

    if (next_ptr) |next| {
        @field(next, name ++ "_links").prev = prev_ptr;
    } else {
        // removing last
        @field(self, name ++ "_last") = prev_ptr;
    }

    links.prev = null;
    links.next = null;
}

fn removeNode(self: *Self, gpa: Allocator, node: *Node) void {
    self.metaRemove("layout", node);
    self.metaRemove("focus", node);

    if (node.workspace_window.mode == .tiled) self.tiled_count -= 1;

    gpa.destroy(node);
}

fn metaMoveToFirst(
    self: *Self,
    comptime name: []const u8,
    node: *Node,
) void {
    // Already first, nothing to do
    if (@field(self, name ++ "_first") == node) return;

    self.metaRemove(name, node);
    self.metaPrepend(name, node);
}

fn metaSwapAdjacent(
    self: *Self,
    comptime name: []const u8,
    a: *Node, // must be immediately before b
    b: *Node, // must be immediately after a
) void {
    const a_links = &@field(a, name ++ "_links");
    const b_links = &@field(b, name ++ "_links");

    assert(a_links.next == b);
    assert(b_links.prev == a);

    const p = a_links.prev;
    const n = b_links.next;

    if (p) |pp| @field(pp, name ++ "_links").next = b else @field(self, name ++ "_first") = b;
    if (n) |nn| @field(nn, name ++ "_links").prev = a else @field(self, name ++ "_last") = a;

    b_links.prev = p;
    b_links.next = a;

    a_links.prev = b;
    a_links.next = n;
}

fn metaSwapNodes(
    self: *Self,
    comptime name: []const u8,
    a: *Node,
    b: *Node,
) void {
    if (a == b) return;

    const a_links = &@field(a, name ++ "_links");
    const b_links = &@field(b, name ++ "_links");

    if (a_links.next == b) {
        self.metaSwapAdjacent(name, a, b);
        return;
    }
    if (b_links.next == a) {
        self.metaSwapAdjacent(name, b, a);
        return;
    }

    const a_prev = a_links.prev;
    const a_next = a_links.next;
    const b_prev = b_links.prev;
    const b_next = b_links.next;

    if (a_prev) |node| {
        @field(node, name ++ "_links").next = b;
    } else {
        @field(self, name ++ "_first") = b;
    }

    if (a_next) |node| {
        @field(node, name ++ "_links").prev = b;
    } else {
        @field(self, name ++ "_last") = b;
    }

    if (b_prev) |node| {
        @field(node, name ++ "_links").next = a;
    } else {
        @field(self, name ++ "_first") = a;
    }

    if (b_next) |node| {
        @field(node, name ++ "_links").prev = a;
    } else {
        @field(self, name ++ "_last") = a;
    }

    a_links.prev = b_prev;
    a_links.next = b_next;

    b_links.prev = a_prev;
    b_links.next = a_next;
}
