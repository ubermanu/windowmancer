const ResumeScreen = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const oom = @import("utils").oom;
const Rect = @import("utils").Rect;
const Canvas = @import("Canvas.zig");
const Surface = @import("Surface.zig");
const List = @import("List.zig");
const TextField = @import("TextField.zig");
const layout_map = @import("layout_map.zig");
const text = @import("text.zig");
const theme = @import("theme.zig");
const types = @import("types.zig");

pub const Source = struct {
    context: *anyopaque,
    /// Newest first. Stays valid until `refresh`, like the messages.
    conversations: *const fn (context: *anyopaque) []const types.Conversation,
    find: *const fn (context: *anyopaque, arena: Allocator, query: []const u8) Allocator.Error![]const types.Match,
    /// Oldest first.
    messages: *const fn (context: *anyopaque, session_id: []const u8) []const types.Message,
    loading: *const fn (context: *anyopaque) bool,
    refresh: *const fn (context: *anyopaque) void,
    /// Null means one Claude window.
    layout: *const fn (context: *anyopaque, arena: Allocator, conversation: types.Conversation) ?types.Layout,
};

const Kind = enum { with_windows, conversation_only, go_to };
const Button = theme.Button(Kind);

const Frame = struct {
    list: Rect,
    rows: []const List.Row = &.{},
    map: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    buttons: []const Button = &.{},
    gone: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    messages: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
};

source: Source,
look: theme.Look,
shades: theme.Shades,
/// Valid until `deinit` or the next refresh of the source.
outcome: types.Outcome = .cancelled,

field: TextField = .{},
list: List = .{},
matches: []const types.Match = &.{},
at: usize = 0,
/// Session that `layout` and `messages` belong to.
loaded: ?[]const u8 = null,
layout: types.Layout = .claude_only,
messages: []const types.Message = &.{},
/// The message that must be visible.
focus: usize = 0,
frame: Frame = .{ .list = .{ .x = 0, .y = 0, .width = 0, .height = 0 } },

matches_arena: std.heap.ArenaAllocator,
layout_arena: std.heap.ArenaAllocator,
frame_arena: std.heap.ArenaAllocator,

pub fn init(gpa: Allocator, source: Source, look: theme.Look) ResumeScreen {
    var self: ResumeScreen = .{
        .source = source,
        .look = look,
        .shades = .init(look.accent),
        .matches_arena = .init(gpa),
        .layout_arena = .init(gpa),
        .frame_arena = .init(gpa),
    };
    self.search();
    return self;
}

pub fn deinit(self: *ResumeScreen) void {
    self.matches_arena.deinit();
    self.layout_arena.deinit();
    self.frame_arena.deinit();
}

pub fn key(self: *ResumeScreen, pressed: Surface.Key) Surface.Next {
    // A key held for one screen must not answer the next one.
    if (pressed.repeat and (pressed.name == .enter or pressed.name == .escape)) return .nothing;
    switch (pressed.name) {
        .escape => {
            if (self.field.value().len == 0) return .close;
            self.field.clear();
            self.search();
            return .redraw;
        },
        .enter => {
            const kinds = self.choices();
            if (kinds.len == 0) return .nothing;
            return self.perform(if (pressed.shift) kinds[kinds.len - 1] else kinds[0]);
        },
        .up => return self.select(self.at -| 1),
        .down => return self.select(self.at + 1),
        .page_up => return self.select(self.at -| self.page()),
        .page_down => return self.select(self.at + self.page()),
        else => switch (self.field.key(pressed.name)) {
            .none => return .nothing,
            .cursor => return .redraw,
            .text => {
                self.search();
                return .redraw;
            },
        },
    }
}

pub fn click(self: *ResumeScreen, x: i32, y: i32) Surface.Next {
    for (self.frame.buttons) |button| if (theme.contains(button.box, x, y)) return self.perform(button.kind);
    return self.select(List.at(self.frame.rows, self.frame.list, x, y) orelse return .nothing);
}

pub fn scroll(self: *ResumeScreen, _: i32, _: i32, amount: i32) Surface.Next {
    return if (self.list.scroll(amount)) .redraw else .nothing;
}

pub fn woken(self: *ResumeScreen) Surface.Next {
    self.matches = &.{};
    self.messages = &.{};
    self.source.refresh(self.source.context);
    const before = self.at;
    self.find();
    self.stay(before);
    self.load();
    if (self.at != before) self.list.reveal = true;
    if (self.loaded) |session_id| self.messages = self.source.messages(self.source.context, session_id);
    self.aim();
    return .redraw;
}

