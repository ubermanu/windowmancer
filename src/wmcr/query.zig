const std = @import("std");

const Config = @import("Config.zig");
const Context = @import("Context.zig");
const ContextOutput = @import("ContextOutput.zig");
const ContextWindow = @import("ContextWindow.zig");
const Output = @import("Output.zig");
const Window = @import("Window.zig");
const WindowManager = @import("WindowManager.zig");
const WindowStack = @import("WindowStack.zig");
const cmd = @import("cmd.zig");
const Rect = @import("utils").Rect;

pub fn doQuery(self: *WindowManager, query: cmd.Query) ![]const u8 {
    switch (query) {
        .list => |list| switch (list) {
            .window => |q| {
                if (q.json) return try listWindowsJsonAlloc(self, q.watch);
                return try listWindowsAlloc(self);
            },
            .context => |q| {
                if (q.json) return try listContextsJsonAlloc(self, q.watch);
                return try listContextsAlloc(self);
            },
            .output => |q| {
                if (q.json) return try listOutputsJsonAlloc(self, q.watch);
                return try listOutputsAlloc(self);
            },
            .rule => |q| {
                if (q.json) return try listRulesJsonAlloc(self, q.watch);
                return try listRulesAlloc(self);
            },
        },
        .get => |get| switch (get) {
            .mode => return try self.gpa.dupe(u8, self.mode),
            .layout => {
                const co = self.currentContext().?.focused orelse return error.NoFocusedOutput;
                return try self.gpa.dupe(u8, @tagName(co.active_layout));
            },
            .context => {
                const context = self.currentContext().?;
                return try self.gpa.dupe(u8, context.name);
            },
            .output => {
                const ctx = self.currentContext() orelse return error.NoFocusedOutput;
                const co = ctx.focused orelse return error.NoFocusedOutput;
                const output = co.output orelse return error.NoFocusedOutput;
                return try self.gpa.dupe(u8, output.name.?);
            },
            .window => {
                const ctx = self.currentContext() orelse return error.NoFocusedOutput;
                const co = ctx.focused orelse return error.NoFocusedOutput;
                const window = co.stack.focusedWindow() orelse return error.NoFocusedWindow;
                return try self.gpa.dupe(u8, window.title orelse "");
            },
        },
    }
}

fn contextInMru(self: *WindowManager, context: *Context) bool {
    return context.mru_node.prev != null or
        context.mru_node.next != null or
        self.mru_contexts.first == &context.mru_node;
}

fn listContextsAlloc(self: *WindowManager) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;

    var node = self.mru_contexts.first;
    while (node) |n| : (node = n.next) {
        const context: *Context = @fieldParentPtr("mru_node", n);
        if (i != 0) try out.appendSlice(self.gpa, "\n");
        try out.appendSlice(self.gpa, context.name);
        i += 1;
    }

    for (self.contexts.items) |context| {
        if (contextInMru(self, context)) continue;
        if (i != 0) try out.appendSlice(self.gpa, "\n");
        try out.appendSlice(self.gpa, context.name);
        i += 1;
    }

    return out.toOwnedSlice(self.gpa);
}

fn listContextsJsonAlloc(self: *WindowManager, watch: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(self.gpa);
    defer out.deinit();
    var ws: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{ .whitespace = if (watch) .minified else .indent_2 },
    };

    try ws.beginArray();
    var node = self.mru_contexts.first;
    var i: usize = 0;
    while (node) |n| : (node = n.next) {
        const context: *Context = @fieldParentPtr("mru_node", n);
        try writeContext(&ws, context, i == 0);
        i += 1;
    }

    for (self.contexts.items) |context| {
        if (contextInMru(self, context)) continue;
        try writeContext(&ws, context, false);
    }

    try ws.endArray();
    return out.toOwnedSlice();
}

/// full tree: contexts -> outputs -> windows in layout order.
fn writeContext(ws: *std.json.Stringify, context: *Context, current: bool) !void {
    const focused_window: ?[32]u8 = blk: {
        const co = context.focused orelse break :blk null;
        const w = co.stack.focusedWindow() orelse break :blk null;
        break :blk w.id;
    };

    try ws.beginObject();

    try ws.objectField("id");
    try ws.write(context.id);

    try ws.objectField("name");
    try ws.write(context.name);

    try ws.objectField("current");
    try ws.write(current);

    try ws.objectField("focused_output");
    try ws.write(if (context.focused) |co| co.output_id else null);

    try ws.objectField("focused_window");
    try ws.write(focused_window);

    try ws.objectField("outputs");
    try ws.beginArray();
    for (context.window_manager.outputs.items) |output| {
        const co = context.contextOutputForOutput(output) orelse continue;
        try writeContextOutput(ws, co);
    }
    try ws.endArray();

    try ws.endObject();
}

