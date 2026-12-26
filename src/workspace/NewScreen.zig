const NewScreen = @This();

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

pub const Found = union(enum) {
    layout: types.FolderLayout,
    /// The error to show.
    broken: []const u8,
};

pub const Source = struct {
    context: *anyopaque,
    default_layout: types.Layout,
    folders: *const fn (context: *anyopaque, arena: Allocator, query: []const u8) Allocator.Error![]const types.Folder,
    layout: *const fn (context: *anyopaque, arena: Allocator, folder: types.Folder) Found,
};

const Kind = enum { start, allow, use_default };
const Button = theme.Button(Kind);

const Frame = struct {
    list: Rect,
    rows: []const List.Row = &.{},
    map: ?Rect = null,
    note: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    lines: []const Line = &.{},
    buttons: []const Button = &.{},
};

const Line = struct { words: []const u8, options: Canvas.TextOptions, indent: i32 = 0 };

source: Source,
look: theme.Look,
shades: theme.Shades,
/// Valid until `deinit`.
outcome: types.Outcome = .cancelled,

field: TextField = .{},
list: List = .{},
folders: []const types.Folder = &.{},
at: usize = 0,
/// Path that `found` belongs to.
loaded: ?[]const u8 = null,
found: Found = .{ .broken = "" },
/// Nobody can allow commands that were not on the screen in full.
prompt: enum { unseen, shown, too_long } = .unseen,
frame: Frame = .{ .list = .{ .x = 0, .y = 0, .width = 0, .height = 0 } },

folders_arena: std.heap.ArenaAllocator,
layout_arena: std.heap.ArenaAllocator,
frame_arena: std.heap.ArenaAllocator,

pub fn init(gpa: Allocator, source: Source, look: theme.Look) NewScreen {
    var self: NewScreen = .{
        .source = source,
        .look = look,
        .shades = .init(look.accent),
        .folders_arena = .init(gpa),
        .layout_arena = .init(gpa),
        .frame_arena = .init(gpa),
    };
    self.search();
    return self;
}

pub fn deinit(self: *NewScreen) void {
    self.folders_arena.deinit();
    self.layout_arena.deinit();
    self.frame_arena.deinit();
}