fn search(self: *ResumeScreen) void {
    self.find();
    self.stay(0);
    self.list.reveal = true;
    self.load();
}

fn find(self: *ResumeScreen) void {
    self.frame.rows = &.{};
    self.frame.buttons = &.{};
    _ = self.matches_arena.reset(.retain_capacity);
    self.matches = self.results(self.matches_arena.allocator()) catch oom();
}

/// Stays on the loaded conversation, or takes `fallback` when it is not in the results.
fn stay(self: *ResumeScreen, fallback: usize) void {
    self.at = for (self.matches, 0..) |match, i| {
        if (self.loaded != null and std.mem.eql(u8, match.conversation.session_id, self.loaded.?)) break i;
    } else @min(fallback, self.matches.len -| 1);
}

fn results(self: *const ResumeScreen, arena: Allocator) Allocator.Error![]const types.Match {
    const query = self.field.query();
    if (query.len > 0) return self.source.find(self.source.context, arena, query);
    const all = self.source.conversations(self.source.context);
    const matches = try arena.alloc(types.Match, all.len);
    for (matches, all) |*match, conversation| match.* = .{ .conversation = conversation };
    return matches;
}

fn select(self: *ResumeScreen, wanted: usize) Surface.Next {
    if (self.matches.len == 0) return .nothing;
    self.at = @min(wanted, self.matches.len - 1);
    self.list.reveal = true;
    self.load();
    return .redraw;
}

fn page(self: *const ResumeScreen) usize {
    return @max(1, self.frame.rows.len -| 1);
}

fn load(self: *ResumeScreen) void {
    defer self.aim();
    const conversation = self.current() orelse return;
    if (self.loaded) |session_id| if (std.mem.eql(u8, session_id, conversation.session_id)) return;
    _ = self.layout_arena.reset(.retain_capacity);
    const arena = self.layout_arena.allocator();
    self.loaded = arena.dupe(u8, conversation.session_id) catch oom();
    self.layout = self.source.layout(self.source.context, arena, conversation) orelse .claude_only;
    self.messages = self.source.messages(self.source.context, conversation.session_id);
    self.frame.buttons = &.{};
}

fn aim(self: *ResumeScreen) void {
    self.focus = for (self.messages, 0..) |message, i| {
        if (text.find(message.text, self.field.query()) != null) break i;
    } else self.messages.len -| 1;
}

fn current(self: *const ResumeScreen) ?types.Conversation {
    return if (self.matches.len == 0) null else self.matches[self.at].conversation;
}

/// Enter takes the first one, Shift+Enter the last one.
fn choices(self: *const ResumeScreen) []const Kind {
    const conversation = self.current() orelse return &.{};
    if (conversation.open_pid != null) return &.{.go_to};
    return if (self.layout.windowCount() > 1) &.{ .with_windows, .conversation_only } else &.{.with_windows};
}

fn perform(self: *ResumeScreen, kind: Kind) Surface.Next {
    const conversation = self.current().?;
    self.outcome = switch (kind) {
        .go_to => .{ .go_to = conversation },
        .with_windows => .{ .@"resume" = .{ .conversation = conversation, .layout = self.layout } },
        .conversation_only => .{ .@"resume" = .{ .conversation = conversation, .layout = .claude_only } },
    };
    return .close;
}

const left_width = 540;
const column_gap = 52;
const row_padding = 18;
const row_line = 22;
const gap = 24;
const button_gap = 8;
const button_padding = 16;
const least_button_width = 254;
const message_line = 28;
const message_lines = 8;
const message_gap = 18;
const bubble_padding_x = 18;
const bubble_padding_y = 12;

pub fn draw(self: *ResumeScreen, canvas: anytype) void {
    self.render(canvas) catch oom();
}

fn render(self: *ResumeScreen, canvas: anytype) Allocator.Error!void {
    _ = self.frame_arena.reset(.retain_capacity);
    const arena = self.frame_arena.allocator();
    self.frame = try self.place(canvas, arena);

    theme.drawPanel(canvas);
    const left = theme.halves(canvas.width, canvas.height, left_width, column_gap).left;
    self.field.draw(canvas, .{ .x = left.x, .y = left.y, .width = left.width, .height = theme.field_height }, "Search workspaces", self.shades.line);

    const conversation = self.current() orelse return self.drawEmpty(canvas);
    canvas.clip(self.frame.list);
    for (self.frame.rows) |row| try self.drawRow(canvas, arena, row);
    canvas.unclip();

    try layout_map.draw(canvas, arena, self.layout, self.frame.map, .small, self.look);
    for (self.frame.buttons) |button| button.draw(canvas, self.shades, button_padding);
    if (!conversation.folder_exists) _ = theme.write(canvas, self.frame.gone, try self.goneText(arena, conversation), gone_options);
    try self.drawMessages(canvas, arena);
}