fn writeContextOutput(ws: *std.json.Stringify, co: *ContextOutput) !void {
    const o = co.output.?;

    try ws.beginObject();

    try ws.objectField("id");
    try ws.write(co.output_id);

    try ws.objectField("name");
    try ws.write(o.name);

    try ws.objectField("focused");
    try ws.write(co.context.focused == co);

    // duplicated from `output list`
    try ws.objectField("x");
    try ws.write(o.x);
    try ws.objectField("y");
    try ws.write(o.y);
    try ws.objectField("width");
    try ws.write(o.width);
    try ws.objectField("height");
    try ws.write(o.height);

    try ws.objectField("usable");
    try ws.write(o.usableRect());

    try ws.objectField("layout");
    try ws.beginObject();
    try ws.objectField("name");
    try ws.write(@tagName(co.active_layout));
    try ws.endObject();

    try ws.objectField("windows");
    try ws.beginArray();
    var it = co.stack.iteratorLayout();
    var index: usize = 0;
    while (it.next()) |node| : (index += 1) {
        try writeContextWindow(ws, co, node.ctx_window, node.column, index);
    }
    try ws.endArray();

    try ws.endObject();
}

fn writeContextWindow(
    ws: *std.json.Stringify,
    co: *ContextOutput,
    cw: *ContextWindow,
    column: u32,
    index: usize,
) !void {
    const rect = cw.rect();
    const clip: ?Rect = switch (cw.visibility) {
        .clipped => |box| box,
        else => null,
    };

    try ws.beginObject();

    try ws.objectField("id");
    try ws.write(cw.window.id);

    try ws.objectField("mode");
    try ws.write(@tagName(cw.mode));

    try ws.objectField("index");
    try ws.write(index);

    try ws.objectField("focus_index");
    try ws.write(focusIndex(&co.stack, cw));

    // same label group for windows stacked on top of each other
    try ws.objectField("group_key");
    try ws.write(if (cw.mode == .tiled) cw.label_group else null);

    try ws.objectField("column");
    try ws.write(column);

    try ws.objectField("visibility");
    try ws.write(@tagName(cw.visibility));

    try ws.objectField("clip");
    try ws.write(clip);

    try ws.objectField("fullscreen");
    try ws.write(cw.window.fullscreen);

    try ws.objectField("x");
    try ws.write(if (rect) |r| r.x else null);
    try ws.objectField("y");
    try ws.write(if (rect) |r| r.y else null);
    try ws.objectField("width");
    try ws.write(if (rect) |r| r.width else null);
    try ws.objectField("height");
    try ws.write(if (rect) |r| r.height else null);

    try ws.endObject();
}

/// position in focus order (of the relevant output)
/// this is 0 for the focused window
fn focusIndex(stack: *const WindowStack, cw: *ContextWindow) ?usize {
    var it = stack.iteratorFocus();
    var i: usize = 0;
    while (it.next()) |node| : (i += 1) {
        if (node.ctx_window == cw) return i;
    }
    return null;
}

fn listOutputsAlloc(self: *WindowManager) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (self.outputs.items, 0..) |o, i| {
        if (i != 0) try out.appendSlice(self.gpa, "\n");
        const s = try std.fmt.allocPrint(self.gpa, "{s}\t{s}", .{ o.id(), o.name.? });
        defer self.gpa.free(s);
        try out.appendSlice(self.gpa, s);
    }
    return out.toOwnedSlice(self.gpa);
}

fn listOutputsJsonAlloc(self: *WindowManager, watch: bool) ![]const u8 {
    const focused_output: ?*Output = blk: {
        const ctx = self.currentContext() orelse break :blk null;
        const co = ctx.focused orelse break :blk null;
        break :blk co.output;
    };

    var out: std.Io.Writer.Allocating = .init(self.gpa);
    defer out.deinit();
    var ws: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{ .whitespace = if (watch) .minified else .indent_2 },
    };

    try ws.beginArray();
    for (self.outputs.items) |o| {
        try writeOutput(&ws, o, focused_output == o);
    }
    try ws.endArray();

    return out.toOwnedSlice();
}

fn ruleTypeName(id: Config.RuleListId, positive: bool) []const u8 {
    return switch (id) {
        .float => if (positive) "float" else "no-float",
        .tearing => if (positive) "tearing" else "no-tearing",
        .context => "context",
    };
}

fn listRulesAlloc(self: *WindowManager) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;

    var first = true;
    for (std.enums.values(Config.RuleListId)) |id| {
        const list = self.config.rules.get(id);
        const keys = list.map.keys();
        const values = list.map.values();
        for (keys, values) |r, value| {
            if (!first) try out.appendSlice(self.gpa, "\n");
            first = false;
            var args_buf: []const u8 = "";
            if (value.args) |args| {
                args_buf = try std.mem.join(self.gpa, " ", args);
            }
            defer if (value.args) |_| self.gpa.free(args_buf);

            const s = try std.fmt.allocPrint(self.gpa, "{s}\t{s}\t{s}\t{s}", .{
                ruleTypeName(id, value.polarity),
                r.app_id orelse "*",
                r.title orelse "*",
                args_buf,
            });
            defer self.gpa.free(s);
            try out.appendSlice(self.gpa, s);
        }
    }

    return out.toOwnedSlice(self.gpa);
}