pub fn key(self: *NewScreen, pressed: Surface.Key) Surface.Next {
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
            const buttons = self.choices();
            if (buttons.len == 0) return .nothing;
            return self.perform(if (pressed.shift) buttons[buttons.len - 1] else buttons[0]);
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

pub fn click(self: *NewScreen, x: i32, y: i32) Surface.Next {
    for (self.frame.buttons) |button| if (theme.contains(button.box, x, y)) return self.perform(button.kind);
    return self.select(List.at(self.frame.rows, self.frame.list, x, y) orelse return .nothing);
}

pub fn scroll(self: *NewScreen, _: i32, _: i32, amount: i32) Surface.Next {
    return if (self.list.scroll(amount)) .redraw else .nothing;
}

/// Reads the folders again and stays on the same one.
pub fn woken(self: *NewScreen) Surface.Next {
    const before = self.at;
    self.find();
    self.at = for (self.folders, 0..) |folder, i| {
        if (self.loaded != null and std.mem.eql(u8, folder.path, self.loaded.?)) break i;
    } else @min(self.at, self.folders.len -| 1);
    if (self.at != before) self.list.reveal = true;
    self.load();
    return .redraw;
}

fn search(self: *NewScreen) void {
    self.find();
    self.at = 0;
    self.list.reveal = true;
    self.load();
}

fn find(self: *NewScreen) void {
    self.frame.rows = &.{};
    self.frame.buttons = &.{};
    _ = self.folders_arena.reset(.retain_capacity);
    self.folders = self.source.folders(self.source.context, self.folders_arena.allocator(), self.field.query()) catch oom();
}

fn select(self: *NewScreen, wanted: usize) Surface.Next {
    if (self.folders.len == 0) return .nothing;
    const next = @min(wanted, self.folders.len - 1);
    self.list.reveal = true;
    if (next != self.at) {
        self.at = next;
        self.load();
    }
    return .redraw;
}

fn page(self: *const NewScreen) usize {
    return @max(1, self.frame.rows.len -| 1);
}

fn load(self: *NewScreen) void {
    if (self.folders.len == 0) return;
    const folder = self.folders[self.at];
    if (self.loaded) |path| if (std.mem.eql(u8, path, folder.path)) return;
    _ = self.layout_arena.reset(.retain_capacity);
    const arena = self.layout_arena.allocator();
    self.loaded = arena.dupe(u8, folder.path) catch oom();
    self.found = self.source.layout(self.source.context, arena, folder);
    self.prompt = .unseen;
    self.frame.buttons = &.{};
}

/// Enter takes the first one, Shift+Enter the last one.
fn choices(self: *const NewScreen) []const Kind {
    if (self.folders.len == 0) return &.{};
    return switch (self.found) {
        .broken => &.{.use_default},
        .layout => |found| switch (found.origin) {
            .default, .trusted => &.{.start},
            .untrusted => if (self.prompt == .too_long) &.{.use_default} else &.{ .allow, .use_default },
        },
    };
}

fn perform(self: *NewScreen, kind: Kind) Surface.Next {
    if (kind == .allow and self.prompt != .shown) return .nothing;
    self.outcome = .{ .start = .{
        .folder = self.folders[self.at],
        .layout = self.layoutOf(kind),
        .allow = kind == .allow,
    } };
    return .close;
}

fn layoutOf(self: *const NewScreen, kind: Kind) types.Layout {
    return switch (kind) {
        .use_default => self.source.default_layout,
        .start, .allow => self.found.layout.layout,
    };
}

const left_width = 400;
const column_gap = 48;
const row_height = 50;
const gap = 22;
const button_gap = 12;
const button_padding = 22;
const least_map_height = 120;

const Rows = struct {
    count: usize,

    pub fn height(_: Rows, _: usize) i32 {
        return row_height;
    }
};

pub fn draw(self: *NewScreen, canvas: anytype) void {
    self.render(canvas) catch oom();
}

fn render(self: *NewScreen, canvas: anytype) Allocator.Error!void {
    _ = self.frame_arena.reset(.retain_capacity);
    const arena = self.frame_arena.allocator();
    self.frame = try self.place(canvas, arena);

    theme.drawPanel(canvas);
    const left = theme.halves(canvas.width, canvas.height, left_width, column_gap).left;
    self.field.draw(canvas, fieldBox(left), "Folder", self.shades.line);

    canvas.clip(self.frame.list);
    for (self.frame.rows) |row| try self.drawRow(canvas, arena, row);
    canvas.unclip();
    if (self.folders.len == 0) return;

    if (self.frame.map) |box| {
        try layout_map.draw(canvas, arena, self.layoutOf(self.choices()[0]), box, .large, self.look);
    }
    const whole = self.drawNote(canvas);
    if (self.prompt == .unseen and whole) self.prompt = .shown;
    for (self.frame.buttons) |button| button.draw(canvas, self.shades, button_padding);
}

fn fieldBox(left: Rect) Rect {
    return .{ .x = left.x, .y = left.y, .width = left.width, .height = theme.field_height };
}

fn place(self: *NewScreen, canvas: anytype, arena: Allocator) Allocator.Error!Frame {
    const halves = theme.halves(canvas.width, canvas.height, left_width, column_gap);
    const top = theme.field_height + theme.field_gap;
    const left = halves.left;
    const right = halves.right;
    var frame: Frame = .{ .list = .{ .x = left.x, .y = left.y + top, .width = left.width, .height = @max(0, left.height - top) } };
    frame.rows = try self.list.place(arena, frame.list, self.at, Rows{ .count = self.folders.len });
    if (self.folders.len == 0) return frame;

    while (true) {
        const buttons = try self.placeButtons(canvas, arena, right);
        const room = right.height - buttons[0].box.height - gap;
        const lines = try self.note(arena);
        const note_height = notesHeight(canvas, lines, right.width);
        const asks = self.found == .layout and self.found.layout.origin == .untrusted;
        if (asks and self.prompt != .too_long and note_height > room) {
            self.prompt = .too_long;
            continue;
        }

        const note_room = if (note_height > 0) note_height + gap else 0;
        const wanted = @divFloor(right.width * 456, 822);
        const map_height = @min(wanted, room - note_room);
        var y = right.y;
        if (map_height >= least_map_height) {
            frame.map = .{ .x = right.x, .y = y, .width = right.width, .height = map_height };
            y += map_height + gap;
        }
        frame.lines = lines;
        frame.note = .{ .x = right.x, .y = y, .width = right.width, .height = note_height };
        y += note_room;
        for (buttons) |*button| button.box.y = y;
        frame.buttons = buttons;
        return frame;
    }
}

fn placeButtons(self: *const NewScreen, canvas: anytype, arena: Allocator, right: Rect) Allocator.Error![]Button {
    const kinds = self.choices();
    const buttons = try arena.alloc(Button, kinds.len);
    var total: i32 = -button_gap;
    for (buttons, kinds, 0..) |*button, kind, i| {
        button.* = .{ .kind = kind, .primary = i == 0, .label = try self.label(arena, kind) };
        button.box.width = button.width(canvas, self.shades, button_padding);
        total += button.box.width + button_gap;
    }
    const count: i32 = @intCast(buttons.len);
    var x = right.x;
    var height: i32 = 0;
    for (buttons) |*button| {
        if (total > right.width) button.box.width = @max(0, @divFloor(right.width - button_gap * (count - 1), count));
        button.box.x = x;
        x += button.box.width + button_gap;
        height = @max(height, button.height(canvas, self.shades, button_padding, 50));
    }
    for (buttons) |*button| button.box.height = height;
    return buttons;
}

fn label(self: *const NewScreen, arena: Allocator, kind: Kind) Allocator.Error![]const u8 {
    if (kind == .use_default) return "Use my default";
    const count = self.layoutOf(kind).windowCount();
    return arena.print("{s} {d} {s}", .{
        if (kind == .allow) "Allow and start" else "Start",
        count,
        if (count == 1) "window" else "windows",
    });
}

fn note(self: *const NewScreen, arena: Allocator) Allocator.Error![]const Line {
    const plain: Canvas.TextOptions = .{ .style = .{ .size = 20, .color = theme.white }, .line_height = 28, .max_lines = 4 };
    var lines: std.ArrayList(Line) = .empty;
    switch (self.found) {
        .broken => |problem| {
            var options = plain;
            options.style.color = theme.problem;
            options.max_lines = 8;
            const words = try text.clean(arena, problem);
            try lines.append(arena, .{ .words = if (words.len == 0) "The layout file is broken." else words, .options = options });
        },
        .layout => |found| switch (found.origin) {
            .trusted => {},
            .default => try lines.append(arena, .{ .words = "No layout in this folder. This is your default.", .options = plain }),
            .untrusted => if (self.prompt == .too_long) {
                try lines.append(arena, .{
                    .words = "This layout came with the repo. It runs more than this screen can show, so you cannot allow it here. This is your default.",
                    .options = plain,
                });
            } else {
                try lines.append(arena, .{ .words = "This layout came with the repo. It will run:", .options = plain });
                var options = plain;
                options.max_lines = std.math.maxInt(u16);
                for (found.layout.columns) |column| for (column.tiles) |tile| {
                    const words = try text.escape(arena, tile.command.text());
                    try lines.append(arena, .{ .indent = 18, .options = options, .words = switch (tile.command) {
                        .run => if (words.len == 0) "a shell" else words,
                        .open => try arena.print("open {s}", .{words}),
                    } });
                };
            },
        },
    }
    return lines.items;
}

const line_gap = 6;

fn notesHeight(canvas: anytype, lines: []const Line, width: i32) i32 {
    if (lines.len == 0) return 0;
    var height: i32 = -line_gap;
    for (lines) |line| height +|= canvas.measure(@max(1, width - line.indent), line.words, line.options).height + line_gap;
    return height;
}

/// False when the canvas took more room than it measured.
fn drawNote(self: *const NewScreen, canvas: anytype) bool {
    const box = self.frame.note;
    var y = box.y;
    for (self.frame.lines) |line| {
        const room: Rect = .{ .x = box.x + line.indent, .y = y, .width = box.width - line.indent, .height = box.y + box.height - y };
        const size = theme.write(canvas, room, line.words, line.options);
        if (size.height == 0) return false;
        y += size.height + line_gap;
    }
    return y - line_gap <= box.y + box.height;
}

fn drawRow(self: *const NewScreen, canvas: anytype, arena: Allocator, row: List.Row) Allocator.Error!void {
    const folder = self.folders[row.index];
    const selected = row.index == self.at;
    if (selected) theme.fill(canvas, row.box, theme.list_radius, self.shades.fill);

    const line_height = 24;
    const room = theme.inset(row.box, 18, @divFloor(row_height - line_height, 2));
    const when_options: Canvas.TextOptions = .{
        .style = .{ .size = 17, .color = if (selected) self.shades.ink else theme.quiet },
        .line_height = line_height,
        .alignment = .right,
    };
    const when = if (!folder.exists) "create" else if (folder.last_used) |used| try self.look.clock.day(arena, used) else "new";
    _ = theme.write(canvas, room, when, when_options);

    var path = room;
    path.width -= theme.naturalWidth(canvas, when, when_options) + 12;
    _ = theme.write(canvas, path, try text.clean(arena, try self.look.short(arena, folder.path, self.look.home)), .{
        .style = .{ .size = 20, .bold = selected, .color = if (selected) self.shades.ink else theme.white },
        .line_height = line_height,
    });
}

const testing = std.testing;
const FakeCanvas = @import("FakeCanvas.zig");
const fakes = @import("fakes.zig");
const repeat = fakes.repeat;

const Fake = struct {
    folders: []const types.Folder = &sample,
    found: Found = .{ .layout = .{ .layout = three, .origin = .trusted } },
    loads: usize = 0,

    const day = std.time.s_per_day;
    const sample = [_]types.Folder{
        .{ .path = "/home/ada/Code/blog", .last_used = fakes.now },
        .{ .path = "/home/ada/Code/api", .last_used = fakes.now - day },
        .{ .path = "/home/ada/Code/feed-tools" },
    };
    const three: types.Layout = .{ .columns = &.{
        .{ .width = 50, .tiles = &.{.{ .command = .{ .run = "claude" } }} },
        .{ .tiles = &.{ .{ .command = .{ .open = "http://localhost:8080" } }, .{ .command = .{ .run = "npm run dev" }, .height = 35 } } },
    } };
    const mine: types.Layout = .{ .columns = &.{.{ .tiles = &.{ .{ .command = .{ .run = "claude" } }, .{ .command = .{ .run = "hx ." } } } }} };

    fn screen(self: *Fake) NewScreen {
        return .init(testing.allocator, .{ .context = self, .default_layout = mine, .folders = find_, .layout = layout_ }, fakes.look);
    }

    fn find_(context: *anyopaque, arena: Allocator, query: []const u8) Allocator.Error![]const types.Folder {
        const self: *Fake = @ptrCast(@alignCast(context));
        var out: std.ArrayList(types.Folder) = .empty;
        for (self.folders) |folder| {
            if (query.len == 0 or text.find(folder.path, query) != null) try out.append(arena, folder);
        }
        if (query.len > 0) try out.append(arena, .{ .path = try arena.print("/home/ada/Code/{s}", .{query}), .exists = false });
        return out.items;
    }

    fn layout_(context: *anyopaque, _: Allocator, _: types.Folder) Found {
        const self: *Fake = @ptrCast(@alignCast(context));
        self.loads += 1;
        return self.found;
    }
};

fn press(screen: *NewScreen, name: Surface.Key.Name) Surface.Next {
    return screen.key(.{ .name = name });
}

fn clickOn(screen: *NewScreen, canvas: FakeCanvas, words: []const u8) Surface.Next {
    const box = canvas.find(words).?.box;
    return screen.click(box.x + 1, box.y + 1);
}

test "the real canvas compiles" {
    _ = &struct {
        fn draw(screen: *NewScreen, canvas: *Canvas) void {
            screen.draw(canvas);
        }
    }.draw;
}

test "the first screen shows the folders, the map and one action" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    screen.draw(&canvas);
    for ([_][]const u8{ "Folder", "~/Code/blog", "today", "yesterday", "new", "Ghostty", "Chrome", "claude", "localhost:8080", "npm run dev", "Start 3 windows" }) |words| {
        try canvas.expectText(words);
    }
    try canvas.expectNoText("Use my default");
    try testing.expectEqual(Rect{ .x = 533, .y = 61, .width = 822, .height = 456 }, screen.frame.map.?);
}