fn drawEmpty(self: *const ResumeScreen, canvas: anytype) void {
    const loading = self.source.loading(self.source.context);
    _ = theme.write(canvas, self.frame.list, if (loading) "Reading your conversations…" else "No workspace matches", .{
        .style = .{ .size = 20, .color = if (loading) theme.placeholder else theme.white },
        .line_height = 28,
    });
}

const gone_options: Canvas.TextOptions = .{
    .style = .{ .size = 20, .color = theme.problem },
    .line_height = message_line,
    .max_lines = 2,
};

fn goneText(self: *const ResumeScreen, arena: Allocator, conversation: types.Conversation) Allocator.Error![]const u8 {
    return arena.print("{s} no longer exists", .{try self.folderText(arena, conversation)});
}

fn folderText(self: *const ResumeScreen, arena: Allocator, conversation: types.Conversation) Allocator.Error![]const u8 {
    return text.clean(arena, try self.look.short(arena, conversation.folder, self.look.home));
}

fn place(self: *ResumeScreen, canvas: anytype, arena: Allocator) Allocator.Error!Frame {
    const halves = theme.halves(canvas.width, canvas.height, left_width, column_gap);
    const top = theme.field_height + theme.field_gap;
    const left = halves.left;
    const right = halves.right;
    var frame: Frame = .{ .list = .{ .x = left.x, .y = left.y + top, .width = left.width, .height = @max(0, left.height - top) } };
    const conversation = self.current() orelse return frame;

    const rows: Rows(@TypeOf(canvas)) = .{
        .count = self.matches.len,
        .titles = try arena.alloc(?i32, self.matches.len),
        .screen = self,
        .canvas = canvas,
        .arena = arena,
        .width = @max(1, left.width - 2 * row_padding),
    };
    @memset(rows.titles, null);
    frame.rows = try self.list.place(arena, frame.list, self.at, rows);

    const map_width = @max(0, @min(right.width - gap - least_button_width, @divFloor(right.width * 400, 678), 640));
    frame.map = .{ .x = right.x, .y = right.y, .width = map_width, .height = @divFloor(map_width * 226, 400) };

    const x = right.x + map_width + gap;
    const kinds = self.choices();
    const buttons = try arena.alloc(Button, kinds.len);
    var y = right.y;
    for (buttons, kinds, 0..) |*button, kind, i| {
        button.* = .{ .kind = kind, .primary = i == 0, .label = try self.label(arena, kind) };
        button.box = .{ .x = x, .y = y, .width = @max(0, right.x + right.width - x), .height = 0 };
        button.box.height = button.height(canvas, self.shades, button_padding, 48);
        y += button.box.height + button_gap;
    }
    frame.buttons = buttons;

    var below = @max(right.y + frame.map.height, y - button_gap) + gap;
    if (!conversation.folder_exists) {
        const height = canvas.measure(@max(1, right.width), try self.goneText(arena, conversation), gone_options).height;
        frame.gone = .{ .x = right.x, .y = below, .width = right.width, .height = height };
        below += height + gap;
    }
    frame.messages = .{ .x = right.x, .y = below, .width = right.width, .height = @max(0, right.y + right.height - below) };
    return frame;
}

fn label(self: *const ResumeScreen, arena: Allocator, kind: Kind) Allocator.Error![]const u8 {
    switch (kind) {
        .go_to => return "Go to it",
        .conversation_only => return "Conversation only",
        .with_windows => {},
    }
    if (!self.current().?.folder_exists) return "Create the folder again and resume";
    const count = self.layout.windowCount();
    return if (count > 1) arena.print("Resume with {d} windows", .{count}) else "Resume";
}

fn titleOf(self: *const ResumeScreen, arena: Allocator, index: usize) Allocator.Error!text.Excerpt {
    const title = try text.clean(arena, self.matches[index].conversation.title);
    if (title.len == 0) return .{ .text = "Untitled" };
    const query = self.field.query();
    const at = text.find(title, query) orelse return .{ .text = title };
    return .{ .text = title, .hit = .{ .start = at, .end = at + query.len } };
}

