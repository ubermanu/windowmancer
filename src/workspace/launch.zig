const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;
const linux = std.os.linux;

const Config = @import("Config.zig");
const Records = @import("Records.zig");
const Transcripts = @import("Transcripts.zig");
const Wmcr = @import("Wmcr.zig");
const claude_options = @import("claude_options.zig");
const folders = @import("folders.zig");
const layout_file = @import("layout_file.zig");
const types = @import("types.zig");

const poll_ms = 30;
const timeout_s = 30;
/// How long a tile holds back the next one.
const turn_ms = 3000;

/// Returns once every window is in place, or gave up on.
pub fn start(gpa: Allocator, io: Io, environ: *const Environ.Map, config: Config, outcome: types.Outcome.Start) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const folder = outcome.folder.path;
    if (outcome.allow) try layout_file.allow(arena, io, environ, folder, outcome.layout);

    const tiles = try plan(arena, outcome.layout, folder);
    for (tiles) |*tile| {
        if (isNewClaude(tile.what.command)) try tile.startClaude(arena, &newSessionId(io));
    }
    try requireTerminal(config, tiles);
    record(arena, io, environ, folder, outcome.layout, tiles);
    try open(gpa, arena, io, environ, config, folder, tiles, firstClaude(tiles));
}

/// Returns once every window is in place, or gave up on.
pub fn @"resume"(gpa: Allocator, io: Io, environ: *const Environ.Map, config: Config, outcome: types.Outcome.Resume) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const resumed = try planResume(arena, io, environ, outcome);
    try requireTerminal(config, resumed.tiles);
    // The conversation alone must not replace the windows it was recorded with.
    if (resumed.tiles.len > 1) record(arena, io, environ, resumed.folder, resumed.layout, resumed.tiles);
    try open(gpa, arena, io, environ, config, outcome.conversation.folder, resumed.tiles, resumed.main);
}

fn requireTerminal(config: Config, tiles: []const Tile) !void {
    if (config.terminal != null) return;
    for (tiles) |tile| if (tile.what.command == .run and tile.state != .already_open) return error.TerminalNotSet;
}

const Resumed = struct {
    layout: types.Layout,
    tiles: []Tile,
    main: usize,
    /// Where the windows were launched. Claude may have moved to a worktree since.
    folder: []const u8,
};

fn planResume(arena: Allocator, io: Io, environ: *const Environ.Map, outcome: types.Outcome.Resume) !Resumed {
    const session_id = outcome.conversation.session_id;
    if (!Records.isSessionId(session_id)) return error.InvalidSessionId;
    const records: Records = try .init(arena, io, environ);
    const recorded = records.find(arena, session_id);
    var folder = outcome.conversation.folder;
    if (recorded) |launch| if (folders.isDirectory(io, launch.folder)) {
        folder = launch.folder;
    };

    var layout = outcome.layout;
    var tiles = try plan(arena, layout, folder);
    const main = conversationTile(tiles, session_id) orelse main: {
        layout = .claude_only;
        tiles = try plan(arena, layout, folder);
        break :main 0;
    };
    tiles[main].what.session_id = session_id;
    if (recorded) |launch| if (commandOf(launch.layout, session_id)) |command| {
        tiles[main].what.command = command;
    };

    const running = try Transcripts.runningSessions(arena, arena, io, try Transcripts.configDir(arena, environ));
    for (tiles, 0..) |*tile, i| {
        if (tile.what.session_id) |id| {
            if (!Records.isSessionId(id)) return error.InvalidSessionId;
            if (i != main and running.contains(id)) {
                tile.state = .already_open;
            } else if (i == main) {
                try tile.resumeClaude(arena, id, outcome.conversation.folder);
            } else if (try Transcripts.readSession(arena, arena, io, environ, id)) |session| {
                try tile.resumeClaude(arena, id, if (session.folder.len > 0) session.folder else folder);
            } else {
                // A session that never got a message has no file, and Claude refuses to resume it.
                try tile.startClaude(arena, id);
            }
        } else if (isNewClaude(tile.what.command)) {
            try tile.startClaude(arena, &newSessionId(io));
        }
    }
    return .{ .layout = layout, .tiles = tiles, .main = main, .folder = folder };
}

fn commandOf(layout: types.Layout, session_id: []const u8) ?types.Command {
    for (layout.columns) |column| for (column.tiles) |tile| {
        if (std.mem.eql(u8, tile.session_id orelse continue, session_id)) return tile.command;
    };
    return null;
}

/// `error.WindowNotFound` when the conversation runs in no window, such as in a detached tmux.
/// `error.WindowAmbiguous` when nothing tells its window from the others of the same process.
pub fn goTo(gpa: Allocator, io: Io, environ: *const Environ.Map, conversation: types.Conversation) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wmcr: Wmcr = try .init(arena, io, environ);
    const windows = try wmcr.windows(arena);

    var pid = conversation.open_pid orelse return error.WindowNotFound;
    const window = while (pid > 1) : (pid = (Process.read(io, pid) orelse return error.WindowNotFound).parent) {
        if (try windowOf(windows, pid, conversation.title)) |window| break window;
    } else return error.WindowNotFound;
    if (window.workspaces.len == 0) {
        _ = try wmcr.send(arena, &.{ "window", "attach", window.id });
        return;
    }
    const current = (try wmcr.workspaces(arena))[0];
    if (window.workspaces[0].id != current.id) _ = try wmcr.send(arena, &.{ "workspace", "switch", window.workspaces[0].name });
    _ = try wmcr.send(arena, &.{ "window", "focus", window.id });
}