test "arrows move, stop at the ends, and load a layout once per move" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    try testing.expectEqual(1, fake.loads);
    _ = press(&screen, .up);
    try testing.expectEqual(0, screen.at);
    _ = press(&screen, .down);
    try testing.expectEqual(1, screen.at);
    _ = press(&screen, .page_down);
    _ = press(&screen, .down);
    try testing.expectEqual(2, screen.at);
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    screen.draw(&canvas);
    screen.draw(&canvas);
    try testing.expectEqual(3, fake.loads);
    _ = press(&screen, .page_up);
    try testing.expectEqual(0, screen.at);
}

test "enter starts the selected folder with its layout" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    _ = press(&screen, .down);
    try testing.expectEqual(.close, press(&screen, .enter));
    try testing.expectEqualStrings("/home/ada/Code/api", screen.outcome.start.folder.path);
    try testing.expectEqual(3, screen.outcome.start.layout.windowCount());
    try testing.expect(!screen.outcome.start.allow);
}

test "typing filters, offers to create, and escape clears before it closes" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    _ = press(&screen, .down);
    try testing.expectEqual(.redraw, press(&screen, .{ .text = "feed" }));
    try testing.expectEqual(0, screen.at);
    screen.draw(&canvas);
    try canvas.expectText("~/Code/feed-tools");
    try canvas.expectText("create");
    try canvas.expectNoText("~/Code/blog");
    _ = press(&screen, .down);
    try testing.expectEqual(.redraw, press(&screen, .escape));
    screen.draw(&canvas);
    try canvas.expectText("~/Code/blog");
    try testing.expectEqual(.close, press(&screen, .escape));
    try testing.expectEqual(types.Outcome.cancelled, screen.outcome);
}