const title_options: Canvas.TextOptions = .{
    .style = .{ .size = 18, .bold = true, .color = theme.white },
    .line_height = row_line,
    .max_lines = 2,
};

fn Rows(comptime CanvasPointer: type) type {
    return struct {
        count: usize,
        /// Heights measured so far.
        titles: []?i32,
        screen: *const ResumeScreen,
        canvas: CanvasPointer,
        arena: Allocator,
        width: i32,

        pub fn height(self: @This(), index: usize) i32 {
            const title = self.titles[index] orelse blk: {
                const words = self.screen.titleOf(self.arena, index) catch oom();
                break :blk self.canvas.measure(self.width, words.text, title_options).height;
            };
            self.titles[index] = title;
            return 10 + title + 2 + row_line + 10;
        }
    };
}

fn drawRow(self: *const ResumeScreen, canvas: anytype, arena: Allocator, row: List.Row) Allocator.Error!void {
    const match = self.matches[row.index];
    const selected = row.index == self.at;
    if (selected) theme.fill(canvas, row.box, theme.list_radius, self.shades.fill);
    const color = if (selected) self.shades.ink else theme.white;
    const sub = if (selected) self.shades.ink else theme.quiet;

    const room = theme.inset(row.box, row_padding, 10);
    const title = try self.titleOf(arena, row.index);
    var title_style = title_options;
    title_style.style.color = color;
    title_style.highlight = self.highlight(title, selected);
    _ = theme.write(canvas, .{ .x = room.x, .y = room.y, .width = room.width, .height = room.height - row_line - 2 }, title.text, title_style);

    const is_open = match.conversation.open_pid != null;
    const when = if (is_open) "open now" else try self.look.clock.dayAndTime(arena, match.conversation.last_used);
    const when_options: Canvas.TextOptions = .{
        .style = .{ .size = 17, .color = if (is_open and !selected) self.shades.line else sub },
        .line_height = row_line,
        .alignment = .right,
    };
    var line: Rect = .{ .x = room.x, .y = room.y + room.height - row_line, .width = room.width, .height = row_line };
    _ = theme.write(canvas, line, when, when_options);
    line.width -= theme.naturalWidth(canvas, when, when_options) + 12;

    const below: text.Excerpt = if (match.said) |said|
        try text.excerpt(arena, said, self.field.query(), 4)
    else
        .{ .text = try self.folderText(arena, match.conversation) };
    _ = theme.write(canvas, line, below.text, .{
        .style = .{ .size = 17, .color = sub },
        .line_height = row_line,
        .highlight = self.highlight(below, selected),
    });
}

fn highlight(self: *const ResumeScreen, words: text.Excerpt, selected: bool) ?Canvas.Highlight {
    const hit = words.hit orelse return null;
    return .{
        .start = hit.start,
        .end = hit.end,
        .color = if (selected) self.shades.fill else self.shades.ink,
        .background = if (selected) self.shades.ink else self.shades.fill,
    };
}

const Bubble = struct {
    words: text.Excerpt,
    size: Canvas.Size,
    /// The width it was wrapped in.
    widest: i32,
    lines: u16,
    mine: bool,

    fn padding(self: Bubble) i32 {
        return if (self.mine) bubble_padding_y else 0;
    }

    fn height(self: Bubble) i32 {
        return self.size.height + 2 * self.padding();
    }
};

fn drawMessages(self: *const ResumeScreen, canvas: anytype, arena: Allocator) Allocator.Error!void {
    const area = self.frame.messages;
    var y = area.y;
    for (try self.bubbles(canvas, arena, area)) |bubble| {
        const taken = bubble.size;
        const x = if (bubble.mine) area.x + area.width - taken.width - bubble_padding_x else area.x;
        if (bubble.mine) theme.fill(canvas, .{
            .x = x - bubble_padding_x,
            .y = y,
            .width = taken.width + 2 * bubble_padding_x,
            .height = bubble.height(),
        }, 28, theme.raised);
        var options = messageOptions(bubble.lines);
        options.highlight = self.highlight(bubble.words, false);
        _ = theme.write(canvas, .{ .x = x, .y = y + bubble.padding(), .width = bubble.widest, .height = taken.height }, bubble.words.text, options);
        y += bubble.height() + message_gap;
    }
}

