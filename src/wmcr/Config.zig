const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const log = std.log.scoped(.Config);

const XkbBinding = @import("XkbBinding.zig");
const PointerBinding = @import("PointerBinding.zig");
const NumberValue = @import("utils").NumberValue;
const Color = @import("utils").Color;
const globber = @import("utils").globber;
const layout = @import("layout.zig");

const Self = @This();

gpa: Allocator,

border_width: i32 = 2,
border_radius: i32 = 0,

border_color_focused: Color = .{ .r = 0x63, .g = 0xd1, .b = 0xf4 },
border_color_unfocused: Color = .{ .r = 0x00, .g = 0x00, .b = 0x00 },
border_color_captured: Color = .{ .r = 0xff, .g = 0x00, .b = 0x00 },
// TODO
//border_color_urgent: Color

capture_indicator: CaptureIndicator = .bar,
capture_indicator_color: Color = .{ .r = 0xff, .g = 0x00, .b = 0x00, .a = 0x66 },

label_mode: LabelMode = .transient,
label_timeout_ms: i32 = 1500,

label_font: []const u8,
label_font_color: Color = .{ .r = 0xff, .g = 0xff, .b = 0xff },
label_background_color: Color = .{ .r = 0x1a, .g = 0x1a, .b = 0x1a, .a = 0xe0 },
label_highlight_color: Color = .{ .r = 0x63, .g = 0xd1, .b = 0xf4, .a = 0xff },

repeat_rate: ?i32 = null,
repeat_delay: ?i32 = null,

modes: std.StringHashMapUnmanaged(*Mode),
rules: RuleLists = .initFill(.{}),

default_layout: layout.Layout = .stacktile,

// Global layout defaults
layouts: layout.Layouts = .{
    .stacktile = .{},
    .monocle = .{},
    .columns = .{},
    .scrolling = .{},
    .@"2x2" = .{},
},

cursor_theme: []const u8,
cursor_size: u32,

pub fn create(gpa: mem.Allocator, environ_map: *const std.process.Environ.Map) !*Self {
    const config = try gpa.create(Self);

    var modes: std.StringHashMapUnmanaged(*Mode) = .{};
    const normal_mode = try gpa.create(Mode);
    const locked_mode = try gpa.create(Mode);
    normal_mode.* = .{};
    locked_mode.* = .{};
    try modes.put(
        gpa,
        try gpa.dupe(u8, "normal"),
        normal_mode,
    );
    try modes.put(
        gpa,
        try gpa.dupe(u8, "locked"),
        locked_mode,
    );

    var cursor_size: u32 = 24;
    if (environ_map.get("XCURSOR_SIZE")) |value| {
        cursor_size = std.fmt.parseInt(u32, value, 10) catch 24;
    }

    config.* = .{
        .gpa = gpa,
        .modes = modes,
        .cursor_theme = try gpa.dupe(u8, environ_map.get("XCURSOR_THEME") orelse "default"),
        .cursor_size = cursor_size,
        .label_font = try gpa.dupe(u8, "monospace:size=13"),
    };
    return config;
}

pub fn setLayoutParam(self: *Self, name: []const u8, key: []const u8, value: []const u8) !void {
    const lay = std.meta.stringToEnum(layout.Layout, name) orelse return error.UnknownLayout;
    try self.layouts.setParam(lay, key, value);
}