/// Claude ends the title of its window with the one of the conversation.
fn windowOf(windows: []const Wmcr.Window, pid: i32, title: []const u8) error{WindowAmbiguous}!?Wmcr.Window {
    var only: ?Wmcr.Window = null;
    var titled: ?Wmcr.Window = null;
    var count: usize = 0;
    var titled_count: usize = 0;
    for (windows) |window| {
        if (window.unreliable_pid != pid) continue;
        only = window;
        count += 1;
        if (title.len == 0 or !std.mem.endsWith(u8, window.title orelse "", title)) continue;
        titled = window;
        titled_count += 1;
    }
    if (count <= 1) return only;
    return if (titled_count == 1) titled else error.WindowAmbiguous;
}

const Tile = struct {
    column: usize,
    what: types.Tile,
    folder: []const u8,
    /// Percent of the screen and of the column.
    width: f32,
    height: f32,
    /// What the shell of the terminal runs, when it is not the command of the layout.
    command_line: ?[]const u8 = null,
    process: ?i32 = null,
    state: State = .planned,
    window: ?[]const u8 = null,

    const State = enum {
        planned,
        expected,
        /// The process succeeded without a window: it may have asked a running one to open it.
        handed_over,
        crashed,
        found,
        failed,
        /// Its conversation runs in another window.
        already_open,
    };

    fn startClaude(self: *Tile, arena: Allocator, session_id: []const u8) !void {
        self.what.session_id = try arena.dupe(u8, session_id);
        const command = self.what.command.run;
        const name = firstWord(command);
        self.command_line = try std.fmt.allocPrint(arena, "{s} --session-id {s}{s}", .{
            name, session_id, command[name.len..],
        });
    }

    fn resumeClaude(self: *Tile, arena: Allocator, session_id: []const u8, folder: []const u8) !void {
        const options = try claude_options.keep(arena, self.what.command.text());
        self.command_line = try std.fmt.allocPrint(arena, "claude --resume {s}{s}", .{ session_id, options });
        self.folder = folder;
    }

    fn waits(self: Tile) bool {
        return switch (self.state) {
            .expected, .handed_over, .crashed => true,
            .planned, .found, .failed, .already_open => false,
        };
    }
};

/// One tile per window, column after column.
fn plan(arena: Allocator, layout: types.Layout, folder: []const u8) ![]Tile {
    const tiles = try arena.alloc(Tile, layout.windowCount());
    const widths = try arena.alloc(?u8, layout.columns.len);
    for (layout.columns, widths) |column, *width| width.* = column.width;
    var next: usize = 0;
    for (layout.columns, 0..) |column, i| {
        const heights = try arena.alloc(?u8, column.tiles.len);
        for (column.tiles, heights) |tile, *height| height.* = tile.height;
        for (column.tiles, 0..) |tile, j| {
            tiles[next] = .{ .column = i, .what = tile, .folder = folder, .width = share(widths, i), .height = share(heights, j) };
            next += 1;
        }
    }
    return tiles;
}

fn share(sizes: []const ?u8, index: usize) f32 {
    if (sizes[index]) |size| return @floatFromInt(size);
    var left: f32 = 100;
    var without: f32 = 0;
    for (sizes) |size| if (size) |s| {
        left -= @floatFromInt(s);
    } else {
        without += 1;
    };
    return @max(1, left / without);
}

fn firstWord(command: []const u8) []const u8 {
    return command[0 .. std.mem.findScalar(u8, command, ' ') orelse command.len];
}

/// False when the command already picks its session.
fn isNewClaude(command: types.Command) bool {
    if (command != .run or !std.mem.eql(u8, firstWord(command.run), "claude")) return false;
    var words = std.mem.tokenizeAny(u8, command.run, " =");
    while (words.next()) |word| {
        for ([_][]const u8{ "-c", "--continue", "-r", "--resume", "--session-id" }) |flag| {
            if (std.mem.eql(u8, word, flag)) return false;
        }
    }
    return true;
}

fn firstClaude(tiles: []const Tile) usize {
    for (tiles, 0..) |tile, i| {
        if (tile.what.command == .run and std.mem.eql(u8, firstWord(tile.what.command.run), "claude")) return i;
    }
    return 0;
}

fn conversationTile(tiles: []const Tile, session_id: []const u8) ?usize {
    for (tiles, 0..) |tile, i| {
        if (tile.what.session_id) |id| if (std.mem.eql(u8, id, session_id)) return i;
    }
    for (tiles, 0..) |tile, i| {
        if (tile.what.session_id == null and isNewClaude(tile.what.command)) return i;
    }
    return null;
}

fn newSessionId(io: Io) [36]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    var id: [36]u8 = undefined;
    _ = std.fmt.bufPrint(&id, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..] }) catch unreachable;
    return id;
}