fn messageOptions(lines: u16) Canvas.TextOptions {
    return .{ .style = .{ .size = 20, .color = theme.white }, .line_height = message_line, .max_lines = lines };
}

/// The focused message, the one before it, then as many as fit after and before.
fn bubbles(self: *const ResumeScreen, canvas: anytype, arena: Allocator, area: Rect) Allocator.Error![]const Bubble {
    var shown: std.ArrayList(Bubble) = .empty;
    var room = area.height;
    if (self.messages.len == 0 or !try self.addBubble(canvas, arena, area.width, &room, &shown, self.focus)) return &.{};

    var first = self.focus;
    if (first > 0 and try self.addBubble(canvas, arena, area.width, &room, &shown, first - 1)) first -= 1;
    for (self.focus + 1..self.messages.len) |index| {
        if (!try self.addBubble(canvas, arena, area.width, &room, &shown, index)) break;
    }
    while (first > 0 and try self.addBubble(canvas, arena, area.width, &room, &shown, first - 1)) first -= 1;
    return shown.items;
}

/// False when there is no room left for it.
fn addBubble(self: *const ResumeScreen, canvas: anytype, arena: Allocator, width: i32, room: *i32, shown: *std.ArrayList(Bubble), index: usize) Allocator.Error!bool {
    const lines_room = if (index == self.focus) room.* else std.math.maxInt(i32);
    const made = try self.makeBubble(canvas, arena, width, lines_room, index) orelse return true;
    if (made.height() > room.*) return false;
    try shown.insert(arena, if (index < self.focus) 0 else shown.items.len, made);
    room.* -= made.height() + message_gap;
    return true;
}

/// Null when the message has nothing to show.
fn makeBubble(self: *const ResumeScreen, canvas: anytype, arena: Allocator, width: i32, room: i32, index: usize) Allocator.Error!?Bubble {
    const message = self.messages[index];
    const words = try text.excerpt(arena, message.text, self.field.query(), 20);
    if (words.text.len == 0) return null;
    var made: Bubble = .{ .words = words, .size = undefined, .widest = undefined, .lines = undefined, .mine = message.from == .user };
    made.lines = @intCast(std.math.clamp(@divFloor(room - 2 * made.padding(), message_line), 1, message_lines));
    made.widest = @max(1, if (made.mine) @divFloor(width * 80, 100) - 2 * bubble_padding_x else @divFloor(width * 92, 100));
    made.size = canvas.measure(made.widest, words.text, messageOptions(made.lines));
    return made;
}

const testing = std.testing;
const FakeCanvas = @import("FakeCanvas.zig");
const fakes = @import("fakes.zig");
const repeat = fakes.repeat;

const Fake = struct {
    conversations: []const types.Conversation = &sample,
    messages: []const types.Message = &talk,
    layout: ?types.Layout = pair,
    loading: bool = false,
    loads: usize = 0,
    refreshed: ?[]const types.Conversation = null,

    const day = std.time.s_per_day;
    const sample = [_]types.Conversation{
        .{ .session_id = "limits", .title = "Add rate limits", .folder = "/home/ada/Code/api", .folder_exists = true, .last_used = fakes.now, .open_pid = 7 },
        .{ .session_id = "feed", .title = "Fix the feed parser", .folder = "/home/ada/Code/blog", .folder_exists = true, .last_used = fakes.now - day },
        .{ .session_id = "site", .title = "Move the old site", .folder = "/home/ada/Code/old-site", .folder_exists = false, .last_used = fakes.now - 20 * day },
    };
    const talk = [_]types.Message{
        .{ .from = .user, .text = "The parser stops at the first entry with no date." },
        .{ .from = .claude, .text = "Fixed.\n14 tests pass." },
        .{ .from = .user, .text = "Leave the push for tomorrow." },
        .{ .from = .claude, .text = "Nothing is pushed." },
    };
    const window: types.Tile = .{ .command = .{ .run = "claude" } };
    const pair: types.Layout = .{ .columns = &.{ .{ .tiles = &.{window} }, .{ .tiles = &.{.{ .command = .{ .open = "https://ziglang.org" } }} } } };

    fn screen(self: *Fake) ResumeScreen {
        return .init(testing.allocator, .{
            .context = self,
            .conversations = conversations_,
            .find = find_,
            .messages = messages_,
            .loading = loading_,
            .refresh = refresh_,
            .layout = layout_,
        }, fakes.look);
    }

    fn from(context: *anyopaque) *Fake {
        return @ptrCast(@alignCast(context));
    }

    fn conversations_(context: *anyopaque) []const types.Conversation {
        return from(context).conversations;
    }

    fn find_(context: *anyopaque, arena: Allocator, query: []const u8) Allocator.Error![]const types.Match {
        const self = from(context);
        const said = for (self.messages) |message| {
            if (text.find(message.text, query) != null) break message.text;
        } else null;
        var out: std.ArrayList(types.Match) = .empty;
        for (self.conversations) |conversation| {
            const titled = text.find(conversation.title, query) != null;
            const talked = std.mem.eql(u8, conversation.session_id, "feed") and said != null;
            if (titled or talked) try out.append(arena, .{ .conversation = conversation, .said = if (titled) null else said });
        }
        return out.items;
    }

    fn messages_(context: *anyopaque, _: []const u8) []const types.Message {
        return from(context).messages;
    }

    fn loading_(context: *anyopaque) bool {
        return from(context).loading;
    }

    fn refresh_(context: *anyopaque) void {
        const self = from(context);
        self.conversations = self.refreshed orelse self.conversations;
    }

    fn layout_(context: *anyopaque, _: Allocator, _: types.Conversation) ?types.Layout {
        const self = from(context);
        self.loads += 1;
        return self.layout;
    }
};