fn listRulesJsonAlloc(self: *WindowManager, watch: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(self.gpa);
    defer out.deinit();
    var ws: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{ .whitespace = if (watch) .minified else .indent_2 },
    };

    try ws.beginArray();
    for (std.enums.values(Config.RuleListId)) |id| {
        const list = self.config.rules.get(id);
        const keys = list.map.keys();
        const values = list.map.values();
        for (keys, values) |r, value| {
            try ws.beginObject();
            try ws.objectField("category");
            try ws.write(@tagName(id));
            try ws.objectField("type");
            try ws.write(ruleTypeName(id, value.polarity));
            try ws.objectField("app_id");
            try ws.write(r.app_id);
            try ws.objectField("title");
            try ws.write(r.title);
            try ws.objectField("arguments");
            if (value.args) |args| {
                try ws.beginArray();
                for (args) |arg| {
                    try ws.write(arg);
                }
                try ws.endArray();
            } else {
                try ws.write(null);
            }
            try ws.endObject();
        }
    }
    try ws.endArray();

    return out.toOwnedSlice();
}

fn listWindowsAlloc(self: *WindowManager) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;

    var it = self.windows_by_id.valueIterator();
    var i: usize = 0;
    while (it.next()) |window| {
        if (i != 0) try out.appendSlice(self.gpa, "\n");
        const s = try std.fmt.allocPrint(self.gpa, "{s}\t[{s}] {s}", .{
            window.*.id.?,
            window.*.app_id.?,
            window.*.title.?,
        });
        defer self.gpa.free(s);
        try out.appendSlice(self.gpa, s);
        i += 1;
    }

    return out.toOwnedSlice(self.gpa);
}

fn listWindowsJsonAlloc(self: *WindowManager, watch: bool) ![]const u8 {
    const focused_window: ?*Window = blk: {
        const ctx = self.currentContext() orelse break :blk null;
        const co = ctx.focused orelse break :blk null;
        break :blk co.stack.focusedWindow();
    };

    var out: std.Io.Writer.Allocating = .init(self.gpa);
    defer out.deinit();
    var ws: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{ .whitespace = if (watch) .minified else .indent_2 },
    };

    try ws.beginArray();
    var it = self.windows_by_id.iterator();
    while (it.next()) |kv| {
        const w = kv.value_ptr.*;
        try writeWindow(self, &ws, w.id.?[0..], w, focused_window == w);
    }
    try ws.endArray();

    return out.toOwnedSlice();
}

fn writeWindow(self: *WindowManager, ws: *std.json.Stringify, id: []const u8, w: *Window, focused: bool) !void {
    try ws.beginObject();

    try ws.objectField("id");
    try ws.write(id);

    try ws.objectField("app_id");
    try ws.write(w.app_id);

    try ws.objectField("title");
    try ws.write(w.title);

    try ws.objectField("focused");
    try ws.write(focused);

    try ws.objectField("fullscreen");
    try ws.write(w.fullscreen);

    try ws.objectField("capture_sessions");
    try ws.write(w.capture_sessions);

    try ws.objectField("presentation_hint");
    try ws.write(@tagName(w.presentation_hint));

    try ws.objectField("min_width");
    try ws.write(w.min_width);

    try ws.objectField("min_height");
    try ws.write(w.min_height);

    try ws.objectField("max_width");
    try ws.write(w.max_width);

    try ws.objectField("max_height");
    try ws.write(w.max_height);

    try ws.objectField("has_parent");
    try ws.write(w.has_parent);

    try ws.objectField("unreliable_pid");
    try ws.write(w.unreliable_pid);

    // same as in `context list`, but membershtip only
    try ws.objectField("contexts");
    try ws.beginArray();
    var node = self.mru_contexts.first;
    while (node) |n| : (node = n.next) {
        const context: *Context = @fieldParentPtr("mru_node", n);
        if (!attachedTo(w, context)) continue;
        try ws.beginObject();
        try ws.objectField("id");
        try ws.write(context.id);
        try ws.objectField("name");
        try ws.write(context.name);
        try ws.endObject();
    }
    try ws.endArray();

    try ws.endObject();
}

fn writeOutput(ws: *std.json.Stringify, o: *Output, focused: bool) !void {
    try ws.beginObject();
    try ws.objectField("id");
    try ws.write(o.id());
    try ws.objectField("name");
    try ws.write(o.name);
    try ws.objectField("make");
    try ws.write(o.make);
    try ws.objectField("model");
    try ws.write(o.model);
    try ws.objectField("description");
    try ws.write(o.description);
    try ws.objectField("x");
    try ws.write(o.x);
    try ws.objectField("y");
    try ws.write(o.y);
    try ws.objectField("width");
    try ws.write(o.width);
    try ws.objectField("height");
    try ws.write(o.height);
    try ws.objectField("focused");
    try ws.write(focused);
    try ws.objectField("presentation_mode");
    try ws.write(@tagName(o.applied_presentation));
    try ws.endObject();
}

fn attachedTo(w: *Window, context: *Context) bool {
    for (w.context_windows.items) |cw| {
        if (cw.context_output.context == context) return true;
    }
    // if no output is connected, windows can still be attached
    for (context.haven.items) |hw| {
        if (hw == w) return true;
    }
    return false;
}
