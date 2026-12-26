const Keyboard = @This();

const std = @import("std");
const xkb = @import("xkbcommon");
const Key = @import("Surface.zig").Key;

context: *xkb.Context,
compose: ?*ComposeState,
state: ?*xkb.State = null,
text: [64]u8 = undefined,

const Keysym = xkb.Keysym;

/// zig-xkbcommon does not bind the compose half of the library.
const ComposeState = opaque {
    const Status = enum(c_int) { nothing, composing, composed, cancelled };
    const FeedResult = enum(c_int) { ignored, accepted };
    const Table = opaque {};

    extern fn xkb_compose_table_new_from_locale(context: *xkb.Context, locale: [*:0]const u8, flags: c_int) ?*Table;
    extern fn xkb_compose_table_unref(table: *Table) void;
    extern fn xkb_compose_state_new(table: *Table, flags: c_int) ?*ComposeState;
    extern fn xkb_compose_state_unref(state: *ComposeState) void;
    extern fn xkb_compose_state_feed(state: *ComposeState, keysym: Keysym) FeedResult;
    extern fn xkb_compose_state_reset(state: *ComposeState) void;
    extern fn xkb_compose_state_get_status(state: *ComposeState) Status;
    extern fn xkb_compose_state_get_utf8(state: *ComposeState, buffer: [*]u8, size: usize) c_int;

    fn new(context: *xkb.Context, locale: [*:0]const u8) ?*ComposeState {
        const table = xkb_compose_table_new_from_locale(context, locale, 0) orelse return null;
        defer xkb_compose_table_unref(table);
        return xkb_compose_state_new(table, 0);
    }
};

pub fn init(environ: *const std.process.Environ.Map) !Keyboard {
    const context = xkb.Context.new(.no_flags) orelse return error.XkbFailed;
    var buffer: [128]u8 = undefined;
    const locale = std.fmt.bufPrintSentinel(&buffer, "{s}", .{localeName(environ)}, 0) catch "C";
    return .{ .context = context, .compose = ComposeState.new(context, locale) orelse ComposeState.new(context, "C") };
}

pub fn deinit(self: *Keyboard) void {
    if (self.state) |state| state.unref();
    if (self.compose) |compose| compose.xkb_compose_state_unref();
    self.context.unref();
}

fn localeName(environ: *const std.process.Environ.Map) []const u8 {
    for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        if (environ.get(name)) |locale| if (locale.len > 0) return locale;
    }
    return "C";
}

pub fn setKeymap(self: *Keyboard, source: []const u8) !void {
    const keymap = xkb.Keymap.newFromBuffer(self.context, source.ptr, source.len, .text_v1, .no_flags) orelse return error.InvalidKeymap;
    defer keymap.unref();
    try self.useKeymap(keymap);
}

fn useKeymap(self: *Keyboard, keymap: *xkb.Keymap) !void {
    const state = xkb.State.new(keymap) orelse return error.XkbFailed;
    if (self.state) |old| old.unref();
    self.state = state;
}

pub fn setModifiers(self: *Keyboard, depressed: u32, latched: u32, locked: u32, group: u32) void {
    if (self.state) |state| _ = state.updateMask(depressed, latched, locked, 0, 0, group);
}

/// Forgets a dead key that waits for its letter.
pub fn reset(self: *Keyboard) void {
    if (self.compose) |compose| compose.xkb_compose_state_reset();
}

/// `code` is an evdev key code, as Wayland sends it.
pub fn repeats(self: *const Keyboard, code: u32) bool {
    const state = self.state orelse return false;
    return state.getKeymap().keyRepeats(code + 8) != 0;
}

/// What a key press means. Its text stays valid until the next key that has a meaning.
pub fn press(self: *Keyboard, code: u32) ?Key {
    const state = self.state orelse return null;
    const symbol = state.keyGetOneSym(code + 8);
    const shift = isActive(state, "Shift");

    if (self.compose) |compose| {
        const accepted = compose.xkb_compose_state_feed(symbol) == .accepted;
        // An ignored key, such as a modifier, leaves the status of the key before.
        if (accepted) switch (compose.xkb_compose_state_get_status()) {
            .nothing => {},
            .composing, .cancelled => return null,
            .composed => {
                const len = compose.xkb_compose_state_get_utf8(&self.text, self.text.len);
                return self.textKey(len, shift);
            },
        };
    }

    const control = isActive(state, "Control");
    if (named(symbol, control)) |name| return .{ .name = name, .shift = shift };
    if (control or isActive(state, "Mod1") or isActive(state, "Mod4")) return null;

    var buffer: [self.text.len]u8 = undefined;
    const len = state.keyGetUtf8(code + 8, &buffer);
    if (len == 0 or std.ascii.isControl(buffer[0])) return null;
    self.text = buffer;
    return self.textKey(@intCast(len), shift);
}

fn textKey(self: *const Keyboard, len: c_int, shift: bool) ?Key {
    if (len <= 0 or len >= self.text.len) return null;
    return .{ .name = .{ .text = self.text[0..@intCast(len)] }, .shift = shift };
}

fn isActive(state: *xkb.State, modifier: [*:0]const u8) bool {
    return state.modNameIsActive(modifier, @fromBackingInt(xkb.State.Component.mods_effective)) > 0;
}