fn open(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    environ: *const Environ.Map,
    config: Config,
    folder: []const u8,
    tiles: []Tile,
    focus: usize,
) !void {
    try Io.Dir.cwd().createDirPath(io, folder);

    const wmcr: Wmcr = try .init(arena, io, environ);
    var launch: Launch = .{
        .io = io,
        .wmcr = wmcr,
        .config = config,
        .tiles = tiles,
        .focus = focus,
        .known = try wmcr.windows(arena),
        .started = if (Process.read(io, linux.getpid())) |own| own.started else 0,
        .workspace = try newWorkspace(arena, wmcr, folder),
    };
    var began = Io.Clock.awake.now(io);
    while (true) {
        const waited = began.untilNow(io, .awake).nanoseconds;
        if (nextTile(tiles, waited >= turn_ms * std.time.ns_per_ms)) |tile| {
            tile.state = .expected;
            spawn(arena, io, environ, config, tile) catch |err| {
                std.log.warn("cannot start \"{s}\": {t}", .{ tile.what.command.text(), err });
                tile.state = .failed;
            };
            began = Io.Clock.awake.now(io);
            continue;
        }
        if (!launch.waits() or waited >= timeout_s * std.time.ns_per_s) break;
        try io.sleep(.fromMilliseconds(poll_ms), .awake);
        var round: std.heap.ArenaAllocator = .init(gpa);
        defer round.deinit();
        launch.update(arena, round.allocator()) catch |err| switch (err) {
            error.WorkspaceClosed => return,
            else => return err,
        };
    }
    var missing = false;
    for (tiles) |tile| {
        if (tile.state == .found or tile.state == .already_open) continue;
        std.log.warn("no window for \"{s}\"", .{tile.what.command.text()});
        missing = true;
    }
    if (missing) return error.WindowsMissing;
}

/// The tile to start now. One process can open the windows of several tiles, and only their order
/// tells them apart, so a tile waits for the window of the one before unless `overdue`.
fn nextTile(tiles: []Tile, overdue: bool) ?*Tile {
    var held_back = false;
    for (tiles) |*tile| {
        if (tile.state == .planned) return if (held_back and !overdue) null else tile;
        held_back = held_back or tile.waits();
    }
    return null;
}

fn record(arena: Allocator, io: Io, environ: *const Environ.Map, folder: []const u8, layout: types.Layout, tiles: []const Tile) void {
    saveRecord(arena, io, environ, folder, layout, tiles) catch |err|
        std.log.warn("cannot record the windows of {s}: {t}", .{ folder, err });
}

fn saveRecord(arena: Allocator, io: Io, environ: *const Environ.Map, folder: []const u8, layout: types.Layout, tiles: []const Tile) !void {
    const columns = try arena.dupe(types.Column, layout.columns);
    var next: usize = 0;
    for (columns) |*column| {
        const with_sessions = try arena.alloc(types.Tile, column.tiles.len);
        for (with_sessions) |*tile| {
            tile.* = tiles[next].what;
            next += 1;
        }
        column.tiles = with_sessions;
    }
    const records: Records = try .init(arena, io, environ);
    try records.save(arena, .{ .folder = folder, .layout = .{ .columns = columns } });
}

/// Returns the id of the workspace, which stays when the user renames it.
fn newWorkspace(arena: Allocator, wmcr: Wmcr, folder: []const u8) !i32 {
    for (0..5) |_| {
        const workspaces = try wmcr.workspaces(arena);
        const taken = try arena.alloc([]const u8, workspaces.len);
        for (workspaces, taken) |workspace, *name| name.* = workspace.name;
        const name = try workspaceName(arena, folder, taken);
        _ = wmcr.send(arena, &.{ "workspace", "new", name }) catch |err| switch (err) {
            error.WorkspaceExists => continue,
            else => return err,
        };
        _ = try wmcr.send(arena, &.{ "layout", "switch", "columns" });
        for (try wmcr.workspaces(arena)) |workspace| {
            if (std.mem.eql(u8, workspace.name, name)) return workspace.id;
        }
        return error.WorkspaceClosed;
    }
    return error.WorkspaceExists;
}

fn workspaceName(arena: Allocator, folder: []const u8, taken: []const []const u8) ![]const u8 {
    const base = std.fs.path.basename(folder);
    const name = try std.fmt.allocPrint(arena, "{d} {f}", .{ freeSlot(taken), std.unicode.fmtUtf8(if (base.len == 0) "workspace" else base) });
    for (name) |*char| if (std.ascii.isControl(char.*)) {
        char.* = ' ';
    };
    return name;
}

fn freeSlot(names: []const []const u8) usize {
    var slot: usize = 1;
    while (true) : (slot += 1) {
        for (names) |name| {
            const digits = std.mem.findNone(u8, name, "0123456789") orelse name.len;
            if (slot == std.fmt.parseInt(usize, name[0..digits], 10) catch 0) break;
        } else return slot;
    }
}

const Replacement = struct { []const u8, []const u8 };

/// Never looks inside of what it put in, so a folder named "{command}" stays one.
fn fill(arena: Allocator, template: []const u8, replacements: []const Replacement) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = template;
    next: while (rest.len > 0) {
        for (replacements) |replacement| {
            if (std.mem.cutPrefix(u8, rest, replacement[0])) |after| {
                try out.appendSlice(arena, replacement[1]);
                rest = after;
                continue :next;
            }
        }
        try out.append(arena, rest[0]);
        rest = rest[1..];
    }
    return out.items;
}