test "a folder without a layout says so" {
    var fake: Fake = .{ .found = .{ .layout = .{ .layout = Fake.mine, .origin = .default } } };
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    screen.draw(&canvas);
    try canvas.expectText("No layout in this folder. This is your default.");
    try canvas.expectText("Start 2 windows");
}

fn untrusted(layout: types.Layout) Found {
    return .{ .layout = .{ .layout = layout, .origin = .untrusted } };
}

test "an untrusted layout lists its commands and starts only once they were shown" {
    var fake: Fake = .{ .found = untrusted(Fake.three) };
    var screen = fake.screen();
    defer screen.deinit();
    try testing.expectEqual(.nothing, press(&screen, .enter));
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    screen.draw(&canvas);
    for ([_][]const u8{ "This layout came with the repo. It will run:", "open http://localhost:8080", "npm run dev", "Allow and start 3 windows", "Use my default" }) |words| {
        try canvas.expectText(words);
    }
    try testing.expectEqual(.close, press(&screen, .enter));
    try testing.expect(screen.outcome.start.allow);
    try testing.expectEqual(3, screen.outcome.start.layout.windowCount());
}

test "moving to another untrusted layout asks again" {
    var fake: Fake = .{ .found = untrusted(Fake.three) };
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    screen.draw(&canvas);
    _ = press(&screen, .down);
    try testing.expectEqual(.nothing, press(&screen, .enter));
}