pub fn setParam(self: *Self, key: []const u8, value: []const u8) !void {
    const fields = .{
        .{ "border-width", &self.border_width },
        .{ "border-radius", &self.border_radius },
    };
    inline for (fields) |entry| {
        if (std.mem.eql(u8, key, entry[0])) {
            try NumberValue.setNonNegativeIntFromString(entry[1], value);
            return;
        }
    }

    const color_fields = .{
        .{ "border-color-focused", &self.border_color_focused },
        .{ "border-color-unfocused", &self.border_color_unfocused },
        .{ "border-color-captured", &self.border_color_captured },
        .{ "capture-indicator-color", &self.capture_indicator_color },
        // TODO
        //.{ "border-color-urgent", &self.border_color_urgent },
    };
    inline for (color_fields) |entry| {
        if (std.mem.eql(u8, key, entry[0])) {
            entry[1].* = try Color.parse(value);
            return;
        }
    }

    if (std.mem.eql(u8, key, "label-mode")) {
        const colon = std.mem.indexOfScalar(u8, value, ':');
        const mode_str = if (colon) |i| value[0..i] else value;
        const sub = if (colon) |i| value[i + 1 ..] else null;
        self.label_mode = std.meta.stringToEnum(LabelMode, mode_str) orelse return error.InvalidValue;
        switch (self.label_mode) {
            .transient => {
                if (sub) |s| {
                    try NumberValue.setNonNegativeIntFromString(&self.label_timeout_ms, s);
                }
            },
            .modifier => {}, // TODO: parse modifier key sub-option
            .always, .never => {},
        }
        return;
    }

    if (std.mem.eql(u8, key, "capture-indicator")) {
        self.capture_indicator = std.meta.stringToEnum(CaptureIndicator, value) orelse
            return error.InvalidValue;
        return;
    }

    if (std.mem.eql(u8, key, "default-layout")) {
        self.default_layout = std.meta.stringToEnum(layout.Layout, value) orelse
            return error.UnknownLayout;
        return;
    }

    if (std.mem.eql(u8, key, "cursor-theme")) {
        const theme = try self.gpa.dupe(u8, value);
        self.gpa.free(self.cursor_theme);
        self.cursor_theme = theme;
        return;
    }

    if (std.mem.eql(u8, key, "label-font")) {
        const font = try self.gpa.dupe(u8, value);
        self.gpa.free(self.label_font);
        self.label_font = font;
        return;
    }

    if (std.mem.eql(u8, key, "label-font-color")) {
        self.label_font_color = try Color.parse(value);
        return;
    }

    if (std.mem.eql(u8, key, "label-background-color")) {
        self.label_background_color = try Color.parse(value);
        return;
    }

    if (std.mem.eql(u8, key, "label-highlight-color")) {
        self.label_highlight_color = try Color.parse(value);
        return;
    }

    if (std.mem.eql(u8, key, "cursor-size")) {
        var size: i32 = @min(self.cursor_size, std.math.maxInt(i32));
        try NumberValue.setNonNegativeIntFromString(&size, value);
        self.cursor_size = @intCast(size);
        return;
    }

    return error.UnknownConfigParam;
}

pub fn destroy(self: *Self) void {
    self.gpa.free(self.cursor_theme);
    self.gpa.free(self.label_font);

    for (&self.rules.values) |*list| list.deinit(self.gpa);

    var it = self.modes.iterator();
    while (it.next()) |entry| {
        self.gpa.free(entry.key_ptr.*);
        const mode = entry.value_ptr.*;
        var xkb_it = mode.xkb_bindings.valueIterator();
        while (xkb_it.next()) |b| b.*.destroy();
        mode.xkb_bindings.deinit(self.gpa);
        var ptr_it = mode.pointer_bindings.valueIterator();
        while (ptr_it.next()) |b| b.*.destroy();
        mode.pointer_bindings.deinit(self.gpa);
        self.gpa.destroy(mode);
    }
    self.modes.deinit(self.gpa);

    self.gpa.destroy(self);
}

pub const LabelMode = enum {
    modifier,
    transient,
    always,
    never,
};

pub const CaptureIndicator = enum {
    none,
    bar,
};

/// null matches any value (normalized from "*" glob)
pub const WindowRule = struct {
    app_id: ?[]const u8 = null,
    title: ?[]const u8 = null,
};

pub const RuleValue = struct {
    polarity: bool,
    args: ?[]const []const u8 = null,
};

pub const RuleListId = enum {
    float,
    tearing,
    workspace,
};

pub const RuleLists = std.enums.EnumArray(RuleListId, RuleList);