fn arguments(arena: Allocator, config: Config, folder: []const u8, tile: Tile) ![]const []const u8 {
    const template = switch (tile.what.command) {
        .run => config.terminal orelse return error.TerminalNotSet,
        .open => config.browser,
    };
    const argv = try arena.alloc([]const u8, template.len);
    for (template, argv) |word, *out| out.* = try fill(arena, word, &.{
        .{ "{folder}", folder },
        switch (tile.what.command) {
            .run => |command| .{ "{command}", tile.command_line orelse command },
            .open => |url| .{ "{url}", url },
        },
    });
    return argv;
}

fn spawn(arena: Allocator, io: Io, environ: *const Environ.Map, config: Config, tile: *Tile) !void {
    try Io.Dir.cwd().createDirPath(io, tile.folder);
    const child = try std.process.spawn(io, .{
        .argv = try arguments(arena, config, tile.folder, tile.*),
        .cwd = .{ .path = tile.folder },
        .environ_map = environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    tile.process = child.id;
}

const Process = struct {
    parent: i32,
    /// Clock ticks since boot.
    started: u64,

    fn read(io: Io, pid: i32) ?Process {
        var path: [32]u8 = undefined;
        var buffer: [1024]u8 = undefined;
        const text = Io.Dir.cwd().readFile(io, std.fmt.bufPrint(&path, "/proc/{d}/stat", .{pid}) catch return null, &buffer) catch return null;
        return parse(text);
    }

    /// The second field is the name of the program in parentheses, and may hold anything.
    fn parse(stat: []const u8) ?Process {
        const name_end = std.mem.findScalarLast(u8, stat, ')') orelse return null;
        var fields = std.mem.tokenizeScalar(u8, stat[name_end + 1 ..], ' ');
        var process: Process = undefined;
        var number: usize = 3;
        while (fields.next()) |field| : (number += 1) switch (number) {
            4 => process.parent = std.fmt.parseInt(i32, field, 10) catch return null,
            22 => {
                process.started = std.fmt.parseInt(u64, field, 10) catch return null;
                return process;
            },
            else => {},
        };
        return null;
    }

    fn descendsFrom(io: Io, pid: i32, ancestor: i32) bool {
        var current = pid;
        while (current > 1) {
            if (current == ancestor) return true;
            current = (read(io, current) orelse return false).parent;
        }
        return false;
    }
};

const Launch = struct {
    io: Io,
    wmcr: Wmcr,
    config: Config,
    tiles: []Tile,
    focus: usize,
    /// Windows from before the launch.
    known: []const Wmcr.Window,
    started: u64,
    workspace: i32,

    fn waits(self: Launch) bool {
        for (self.tiles) |tile| if (tile.waits()) return true;
        return false;
    }

    /// `arena` keeps what must outlive this round.
    fn update(self: *Launch, arena: Allocator, round: Allocator) !void {
        for (self.tiles) |*tile| {
            if (tile.state != .expected) continue;
            const succeeded = exitedWell(tile.process.?) orelse continue;
            tile.state = if (succeeded) .handed_over else .crashed;
        }
        for (try self.wmcr.windows(round)) |window| {
            if (self.isKnown(window.id)) continue;
            const tile = self.tileOf(window) orelse continue;
            if (!try self.isLaidOut(round, window.id)) continue;
            tile.window = try arena.dupe(u8, window.id);
            tile.state = .found;
            try self.place(round, tile);
        }
        for (self.tiles) |*tile| if (tile.state == .crashed) {
            tile.state = .failed;
        };
    }

    fn isKnown(self: Launch, window: []const u8) bool {
        for (self.known) |known| if (std.mem.eql(u8, known.id, window)) return true;
        for (self.tiles) |tile| if (tile.window) |id| if (std.mem.eql(u8, id, window)) return true;
        return false;
    }

    fn tileOf(self: *Launch, window: Wmcr.Window) ?*Tile {
        var from_older_process = false;
        if (window.unreliable_pid) |pid| {
            for (self.tiles) |*tile| {
                const process = tile.process orelse continue;
                if (Process.descendsFrom(self.io, pid, process)) {
                    if (tile.waits()) return tile;
                    // It hosts the windows of the tiles that handed over.
                    break;
                }
            }
            if (Process.read(self.io, pid)) |process| from_older_process = process.started < self.started;
        }
        const window_app_id = window.app_id orelse "";
        var fallback: ?*Tile = null;
        for (self.tiles) |*tile| {
            if (!tile.waits()) continue;
            if (tile.state != .handed_over and !from_older_process) continue;
            const app_id, const other_app_id = switch (tile.what.command) {
                .run => .{ self.config.terminal_app_id, self.config.browser_app_id },
                .open => .{ self.config.browser_app_id, self.config.terminal_app_id },
            };
            if (app_id.len > 0) {
                if (std.mem.eql(u8, app_id, window_app_id)) return tile;
            } else if (other_app_id.len == 0 or !std.mem.eql(u8, other_app_id, window_app_id)) {
                fallback = fallback orelse tile;
            }
        }
        return fallback;
    }

    /// Before that, a workspace rule of the user can still move the window.
    fn isLaidOut(self: Launch, round: Allocator, window: []const u8) !bool {
        for (try self.wmcr.workspaces(round)) |workspace| {
            if (workspace.find(window)) |placed| return placed.width != null;
        }
        return false;
    }

    fn home(self: Launch, round: Allocator) !Wmcr.Workspace {
        for (try self.wmcr.workspaces(round)) |workspace| if (workspace.id == self.workspace) return workspace;
        return error.WorkspaceClosed;
    }

    fn do(self: Launch, round: Allocator, args: []const []const u8) !void {
        _ = self.wmcr.send(round, args) catch |err| switch (err) {
            error.Refused => {},
            else => return err,
        };
    }

    /// Every wmcr command acts on the current workspace, so this visits ours when the user left it.
    fn place(self: Launch, round: Allocator, tile: *const Tile) !void {
        const workspaces = try self.wmcr.workspaces(round);
        const target = for (workspaces) |workspace| {
            if (workspace.id == self.workspace) break workspace;
        } else return error.WorkspaceClosed;
        const window = tile.window.?;
        var here = workspaces[0].id;
        for (workspaces) |workspace| {
            if (workspace.id == target.id or workspace.find(window) == null) continue;
            if (workspace.id != here) try self.do(round, &.{ "workspace", "switch", workspace.name });
            here = workspace.id;
            try self.do(round, &.{ "window", "detach", window });
        }
        if (here != target.id) try self.do(round, &.{ "workspace", "switch", target.name });

        try self.move(round, tile, target);
        try self.resize(round);
        const focused = self.tiles[self.focus].window orelse window;
        try self.do(round, &.{ "window", "focus", focused });

        if (workspaces[0].id != target.id) try self.do(round, &.{ "workspace", "switch", workspaces[0].name });
    }

    fn move(self: Launch, round: Allocator, tile: *const Tile, workspace: Wmcr.Workspace) !void {
        const window = tile.window.?;
        const neighbor = self.neighborOf(tile, workspace) orelse {
            return self.do(round, &.{ "window", "attach", window });
        };
        try self.do(round, &.{ "window", "detach", window });
        try self.do(round, &.{ "window", "focus", neighbor.window.? });
        try self.do(round, &.{ "window", "attach", window });
        if (neighbor.column < tile.column) return;

        // The next commands act on the focused window, which is another one if this one closed.
        const focused = (try self.home(round)).focused_window orelse return;
        if (!std.mem.eql(u8, focused, window)) return;
        try self.do(round, &.{ "window", "merge", "left" });
        if (neighbor.column > tile.column) return self.do(round, &.{ "window", "split", "left" });

        var last = self.tiles.len;
        while (last > 0) {
            last -= 1;
            const below = &self.tiles[last];
            if (below == tile) return;
            if (below.column != tile.column or !isIn(below, workspace)) continue;
            try self.do(round, &.{ "window", "swap", window, below.window.? });
        }
    }

    /// A window of the same column, else of the closest one before, else of the closest one after.
    fn neighborOf(self: Launch, tile: *const Tile, workspace: Wmcr.Workspace) ?*const Tile {
        var best: ?*const Tile = null;
        for (self.tiles) |*other| {
            if (other == tile or !isIn(other, workspace)) continue;
            if (other.column == tile.column) return other;
            if (other.column < tile.column or best == null) best = other;
        }
        return best;
    }

    fn isIn(tile: *const Tile, workspace: Wmcr.Workspace) bool {
        return workspace.find(tile.window orelse return false) != null;
    }

    fn resize(self: Launch, round: Allocator) !void {
        const workspace = try self.home(round);
        for (self.tiles) |*tile| {
            if (!isIn(tile, workspace)) continue;
            try self.do(round, &.{ "window", "focus", tile.window.? });
            try self.do(round, &.{ "window", "resize", "width", try std.fmt.allocPrint(round, "{d}%", .{tile.width}) });
            try self.do(round, &.{ "window", "resize", "height", try std.fmt.allocPrint(round, "{d}%", .{tile.height}) });
        }
    }
};

/// Null while the process runs.
fn exitedWell(process: i32) ?bool {
    var status: i32 = undefined;
    const result = linux.waitpid(process, &status, linux.W.NOHANG);
    if (linux.errno(result) != .SUCCESS) return true;
    return if (result == 0) null else status == 0;
}

fn testArena() std.heap.ArenaAllocator {
    return .init(std.testing.allocator);
}

test "the title picks a window among those of one process" {
    const windows = [_]Wmcr.Window{
        .{ .id = "shell", .app_id = null, .title = null, .unreliable_pid = 7, .workspaces = &.{} },
        .{ .id = "fix", .app_id = null, .title = "✳ Fix login", .unreliable_pid = 7, .workspaces = &.{} },
        .{ .id = "docs", .app_id = null, .title = "◑ Write docs", .unreliable_pid = 7, .workspaces = &.{} },
        .{ .id = "docs too", .app_id = null, .title = "✳ Write docs", .unreliable_pid = 7, .workspaces = &.{} },
        .{ .id = "alone", .app_id = null, .title = "vi", .unreliable_pid = 8, .workspaces = &.{} },
    };
    try std.testing.expectEqualStrings("fix", (try windowOf(&windows, 7, "Fix login")).?.id);
    try std.testing.expectEqualStrings("alone", (try windowOf(&windows, 8, "Fix login")).?.id);
    try std.testing.expectEqual(null, try windowOf(&windows, 9, "Fix login"));
    for ([_][]const u8{ "Write docs", "Other", "" }) |title| {
        try std.testing.expectError(error.WindowAmbiguous, windowOf(&windows, 7, title));
    }
}

test "the slot is the lowest number that starts no workspace name" {
    try std.testing.expectEqual(1, freeSlot(&.{}));
    try std.testing.expectEqual(1, freeSlot(&.{ "main", "2 docs", "12 old" }));
    try std.testing.expectEqual(3, freeSlot(&.{ "2 docs", "1", "4 x" }));
}

test "a workspace is named after its slot and folder" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("2 my app", try workspaceName(a, "/home/me/my app", &.{"1 main"}));
    try std.testing.expectEqualStrings("1 a b\u{fffd}", try workspaceName(a, "/a\nb\xff", &.{}));
    try std.testing.expectEqualStrings("1 workspace", try workspaceName(a, "/", &.{}));
}

test "values stay whole arguments, whatever they contain" {
    var arena = testArena();
    defer arena.deinit();
    const config: Config = .{ .terminal = &.{ "term", "--dir={folder}", "-e", "sh", "-c", "{command}" }, .browser = &.{ "web", "{url}" }, .terminal_app_id = "", .browser_app_id = "" };
    const layout: types.Layout = .{ .columns = &.{.{ .tiles = &.{
        .{ .command = .{ .run = "echo '{folder}' ; ls" } },
        .{ .command = .{ .open = "http://x/?a=1&b={command}" } },
    } }} };
    const tiles = try plan(arena.allocator(), layout, "/");
    const run = try arguments(arena.allocator(), config, "/a {command}; b", tiles[0]);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "term", "--dir=/a {command}; b", "-e", "sh", "-c", "echo '{folder}' ; ls" }), run);
    const web = try arguments(arena.allocator(), config, "/a", tiles[1]);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "web", "http://x/?a=1&b={command}" }), web);
}