test "shift+enter uses the default instead of an untrusted layout" {
    var fake: Fake = .{ .found = untrusted(Fake.three) };
    var screen = fake.screen();
    defer screen.deinit();
    try testing.expectEqual(.close, screen.key(.{ .name = .enter, .shift = true }));
    try testing.expect(!screen.outcome.start.allow);
    try testing.expectEqual(2, screen.outcome.start.layout.windowCount());
}

test "a long command is shown whole, with its hidden characters" {
    const long = "echo " ++ repeat("very-long ", 60) ++ "\n\u{202e}rm -rf ~";
    const layout: types.Layout = .{ .columns = &.{.{ .tiles = &.{.{ .command = .{ .run = long } }} }} };
    var fake: Fake = .{ .found = untrusted(layout) };
    var screen = fake.screen();
    defer screen.deinit();
    for (sizes) |size| {
        var canvas: FakeCanvas = .init(size[0], size[1]);
        defer canvas.deinit();
        screen.draw(&canvas);
        const shown = canvas.find("echo " ++ repeat("very-long ", 60) ++ "\\n\\u{202e}rm -rf ~").?;
        try testing.expect(shown.whole);
        try canvas.expectTidy();
    }
}

test "commands that do not fit cannot be allowed" {
    const tiles: [20]types.Tile = @splat(.{ .command = .{ .run = repeat("x", 500) } });
    const layout: types.Layout = .{ .columns = &.{.{ .tiles = &tiles }} };
    var fake: Fake = .{ .found = untrusted(layout) };
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1280, 720);
    defer canvas.deinit();
    screen.draw(&canvas);
    try canvas.expectNoText("Allow and start 20 windows");
    try canvas.expectTidy();
    try testing.expectEqual(.close, press(&screen, .enter));
    try testing.expect(!screen.outcome.start.allow);
    try testing.expectEqual(2, screen.outcome.start.layout.windowCount());
}