pub const RuleList = struct {
    map: Map = .{},

    const Map = std.ArrayHashMapUnmanaged(WindowRule, RuleValue, Context, true);

    pub fn put(self: *RuleList, gpa: Allocator, rule: WindowRule, value: RuleValue) !void {
        const stored_value = try dupeValue(gpa, value);
        errdefer freeValue(gpa, stored_value);

        if (self.map.fetchOrderedRemove(rule)) |kv| {
            freeValue(gpa, kv.value);

            try self.map.put(gpa, kv.key, stored_value);
        } else {
            const key: WindowRule = .{
                .app_id = if (rule.app_id) |s| try gpa.dupe(u8, s) else null,
                .title = if (rule.title) |s| try gpa.dupe(u8, s) else null,
            };
            errdefer {
                if (key.app_id) |s| gpa.free(s);
                if (key.title) |s| gpa.free(s);
            }

            try self.map.put(gpa, key, stored_value);
        }
    }

    pub fn remove(self: *RuleList, gpa: Allocator, rule: WindowRule) void {
        if (self.map.fetchOrderedRemove(rule)) |kv| {
            if (kv.key.app_id) |s| gpa.free(s);
            if (kv.key.title) |s| gpa.free(s);
            freeValue(gpa, kv.value);
        }
    }

    /// Match a window's app-id/title, last match wins
    pub fn match(self: RuleList, app_id: ?[]const u8, title: ?[]const u8) ?RuleValue {
        const keys = self.map.keys();
        const values = self.map.values();
        var i = keys.len;
        while (i > 0) : (i -= 1) {
            const r = keys[i - 1];
            const app_match = if (r.app_id) |p| globber.match(app_id orelse "", p) else true;
            const title_match = if (r.title) |p| globber.match(title orelse "", p) else true;
            if (app_match and title_match) return values[i - 1];
        }
        return null;
    }

    pub fn deinit(self: *RuleList, gpa: Allocator) void {
        for (self.map.keys(), self.map.values()) |r, value| {
            if (r.app_id) |s| gpa.free(s);
            if (r.title) |s| gpa.free(s);
            freeValue(gpa, value);
        }
        self.map.deinit(gpa);
    }

    fn dupeValue(gpa: Allocator, value: RuleValue) !RuleValue {
        const args = value.args orelse return value;

        const dupe = try gpa.alloc([]const u8, args.len);
        var count: usize = 0;
        errdefer {
            for (dupe[0..count]) |arg| gpa.free(arg);
            gpa.free(dupe);
        }

        for (args) |arg| {
            dupe[count] = try gpa.dupe(u8, arg);
            count += 1;
        }

        return .{
            .polarity = value.polarity,
            .args = dupe,
        };
    }

    fn freeValue(gpa: Allocator, value: RuleValue) void {
        if (value.args) |args| {
            for (args) |arg| gpa.free(arg);
            gpa.free(args);
        }
    }

    const Context = struct {
        pub fn hash(_: Context, rule: WindowRule) u32 {
            var h = std.hash.Wyhash.init(0);
            // 1 hashed for null to distinguish from ""
            // 0 hashed as separator
            h.update(if (rule.app_id) |s| s else &.{1});
            h.update(&.{0});
            h.update(if (rule.title) |s| s else &.{1});
            return @truncate(h.final());
        }

        pub fn eql(_: Context, a: WindowRule, b: WindowRule, _: usize) bool {
            return optEql(a.app_id, b.app_id) and optEql(a.title, b.title);
        }

        fn optEql(a: ?[]const u8, b: ?[]const u8) bool {
            if (a == null or b == null) return a == null and b == null;
            return mem.eql(u8, a.?, b.?);
        }
    };
};

pub const Mode = struct {
    xkb_bindings: std.HashMapUnmanaged(
        XkbBinding.Key,
        *XkbBinding,
        XkbBinding.HashContext,
        std.hash_map.default_max_load_percentage,
    ) = .{},

    pointer_bindings: std.HashMapUnmanaged(
        PointerBinding.Key,
        *PointerBinding,
        PointerBinding.HashContext,
        std.hash_map.default_max_load_percentage,
    ) = .{},
};