fn press(screen: *ResumeScreen, name: Surface.Key.Name) Surface.Next {
    return screen.key(.{ .name = name });
}

fn clickOn(screen: *ResumeScreen, canvas: FakeCanvas, words: []const u8) Surface.Next {
    const box = canvas.find(words).?.box;
    return screen.click(box.x + 1, box.y + 1);
}

fn currentId(screen: ResumeScreen) []const u8 {
    return screen.current().?.session_id;
}

test "the real canvas compiles" {
    _ = &struct {
        fn draw(screen: *ResumeScreen, canvas: *Canvas) void {
            screen.draw(canvas);
        }
    }.draw;
}

test "a conversation shows its row, windows, actions and messages" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    _ = press(&screen, .down);
    screen.draw(&canvas);
    for ([_][]const u8{
        "Search workspaces", "Add rate limits",       "open now",          "~/Code/blog",           "yesterday 12:00",    "6 Dec",
        "ziglang.org",       "Resume with 2 windows", "Conversation only", "Fixed. 14 tests pass.", "Nothing is pushed.",
    }) |words| try canvas.expectText(words);
    try testing.expectEqual(Rect{ .x = 677, .y = 61, .width = 400, .height = 226 }, screen.frame.map);
}

test "enter resumes with the windows and shift+enter with the conversation only" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    _ = press(&screen, .down);
    try testing.expectEqual(.close, press(&screen, .enter));
    try testing.expectEqualStrings("feed", screen.outcome.@"resume".conversation.session_id);
    try testing.expectEqual(2, screen.outcome.@"resume".layout.windowCount());
    try testing.expectEqual(.close, screen.key(.{ .name = .enter, .shift = true }));
    try testing.expectEqual(1, screen.outcome.@"resume".layout.windowCount());
}

test "a conversation without a layout has one action" {
    var fake: Fake = .{ .layout = null };
    var screen = fake.screen();
    defer screen.deinit();
    _ = press(&screen, .down);
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    screen.draw(&canvas);
    try canvas.expectText("Resume");
    try canvas.expectNoText("Conversation only");
    try testing.expectEqual(.close, press(&screen, .enter));
    try testing.expectEqual(1, screen.outcome.@"resume".layout.windowCount());
}

test "an open conversation is gone to, whatever the shift key" {
    for ([_]bool{ false, true }) |shift| {
        var fake: Fake = .{};
        var screen = fake.screen();
        defer screen.deinit();
        var canvas: FakeCanvas = .init(1440, 810);
        defer canvas.deinit();
        screen.draw(&canvas);
        try canvas.expectText("Go to it");
        try testing.expectEqual(1, screen.frame.buttons.len);
        try testing.expectEqual(.close, screen.key(.{ .name = .enter, .shift = shift }));
        try testing.expectEqual(7, screen.outcome.go_to.open_pid.?);
    }
}

test "a conversation whose folder is gone offers to create it" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    _ = press(&screen, .page_down);
    _ = press(&screen, .down);
    _ = press(&screen, .down);
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    screen.draw(&canvas);
    try canvas.expectText("~/Code/old-site no longer exists");
    try canvas.expectText("Create the folder again and resume");
    try testing.expectEqual(.close, press(&screen, .enter));
    try testing.expect(!screen.outcome.@"resume".conversation.folder_exists);
}

