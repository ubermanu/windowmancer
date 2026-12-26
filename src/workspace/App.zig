//! Connects the screens to the data and to the launcher.
const App = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const Config = @import("Config.zig");
const NewScreen = @import("NewScreen.zig");
const Records = @import("Records.zig");
const ResumeScreen = @import("ResumeScreen.zig");
const Surface = @import("Surface.zig");
const Transcripts = @import("Transcripts.zig");
const folders = @import("folders.zig");
const launch = @import("launch.zig");
const layout_file = @import("layout_file.zig");
const theme = @import("theme.zig");
const types = @import("types.zig");

arena: Allocator,
io: std.Io,
environ: *const std.process.Environ.Map,
config: Config,
records: Records,
transcripts: *Transcripts,
home: []const u8,
all_folders: []const types.Folder = &.{},
/// The conversations that `all_folders` was made from.
listed: ?[]const types.Conversation = null,

pub fn new(init: std.process.Init) !void {
    var app: App = try .open(init);
    defer app.transcripts.destroy();
    var screen: NewScreen = .init(init.gpa, .{
        .context = &app,
        .default_layout = types.Layout.default,
        .folders = findFolders,
        .layout = folderLayout,
    }, app.look());
    defer screen.deinit();
    try app.show(init, &screen, "windowmancer-new");
}

/// `path` may be relative.
pub fn newIn(init: std.process.Init, path: []const u8) !void {
    const arena = init.arena.allocator();
    const folder = std.Io.Dir.cwd().realPathFileAlloc(init.io, path, arena) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.FolderNotFound,
        else => return err,
    };
    if (!folders.isDirectory(init.io, folder)) return error.FolderNotFound;
    const found = layout_file.load(arena, init.io, init.environ_map, folder) catch |err| {
        if (try layout_file.problem(arena, init.io, folder)) |problem| std.log.warn("{s}/.wmcr.kdl, {s}", .{ folder, problem });
        return err;
    };
    if (found.origin == .untrusted) return error.LayoutNotAllowed;
    const config: Config = try .fromEnviron(arena, init.environ_map);
    try launch.start(init.gpa, init.io, init.environ_map, config, .{ .folder = .{ .path = folder }, .layout = found.layout });
}

pub fn resumeId(init: std.process.Init, session_id: []const u8) !void {
    const arena = init.arena.allocator();
    const conversation = try Transcripts.readConversation(init.gpa, arena, init.io, init.environ_map, session_id) orelse return error.ConversationNotFound;
    if (conversation.open_pid != null) return launch.goTo(init.gpa, init.io, init.environ_map, conversation);
    const records: Records = try .init(arena, init.io, init.environ_map);
    const layout = records.layoutFor(arena, session_id) orelse types.Layout.claude_only;
    const config: Config = try .fromEnviron(arena, init.environ_map);
    try launch.@"resume"(init.gpa, init.io, init.environ_map, config, .{ .conversation = conversation, .layout = layout });
}

pub fn @"resume"(init: std.process.Init) !void {
    var app: App = try .open(init);
    defer app.transcripts.destroy();
    var screen: ResumeScreen = .init(init.gpa, .{
        .context = &app,
        .conversations = conversations,
        .find = findConversations,
        .messages = messages,
        .loading = loading,
        .refresh = refresh,
        .layout = conversationLayout,
    }, app.look());
    defer screen.deinit();
    try app.show(init, &screen, "windowmancer-resume");
}

fn open(init: std.process.Init) !App {
    const arena = init.arena.allocator();
    return .{
        .arena = arena,
        .io = init.io,
        .environ = init.environ_map,
        .config = try .fromEnviron(arena, init.environ_map),
        .records = try .init(arena, init.io, init.environ_map),
        .home = init.environ_map.get("HOME") orelse return error.HomeNotSet,
        .transcripts = try .create(init.gpa, init.io, init.environ_map),
    };
}

fn show(self: *App, init: std.process.Init, screen: anytype, namespace: [:0]const u8) !void {
    try Surface.run(init.gpa, self.io, self.environ, screen, .{ .namespace = namespace, .wake_fd = self.transcripts.wake_fd });
    switch (screen.outcome) {
        .cancelled => {},
        .start => |start| try launch.start(init.gpa, self.io, self.environ, self.config, start),
        .@"resume" => |chosen| try launch.@"resume"(init.gpa, self.io, self.environ, self.config, chosen),
        .go_to => |conversation| try launch.goTo(init.gpa, self.io, self.environ, conversation),
    }
}

fn look(self: *const App) theme.Look {
    const now = std.Io.Clock.real.now(self.io).toSeconds();
    return .{
        .accent = .{ .r = 0x00, .g = 0x78, .b = 0xd4 },
        .terminal_app_id = self.config.terminal_app_id,
        .browser_app_id = self.config.browser_app_id,
        .home = self.home,
        .clock = .{ .now = now, .utc_offset = utcOffset(now) },
        .short = short,
    };
}

fn short(arena: Allocator, path: []const u8, home: []const u8) Allocator.Error![]const u8 {
    return folders.short(arena, path, home);
}

fn from(context: *anyopaque) *App {
    return @ptrCast(@alignCast(context));
}

fn findFolders(context: *anyopaque, arena: Allocator, query: []const u8) Allocator.Error![]const types.Folder {
    const self = from(context);
    self.transcripts.refresh();
    const latest = self.transcripts.conversations();
    if (self.listed == null or self.listed.?.ptr != latest.ptr) {
        self.all_folders = folders.list(self.arena, self.io, self.environ, latest) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        self.listed = latest;
    }
    return folders.find(arena, self.all_folders, query, self.home);
}

fn folderLayout(context: *anyopaque, arena: Allocator, folder: types.Folder) NewScreen.Found {
    const self = from(context);
    const found = layout_file.load(arena, self.io, self.environ, folder.path) catch |err| {
        const problem = layout_file.problem(arena, self.io, folder.path) catch null;
        return .{ .broken = problem orelse @errorName(err) };
    };
    return .{ .layout = found };
}

fn conversations(context: *anyopaque) []const types.Conversation {
    return from(context).transcripts.conversations();
}

fn findConversations(context: *anyopaque, arena: Allocator, query: []const u8) Allocator.Error![]const types.Match {
    return from(context).transcripts.find(arena, query);
}

fn messages(context: *anyopaque, session_id: []const u8) []const types.Message {
    return from(context).transcripts.messages(session_id);
}

fn loading(context: *anyopaque) bool {
    return from(context).transcripts.loading();
}

fn refresh(context: *anyopaque) void {
    from(context).transcripts.refresh();
}

fn conversationLayout(context: *anyopaque, arena: Allocator, conversation: types.Conversation) ?types.Layout {
    return from(context).records.layoutFor(arena, conversation.session_id);
}

const Tm = extern struct {
    fields: [9]c_int,
    utc_offset: c_long,
    zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(time: *const i64, result: *Tm) ?*Tm;

fn utcOffset(now: i64) i32 {
    var tm: Tm = undefined;
    return if (localtime_r(&now, &tm)) |local| @intCast(local.utc_offset) else 0;
}