test "a broken layout shows its error and starts the default only" {
    var fake: Fake = .{ .found = .{ .broken = "line 3: unknown word\n" } };
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    screen.draw(&canvas);
    try canvas.expectText("line 3: unknown word");
    try canvas.expectText("Use my default");
    try testing.expectEqual(1, screen.frame.buttons.len);
    try testing.expectEqual(.close, press(&screen, .enter));
    try testing.expectEqual(2, screen.outcome.start.layout.windowCount());
}

test "clicks select a row and press an action" {
    var fake: Fake = .{ .found = untrusted(Fake.three) };
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    screen.draw(&canvas);
    try testing.expectEqual(.nothing, screen.click(0, 0));
    try testing.expectEqual(.redraw, clickOn(&screen, canvas, "~/Code/api"));
    try testing.expectEqual(1, screen.at);
    screen.draw(&canvas);
    try testing.expectEqual(.close, clickOn(&screen, canvas, "Use my default"));
    try testing.expectEqualStrings("/home/ada/Code/api", screen.outcome.start.folder.path);
}

test "new data keeps the selected folder" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    _ = press(&screen, .down);
    const more = [_]types.Folder{.{ .path = "/new" }} ++ Fake.sample;
    fake.folders = &more;
    try testing.expectEqual(.redraw, screen.woken());
    try testing.expectEqualStrings("/home/ada/Code/api", screen.folders[screen.at].path);
    try testing.expectEqual(2, fake.loads);
    fake.folders = &.{};
    _ = screen.woken();
    try testing.expectEqual(.nothing, press(&screen, .enter));
    try testing.expectEqual(.nothing, press(&screen, .down));
    var canvas: FakeCanvas = .init(1440, 810);
    defer canvas.deinit();
    screen.draw(&canvas);
}