test "arrows stop at the ends and a layout loads once per move" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    _ = press(&screen, .up);
    try testing.expectEqualStrings("limits", currentId(screen));
    try testing.expectEqual(1, fake.loads);
    for (0..5) |_| _ = press(&screen, .down);
    try testing.expectEqualStrings("site", currentId(screen));
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    screen.draw(&canvas);
    screen.draw(&canvas);
    try testing.expectEqual(3, fake.loads);
    _ = press(&screen, .page_up);
    try testing.expectEqualStrings("limits", currentId(screen));
}

test "a search shows the sentence, marks it, and escape clears before it closes" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    try testing.expectEqual(.redraw, press(&screen, .{ .text = "DATE" }));
    try testing.expectEqualStrings("feed", currentId(screen));
    screen.draw(&canvas);
    const row = canvas.find("… first entry with no date.").?;
    const hit = row.options.highlight.?;
    try testing.expectEqualStrings("date", row.words[hit.start..hit.end]);
    try testing.expect(canvas.find(Fake.talk[0].text).?.options.highlight != null);
    try canvas.expectNoText("Add rate limits");

    try testing.expectEqual(.redraw, press(&screen, .escape));
    try testing.expectEqualStrings("feed", currentId(screen));
    try testing.expectEqual(.close, press(&screen, .escape));
    try testing.expectEqual(types.Outcome.cancelled, screen.outcome);
}

test "a match in the title is marked there" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    _ = press(&screen, .{ .text = "rate" });
    screen.draw(&canvas);
    try testing.expectEqual(4, canvas.find("Add rate limits").?.options.highlight.?.start);
    try canvas.expectText("~/Code/api");
}

test "a search without results says so and does nothing on enter" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    _ = press(&screen, .{ .text = "zebra" });
    screen.draw(&canvas);
    try canvas.expectText("No workspace matches");
    try canvas.expectNoText("Resume with 2 windows");
    try testing.expectEqual(.nothing, press(&screen, .enter));
    try testing.expectEqual(.nothing, press(&screen, .down));
    try canvas.expectTidy();
}

test "the first index shows a loading state, then its conversations" {
    var fake: Fake = .{ .conversations = &.{}, .loading = true, .refreshed = &Fake.sample };
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    screen.draw(&canvas);
    try canvas.expectText("Reading your conversations…");
    try canvas.expectNoText("No workspace matches");
    fake.loading = false;
    try testing.expectEqual(.redraw, screen.woken());
    screen.draw(&canvas);
    try canvas.expectText("Add rate limits");
}

test "new data keeps the selected conversation" {
    const more = [_]types.Conversation{.{ .session_id = "new", .title = "New", .folder = "/", .folder_exists = true, .last_used = fakes.now }} ++ Fake.sample;
    var fake: Fake = .{ .refreshed = &more };
    var screen = fake.screen();
    defer screen.deinit();
    _ = press(&screen, .down);
    _ = screen.woken();
    try testing.expectEqualStrings("feed", currentId(screen));
    try testing.expectEqual(2, screen.at);
    try testing.expectEqual(2, fake.loads);
}

test "the messages around the match are shown, else the last ones" {
    var many: [60]types.Message = @splat(.{ .from = .claude, .text = "filler" });
    many[20].text = "before";
    many[21].text = "needle";
    many[22].text = "after";
    many[59].text = "last";
    var fake: Fake = .{ .messages = &many };
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1280, 720);
    defer canvas.deinit();
    _ = press(&screen, .down);
    screen.draw(&canvas);
    try canvas.expectText("last");
    try canvas.expectNoText("needle");
    _ = press(&screen, .{ .text = "needle" });
    screen.draw(&canvas);
    for ([_][]const u8{ "before", "needle", "after" }) |words| try canvas.expectText(words);
    try canvas.expectNoText("last");
}

test "clicks select a row and press an action" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    screen.draw(&canvas);
    try testing.expectEqual(.nothing, screen.click(-5, 9000));
    try testing.expectEqual(.redraw, clickOn(&screen, canvas, "Fix the feed parser"));
    screen.draw(&canvas);
    try testing.expectEqual(.close, clickOn(&screen, canvas, "Conversation only"));
    try testing.expectEqualStrings("feed", screen.outcome.@"resume".conversation.session_id);
    try testing.expectEqual(1, screen.outcome.@"resume".layout.windowCount());
}