test "sizes that are not given share what is left" {
    try std.testing.expectEqual(50, share(&.{ 50, null, null }, 0));
    try std.testing.expectEqual(25, share(&.{ 50, null, null }, 2));
    try std.testing.expectEqual(65, share(&.{ null, 35 }, 0));
}

test "a new Claude gets a session, in front of its own arguments" {
    var arena = testArena();
    defer arena.deinit();
    const id = newSessionId(std.testing.io);
    try std.testing.expect(Records.isSessionId(&id));
    var tile: Tile = .{ .column = 0, .width = 100, .height = 100, .folder = "/", .what = .{ .command = .{ .run = "claude \"fix it\"" } } };
    try std.testing.expect(isNewClaude(tile.what.command));
    try tile.startClaude(arena.allocator(), "ID");
    try std.testing.expectEqualStrings("claude --session-id ID \"fix it\"", tile.command_line.?);
    try std.testing.expect(!isNewClaude(.{ .run = "claude --resume=x" }));
    try std.testing.expect(!isNewClaude(.{ .run = "claude -c" }));
    try std.testing.expect(!isNewClaude(.{ .run = "claudette" }));
    try std.testing.expect(!isNewClaude(.{ .open = "claude" }));
}

test "resuming only the conversation keeps its recorded windows" {
    const io = std.testing.io;
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var environ: Environ.Map = .init(arena);
    try environ.put("XDG_STATE_HOME", folder);
    const records: Records = try .init(arena, io, &environ);

    const id = "11111111-1111-4111-8111-111111111111";
    const layout: types.Layout = .{ .columns = &.{
        .{ .tiles = &.{.{ .command = .{ .run = "claude" }, .session_id = id }} },
        .{ .tiles = &.{.{ .command = .{ .run = "npm run dev" } }} },
    } };
    try records.save(arena, .{ .folder = folder, .layout = layout });

    try environ.put("TERMINAL", "term");
    const without_wmcr = @"resume"(std.testing.allocator, io, &environ, try .fromEnviron(arena, &environ), .{
        .conversation = .{ .session_id = id, .title = "", .folder = folder, .folder_exists = true, .last_used = 0 },
        .layout = .claude_only,
    });
    try std.testing.expectError(error.WaylandDisplayNotSet, without_wmcr);
    try std.testing.expectEqualDeep(layout, records.layoutFor(arena, id).?);
}