test "the wheel and the arrows scroll a long list" {
    const many = [_]types.Folder{.{ .path = "/a" }} ++ @as([98]types.Folder, @splat(.{ .path = "/b" })) ++ [_]types.Folder{.{ .path = "/z" }};
    var fake: Fake = .{ .folders = &many };
    var screen = fake.screen();
    defer screen.deinit();
    var canvas: FakeCanvas = .init(1280, 720);
    defer canvas.deinit();
    screen.draw(&canvas);
    try canvas.expectText("/a");
    try testing.expectEqual(.redraw, screen.scroll(100, 200, 10_000));
    screen.draw(&canvas);
    try canvas.expectText("/z");
    _ = screen.woken();
    screen.draw(&canvas);
    try canvas.expectText("/z");
    try canvas.expectNoText("/a");
    try canvas.expectTidy();
    _ = press(&screen, .up);
    screen.draw(&canvas);
    try canvas.expectText("/a");
    for (0..200) |_| _ = press(&screen, .down);
    screen.draw(&canvas);
    try canvas.expectText("/z");
}

const sizes = [_][2]i32{ .{ 1280, 720 }, .{ 1440, 810 }, .{ 2560, 1440 } };

test "no box overlaps another or leaves the panel" {
    const nasty = [_]types.Folder{
        .{ .path = "/home/ada/" ++ repeat("long", 100), .last_used = 0 },
        .{ .path = "" },
        .{ .path = "/\x1b[31m\xff", .exists = false },
    };
    const tiles: [9]types.Tile = @splat(.{ .command = .{ .run = "a" } });
    const crowd: [9]types.Column = @splat(.{ .tiles = &tiles });
    const founds = [_]Found{
        .{ .layout = .{ .layout = Fake.three, .origin = .trusted } },
        .{ .layout = .{ .layout = Fake.three, .origin = .default } },
        .{ .layout = .{ .layout = .{ .columns = &.{} }, .origin = .trusted } },
        .{ .layout = .{ .layout = .{ .columns = &crowd }, .origin = .trusted } },
        untrusted(Fake.three),
        .{ .broken = repeat("bad ", 400) },
        .{ .broken = "" },
    };
    for (sizes) |size| for (founds) |found| for ([_][]const types.Folder{ &Fake.sample, &nasty }) |folders| {
        var fake: Fake = .{ .found = found, .folders = folders };
        var screen = fake.screen();
        defer screen.deinit();
        var canvas: FakeCanvas = .init(size[0], size[1]);
        defer canvas.deinit();
        screen.draw(&canvas);
        try canvas.expectTidy();
        const frame = screen.frame;
        const map = frame.map.?;
        try FakeCanvas.expectApart(frame.list, map);
        try FakeCanvas.expectApart(map, frame.note);
        for (frame.buttons) |button| {
            try FakeCanvas.expectApart(map, button.box);
            try FakeCanvas.expectApart(frame.note, button.box);
        }
        if (frame.buttons.len == 2) try FakeCanvas.expectApart(frame.buttons[0].box, frame.buttons[1].box);
    };
}

test "a tiny screen does not crash" {
    var fake: Fake = .{ .found = untrusted(Fake.three) };
    for ([_][2]i32{ .{ 1, 1 }, .{ 200, 100 }, .{ 640, 480 }, .{ 480, 2000 } }) |size| {
        var screen = fake.screen();
        defer screen.deinit();
        var canvas: FakeCanvas = .init(size[0], size[1]);
        defer canvas.deinit();
        screen.draw(&canvas);
    }
}

test "a held key neither starts nor closes" {
    var fake: Fake = .{};
    var screen = fake.screen();
    defer screen.deinit();
    try testing.expectEqual(.nothing, screen.key(.{ .name = .enter, .repeat = true }));
    try testing.expectEqual(.nothing, screen.key(.{ .name = .escape, .repeat = true }));
    try testing.expectEqual(.cancelled, std.meta.activeTag(screen.outcome));
    try testing.expectEqual(.close, screen.key(.{ .name = .enter }));
}