test "a long list scrolls with the wheel and follows the selection" {
    var many: [100]types.Conversation = @splat(Fake.sample[1]);
    var ids: [100][3]u8 = undefined;
    for (&many, &ids, 0..) |*conversation, *id, i| {
        conversation.session_id = std.fmt.bufPrint(id, "{d}", .{i}) catch unreachable;
        if (i % 3 == 0) conversation.title = repeat("long title ", 9);
    }
    many[0].title = "first";
    many[99].title = "last";
    var fake: Fake = .{ .conversations = &many };
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1280, 720);
    defer canvas.deinit();
    screen.draw(&canvas);
    try canvas.expectText("first");
    try testing.expectEqual(.redraw, screen.scroll(0, 0, 100_000));
    screen.draw(&canvas);
    try canvas.expectText("last");
    try canvas.expectTidy();
    _ = screen.woken();
    screen.draw(&canvas);
    try canvas.expectText("last");
    _ = press(&screen, .down);
    for (0..98) |_| {
        screen.draw(&canvas);
        const box = for (screen.frame.rows) |row| {
            if (row.index == screen.at) break row.box;
        } else return error.SelectionHidden;
        try FakeCanvas.expectInside(screen.frame.list, box);
        _ = press(&screen, .down);
    }
    screen.draw(&canvas);
    try canvas.expectText("last");
}

const sizes = [_][2]i32{ .{ 1280, 720 }, .{ 1440, 810 }, .{ 2560, 1440 } };

test "no box overlaps another or leaves the panel" {
    const nasty = [_]types.Conversation{
        .{ .session_id = "", .title = "", .folder = "", .folder_exists = false, .last_used = 0 },
        .{ .session_id = "x", .title = repeat("endless", 80), .folder = "/" ++ repeat("deep", 200), .folder_exists = false, .last_used = std.math.maxInt(i64) },
        .{ .session_id = "y", .title = "\x1b[31m\xff\n", .folder = "/\x00", .folder_exists = true, .last_used = std.math.minInt(i64), .open_pid = 1 },
    };
    const loud = [_]types.Message{
        .{ .from = .user, .text = repeat("word ", 3000) },
        .{ .from = .claude, .text = "" },
        .{ .from = .claude, .text = " \n\x00" },
        .{ .from = .claude, .text = repeat("é", 9000) },
        .{ .from = .user, .text = "\xff\x1b ok" },
    };
    for (sizes) |size| for ([_][]const types.Conversation{ &Fake.sample, &nasty }) |conversations| {
        for ([_][]const types.Message{ &Fake.talk, &loud, &.{} }) |messages| for ([_][]const u8{ "", "e", "word" }) |query| {
            var fake: Fake = .{ .conversations = conversations, .messages = messages };
            var screen = fake.screen();
            defer screen.deinit();
            _ = press(&screen, .{ .text = query });
            for (0..3) |_| {
                var canvas: FakeCanvas = .init(size[0], size[1]);
                defer canvas.deinit();
                screen.draw(&canvas);
                try canvas.expectTidy();
                const frame = screen.frame;
                try FakeCanvas.expectApart(frame.list, frame.map);
                try FakeCanvas.expectApart(frame.map, frame.gone);
                try FakeCanvas.expectApart(frame.map, frame.messages);
                try FakeCanvas.expectApart(frame.gone, frame.messages);
                for (frame.buttons) |button| {
                    try FakeCanvas.expectApart(frame.map, button.box);
                    try FakeCanvas.expectApart(frame.gone, button.box);
                    try FakeCanvas.expectApart(frame.messages, button.box);
                    try testing.expect(canvas.find(button.label).?.whole);
                }
                if (frame.buttons.len == 2) try FakeCanvas.expectApart(frame.buttons[0].box, frame.buttons[1].box);
                _ = press(&screen, .down);
            }
        };
    };
}

test "a tiny screen does not crash" {
    var fake: Fake = .{};
    for ([_][2]i32{ .{ 1, 1 }, .{ 200, 100 }, .{ 640, 480 }, .{ 480, 2000 } }) |size| {
        var screen = fake.screen();
        defer screen.deinit();
        var canvas: FakeCanvas = .init(size[0], size[1]);
        defer canvas.deinit();
        screen.draw(&canvas);
    }
}