test "a window of a shared process goes to a tile that handed over" {
    const own = linux.getpid();
    var tiles = [_]Tile{
        .{ .column = 0, .width = 50, .height = 100, .folder = "/", .what = .{ .command = .{ .run = "a" } }, .process = own, .state = .found },
        .{ .column = 1, .width = 50, .height = 100, .folder = "/", .what = .{ .command = .{ .run = "b" } }, .process = std.math.maxInt(i32) },
    };
    var launch: Launch = .{
        .io = std.testing.io,
        .wmcr = .{ .io = std.testing.io, .path = "" },
        .config = .{ .terminal = &.{}, .terminal_app_id = "foot", .browser = &.{}, .browser_app_id = "" },
        .tiles = &tiles,
        .focus = 0,
        .known = &.{},
        .started = 0,
        .workspace = 1,
    };
    const window: Wmcr.Window = .{ .id = "w", .app_id = "foot", .title = null, .unreliable_pid = own, .workspaces = &.{} };
    try std.testing.expectEqual(null, launch.tileOf(window));
    tiles[1].state = .handed_over;
    try std.testing.expectEqual(&tiles[1], launch.tileOf(window).?);
}

test "the app id of a window picks its tile before the tiles that match any" {
    const Case = struct {
        terminal: []const u8 = "",
        browser: []const u8 = "",
        window: ?[]const u8,
        /// Two tiles that open a page, above two that run a command.
        states: [4]Tile.State = @splat(.handed_over),
        older: bool = false,
        expected: ?usize,
    };
    for ([_]Case{
        .{ .terminal = "foot", .window = "foot", .expected = 2 },
        .{ .terminal = "foot", .window = "firefox", .expected = 0 },
        .{ .terminal = "foot", .window = null, .expected = 0 },
        .{ .terminal = "foot", .window = "foot", .states = .{ .handed_over, .handed_over, .found, .handed_over }, .expected = 3 },
        .{ .terminal = "foot", .window = "foot", .states = .{ .handed_over, .handed_over, .found, .found }, .expected = null },
        .{ .terminal = "foot", .window = "foot", .states = .{ .handed_over, .handed_over, .expected, .planned }, .expected = null },
        .{ .terminal = "foot", .window = "foot", .states = @splat(.expected), .older = true, .expected = 2 },
        .{ .terminal = "foot", .window = "firefox", .states = @splat(.expected), .expected = null },
        .{ .browser = "firefox", .window = "firefox", .expected = 0 },
        .{ .browser = "firefox", .window = "foot", .expected = 2 },
        .{ .browser = "firefox", .window = null, .expected = 2 },
        .{ .browser = "firefox", .window = "firefox", .states = .{ .found, .found, .handed_over, .handed_over }, .expected = null },
        .{ .terminal = "foot", .browser = "firefox", .window = "mpv", .expected = null },
        .{ .terminal = "foot", .browser = "firefox", .window = null, .expected = null },
        .{ .window = "foot", .expected = 0 },
        .{ .window = null, .states = .{ .found, .expected, .handed_over, .handed_over }, .expected = 2 },
    }) |case| {
        var tiles: [4]Tile = undefined;
        for (&tiles, case.states, 0..) |*tile, state, i| tile.* = .{
            .column = 0,
            .width = 100,
            .height = 25,
            .folder = "/",
            .what = .{ .command = if (i < 2) .{ .open = "url" } else .{ .run = "a" } },
            .state = state,
        };
        var launch: Launch = .{
            .io = std.testing.io,
            .wmcr = .{ .io = std.testing.io, .path = "" },
            .config = .{ .terminal = &.{}, .terminal_app_id = case.terminal, .browser = &.{}, .browser_app_id = case.browser },
            .tiles = &tiles,
            .focus = 0,
            .known = &.{},
            .started = if (case.older) std.math.maxInt(u64) else 0,
            .workspace = 1,
        };
        const tile = launch.tileOf(.{ .id = "w", .app_id = case.window, .title = null, .unreliable_pid = linux.getpid(), .workspaces = &.{} });
        try std.testing.expectEqual(if (case.expected) |i| &tiles[i] else null, tile);
    }
}