fn named(symbol: Keysym, control: bool) ?Key.Name {
    return switch (@backingInt(symbol)) {
        Keysym.Escape => .escape,
        Keysym.Return, Keysym.KP_Enter, Keysym.ISO_Enter => .enter,
        Keysym.Up, Keysym.KP_Up => .up,
        Keysym.Down, Keysym.KP_Down => .down,
        Keysym.Left, Keysym.KP_Left => .left,
        Keysym.Right, Keysym.KP_Right => .right,
        Keysym.Home, Keysym.KP_Home => .home,
        Keysym.End, Keysym.KP_End => .end,
        Keysym.Page_Up, Keysym.KP_Page_Up => .page_up,
        Keysym.Page_Down, Keysym.KP_Page_Down => .page_down,
        Keysym.Tab, Keysym.ISO_Left_Tab, Keysym.KP_Tab => .tab,
        Keysym.Delete, Keysym.KP_Delete => .delete,
        Keysym.BackSpace => if (control) .delete_word else .backspace,
        Keysym.w, Keysym.W => if (control) .delete_word else null,
        else => null,
    };
}

const testing = std.testing;

const Typist = struct {
    environ: std.process.Environ.Map,
    keyboard: Keyboard,

    fn init(self: *Typist, variant: ?[*:0]const u8) !void {
        self.environ = .init(testing.allocator);
        try self.environ.put("LANG", "en_US.UTF-8");
        self.keyboard = try .init(&self.environ);
        const names: xkb.RuleNames = .{ .rules = null, .model = null, .layout = "us", .variant = variant, .options = null };
        const keymap = xkb.Keymap.newFromNames(self.keyboard.context, &names, .no_flags) orelse return error.SkipZigTest;
        defer keymap.unref();
        try self.keyboard.useKeymap(keymap);
    }

    fn deinit(self: *Typist) void {
        self.keyboard.deinit();
        self.environ.deinit();
    }

    fn holding(self: *Typist, modifier: u32, code: u32) ?Key {
        const state = self.keyboard.state.?;
        _ = state.updateKey(modifier + 8, .down);
        defer _ = state.updateKey(modifier + 8, .up);
        return self.keyboard.press(code);
    }
};

const codes = struct {
    const escape = 1;
    const backspace = 14;
    const tab = 15;
    const q = 16;
    const w = 17;
    const enter = 28;
    const control = 29;
    const a = 30;
    const shift = 42;
    const comma = 51;
    const space = 57;
    const left_alt = 56;
    const keypad_enter = 96;
    const right_alt = 100;
};

test "a dead key and a letter make one accented letter" {
    var typist: Typist = undefined;
    try typist.init("dvorak-alt-intl");
    defer typist.deinit();
    try testing.expectEqual(null, typist.holding(codes.right_alt, codes.q));
    try testing.expectEqualStrings("á", typist.keyboard.press(codes.a).?.name.text);
    try testing.expectEqualStrings("a", typist.keyboard.press(codes.a).?.name.text);
    try testing.expectEqual(null, typist.holding(codes.right_alt, codes.q));
    try testing.expectEqualStrings("'", typist.keyboard.press(codes.space).?.name.text);
}

test "a modifier does not repeat an accented letter" {
    var typist: Typist = undefined;
    try typist.init("dvorak-alt-intl");
    defer typist.deinit();
    _ = typist.holding(codes.right_alt, codes.q);
    try testing.expectEqualStrings("á", typist.keyboard.press(codes.a).?.name.text);
    try testing.expectEqual(null, typist.keyboard.press(codes.shift));
    try testing.expectEqual(null, typist.holding(codes.right_alt, codes.q));
    try testing.expectEqual(null, typist.keyboard.press(codes.shift));
    try testing.expectEqualStrings("á", typist.keyboard.press(codes.a).?.name.text);
}

test "a dead key is forgotten after a reset or a key that does not fit" {
    var typist: Typist = undefined;
    try typist.init("dvorak-alt-intl");
    defer typist.deinit();
    _ = typist.holding(codes.right_alt, codes.q);
    typist.keyboard.reset();
    try testing.expectEqualStrings("a", typist.keyboard.press(codes.a).?.name.text);
    _ = typist.holding(codes.right_alt, codes.q);
    try testing.expectEqual(null, typist.keyboard.press(codes.escape));
    try testing.expectEqual(.escape, std.meta.activeTag(typist.keyboard.press(codes.escape).?.name));
}

test "names the keys that edit and move, with shift" {
    var typist: Typist = undefined;
    try typist.init(null);
    defer typist.deinit();
    try testing.expectEqual(Key{ .name = .enter }, typist.keyboard.press(codes.enter).?);
    try testing.expectEqual(Key{ .name = .enter }, typist.keyboard.press(codes.keypad_enter).?);
    try testing.expectEqual(Key{ .name = .enter, .shift = true }, typist.holding(codes.shift, codes.enter).?);
    try testing.expectEqual(Key{ .name = .tab, .shift = true }, typist.holding(codes.shift, codes.tab).?);
    try testing.expectEqual(Key{ .name = .backspace }, typist.keyboard.press(codes.backspace).?);
    try testing.expectEqual(Key{ .name = .delete_word }, typist.holding(codes.control, codes.backspace).?);
    try testing.expectEqual(Key{ .name = .delete_word }, typist.holding(codes.control, codes.w).?);
    try testing.expectEqualStrings("A", typist.holding(codes.shift, codes.a).?.name.text);
}

test "shortcuts and modifiers type nothing" {
    var typist: Typist = undefined;
    try typist.init(null);
    defer typist.deinit();
    try testing.expectEqual(null, typist.holding(codes.control, codes.a));
    try testing.expectEqual(null, typist.holding(codes.left_alt, codes.a));
    try testing.expectEqual(null, typist.keyboard.press(codes.shift));
    try testing.expect(typist.keyboard.repeats(codes.a) and !typist.keyboard.repeats(codes.shift));
}