test "resuming keeps options, launch folder and conversations that are open" {
    const io = std.testing.io;
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var environ: Environ.Map = .init(arena);
    try environ.put("HOME", root);
    try environ.put("XDG_STATE_HOME", root);

    const chosen = "11111111-1111-4111-8111-111111111111";
    const other = "22222222-2222-4222-8222-222222222222";
    const layout: types.Layout = .{ .columns = &.{.{ .tiles = &.{
        .{ .command = .{ .run = "claude --model opus \"fix it\"" }, .session_id = chosen },
        .{ .command = .{ .run = "claude" }, .session_id = other },
        .{ .command = .{ .run = "npm run dev" } },
    } }} };
    const records: Records = try .init(arena, io, &environ);
    try records.save(arena, .{ .folder = root, .layout = layout });
    try tmp.dir.createDirPath(io, ".claude/sessions");
    const pid = linux.getpid();
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/sessions/1.json", .data = try std.fmt.allocPrint(
        arena,
        "{{\"sessionId\":\"{s}\",\"pid\":{d},\"procStart\":\"{d}\"}}",
        .{ other, pid, Process.read(io, pid).?.started },
    ) });

    const conversation: types.Conversation = .{ .session_id = chosen, .title = "", .folder = "/worktree", .folder_exists = false, .last_used = 0 };
    const all = try planResume(arena, io, &environ, .{ .conversation = conversation, .layout = layout });
    try std.testing.expectEqualStrings(root, all.folder);
    try std.testing.expectEqualStrings("claude --resume " ++ chosen ++ " --model opus", all.tiles[0].command_line.?);
    try std.testing.expectEqualStrings("/worktree", all.tiles[0].folder);
    try std.testing.expectEqual(.already_open, all.tiles[1].state);
    try std.testing.expectEqualStrings(root, all.tiles[2].folder);

    const alone = try planResume(arena, io, &environ, .{ .conversation = conversation, .layout = .claude_only });
    try std.testing.expectEqualStrings("claude --resume " ++ chosen ++ " --model opus", alone.tiles[0].command_line.?);
}

test "each resumed conversation runs in its own folder" {
    const io = std.testing.io;
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var environ: Environ.Map = .init(arena);
    try environ.put("HOME", root);
    try environ.put("XDG_STATE_HOME", root);
    try environ.put("CLAUDE_CONFIG_DIR", "");

    const chosen = "11111111-1111-4111-8111-111111111111";
    const moved = "22222222-2222-4222-8222-222222222222";
    const silent = "33333333-3333-4333-8333-333333333333";
    const only_shell = "44444444-4444-4444-8444-444444444444";
    const layout: types.Layout = .{ .columns = &.{.{ .tiles = &.{
        .{ .command = .{ .run = "claude" }, .session_id = chosen },
        .{ .command = .{ .run = "claude" }, .session_id = moved },
        .{ .command = .{ .run = "claude" }, .session_id = silent },
        .{ .command = .{ .run = "claude" }, .session_id = only_shell },
        .{ .command = .{ .run = "npm run dev" } },
    } }} };
    const records: Records = try .init(arena, io, &environ);
    try records.save(arena, .{ .folder = root, .layout = layout });
    try tmp.dir.createDirPath(io, ".claude/projects/-gone-tree");
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/projects/-gone-tree/" ++ moved ++ ".jsonl", .data =
        \\{"type":"user","cwd":"/gone","message":{"content":"a"}}
        \\{"type":"user","cwd":"/gone/tree","message":{"content":"b"}}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".claude/projects/-gone-tree/" ++ only_shell ++ ".jsonl", .data =
        \\{"type":"user","cwd":"/gone/tree","message":{"content":"<bash-input>ls</bash-input>"}}
    });

    const conversation: types.Conversation = .{ .session_id = chosen, .title = "", .folder = "/worktree", .folder_exists = false, .last_used = 0 };
    const resumed = try planResume(arena, io, &environ, .{ .conversation = conversation, .layout = layout });
    const expected = [_]struct { []const u8, ?[]const u8 }{
        .{ "/worktree", "claude --resume " ++ chosen },
        .{ "/gone/tree", "claude --resume " ++ moved },
        .{ root, "claude --session-id " ++ silent },
        .{ "/gone/tree", "claude --resume " ++ only_shell },
        .{ root, null },
    };
    for (expected, resumed.tiles) |want, tile| {
        try std.testing.expectEqualDeep(want[1], tile.command_line);
        try std.testing.expectEqualStrings(want[0], tile.folder);
    }
}

test "a tile starts even when its folder is gone" {
    const io = std.testing.io;
    var arena_state = testArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const environ: Environ.Map = .init(arena);
    const folder = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "gone/tree" });
    var tile: Tile = .{ .column = 0, .width = 100, .height = 100, .folder = folder, .what = .{ .command = .{ .run = "claude" } } };
    try spawn(arena, io, &environ, .{ .terminal = &.{"true"}, .terminal_app_id = "", .browser = &.{}, .browser_app_id = "" }, &tile);
    while (exitedWell(tile.process.?) == null) try io.sleep(.fromMilliseconds(1), .awake);
    try std.testing.expect(folders.isDirectory(io, folder));
}

test "only command windows need a terminal" {
    var arena = testArena();
    defer arena.deinit();
    const environ: Environ.Map = .init(arena.allocator());
    const config: Config = try .fromEnviron(arena.allocator(), &environ);
    const web: types.Layout = .{ .columns = &.{.{ .tiles = &.{.{ .command = .{ .open = "http://x" } }} }} };
    try requireTerminal(config, try plan(arena.allocator(), web, "/"));
    const outcome: types.Outcome.Start = .{ .folder = .{ .path = "/" }, .layout = .claude_only };
    try std.testing.expectError(error.TerminalNotSet, start(std.testing.allocator, std.testing.io, &environ, config, outcome));
}

test "a tile starts after the window of the one before, or when that is overdue" {
    var arena = testArena();
    defer arena.deinit();
    const layout: types.Layout = .{ .columns = &.{.{ .tiles = &.{
        .{ .command = .{ .run = "a" } },
        .{ .command = .{ .run = "b" } },
        .{ .command = .{ .run = "c" } },
    } }} };
    const tiles = try plan(arena.allocator(), layout, "/");
    try std.testing.expectEqual(&tiles[0], nextTile(tiles, false).?);
    for ([_]Tile.State{ .expected, .handed_over }) |state| {
        tiles[0].state = state;
        try std.testing.expectEqual(null, nextTile(tiles, false));
        try std.testing.expectEqual(&tiles[1], nextTile(tiles, true).?);
    }
    for ([_]Tile.State{ .found, .failed, .already_open }) |state| {
        tiles[0].state = state;
        try std.testing.expectEqual(&tiles[1], nextTile(tiles, false).?);
    }
    tiles[1].state = .already_open;
    try std.testing.expectEqual(&tiles[2], nextTile(tiles, false).?);
    tiles[2].state = .expected;
    try std.testing.expectEqual(null, nextTile(tiles, true));
}

test "the program name cannot fake the fields of a process" {
    const process = Process.parse("7 (a) R 1 (b) S 42 7 7 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 9001 0 0").?;
    try std.testing.expectEqual(42, process.parent);
    try std.testing.expectEqual(9001, process.started);
}
