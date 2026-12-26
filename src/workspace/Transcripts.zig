//! Past Claude Code conversations, read from its session files.
const Transcripts = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const log = std.log.scoped(.transcripts);

const Records = @import("Records.zig");
const cache = @import("cache.zig");
const fold = @import("fold.zig");
const folders = @import("folders.zig");
const transcript = @import("transcript.zig");
const types = @import("types.zig");
const Transcript = transcript.Transcript;

const publish_interval_ms = 200;

gpa: Allocator,
io: std.Io,
/// Everything handed out lives here until `destroy`. Each file is read at most once.
arena: std.heap.ArenaAllocator,
config_dir: []const u8,
cache_path: []const u8,
home: []const u8,
/// Readable when `refresh` has something to do. The owner empties it.
wake_fd: std.posix.fd_t,
thread: std.Thread,
current: *const Snapshot,
pending: std.atomic.Value(?*const Snapshot) = .init(null),
finished: std.atomic.Value(bool) = .init(false),
stop: std.atomic.Value(bool) = .init(false),

const Snapshot = struct {
    conversations: []const types.Conversation,
    /// Same order as `conversations`.
    messages: []const []const types.Message,
};

/// `gpa` must be thread-safe.
pub fn create(gpa: Allocator, io: std.Io, environ: *const std.process.Environ.Map) !*Transcripts {
    const self = try gpa.create(Transcripts);
    errdefer gpa.destroy(self);
    self.* = .{
        .gpa = gpa,
        .io = io,
        .arena = .init(gpa),
        .config_dir = undefined,
        .cache_path = undefined,
        .home = undefined,
        .wake_fd = undefined,
        .thread = undefined,
        .current = undefined,
    };
    errdefer self.arena.deinit();
    const arena = self.arena.allocator();
    self.home = try arena.dupe(u8, environ.get("HOME") orelse "");
    self.config_dir = try configDir(arena, environ);
    self.cache_path = try cachePath(arena, environ);

    const cached: []Transcript = cache.load(arena, io, self.cache_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => &.{},
    };
    self.current = try self.snapshot(cached);

    const fd = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(fd) != .SUCCESS) return error.EventFd;
    self.wake_fd = @intCast(fd);
    errdefer _ = linux.close(self.wake_fd);
    self.thread = try .spawn(.{}, work, .{ self, cached });
    return self;
}

pub fn destroy(self: *Transcripts) void {
    self.stop.store(true, .monotonic);
    self.thread.join();
    _ = linux.close(self.wake_fd);
    self.arena.deinit();
    self.gpa.destroy(self);
}

pub fn refresh(self: *Transcripts) void {
    if (self.pending.swap(null, .acquire)) |latest| self.current = latest;
}

/// False once `conversations` is complete.
pub fn loading(self: *const Transcripts) bool {
    return !self.finished.load(.acquire) or self.pending.load(.monotonic) != null;
}

/// Latest first.
pub fn conversations(self: *const Transcripts) []const types.Conversation {
    return self.current.conversations;
}

/// Oldest first.
pub fn messages(self: *const Transcripts, session_id: []const u8) []const types.Message {
    for (self.current.conversations, self.current.messages) |conversation, said| {
        if (std.mem.eql(u8, conversation.session_id, session_id)) return said;
    }
    return &.{};
}

/// Conversations whose title, folder or messages contain the query, latest first.
pub fn find(self: *const Transcripts, arena: Allocator, query: []const u8) ![]types.Match {
    const needle = std.mem.trim(u8, query, &std.ascii.whitespace);
    var matches: std.ArrayList(types.Match) = .empty;
    for (self.current.conversations, self.current.messages) |conversation, said| {
        if (contains(conversation.title, needle)) {
            try matches.append(arena, .{ .conversation = conversation });
            continue;
        }
        const message = for (said) |message| {
            if (contains(message.text, needle)) break message.text;
        } else null;
        if (message != null or contains(try folders.short(arena, conversation.folder, self.home), needle)) {
            try matches.append(arena, .{ .conversation = conversation, .said = message });
        }
    }
    return matches.items;
}

fn contains(text: []const u8, needle: []const u8) bool {
    return fold.find(text, needle) != null;
}

fn directory(arena: Allocator, environ: *const std.process.Environ.Map, name: []const u8, default: []const u8) ![]const u8 {
    const value = environ.get(name) orelse "";
    if (value.len > 0) return arena.dupe(u8, value);
    return std.fs.path.join(arena, &.{ environ.get("HOME") orelse "/", default });
}

pub fn configDir(arena: Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    return directory(arena, environ, "CLAUDE_CONFIG_DIR", ".claude");
}

fn cachePath(arena: Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    return std.fs.path.join(arena, &.{ try directory(arena, environ, "XDG_CACHE_HOME", ".cache"), "windowmancer", "transcripts" });
}

/// As its file is now, without reading the others. Null when the resume screen would not list it.
pub fn readConversation(gpa: Allocator, arena: Allocator, io: std.Io, environ: *const std.process.Environ.Map, session_id: []const u8) !?types.Conversation {
    if (!Records.isSessionId(session_id)) return null;
    const session = try readSession(gpa, arena, io, environ, session_id) orelse return null;
    if (!isListed(session)) return null;
    var running = try runningSessions(gpa, arena, io, try configDir(arena, environ));
    defer running.deinit(gpa);
    return conversationOf(io, session, running);
}

/// Null when the session has no file. Only the path is sure to be set.
pub fn readSession(gpa: Allocator, arena: Allocator, io: std.Io, environ: *const std.process.Environ.Map, session_id: []const u8) !?Transcript {
    const root = try std.fs.path.join(arena, &.{ try configDir(arena, environ), "projects" });
    var projects = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return null;
    defer projects.close(io);
    var latest: ?Transcript = null;
    var names = projects.iterate();
    while (try names.next(io)) |project| {
        const name = try std.fmt.allocPrint(arena, "{s}/{s}.jsonl", .{ project.name, session_id });
        const stat = projects.statFile(io, name, .{}) catch continue;
        const mtime = std.math.lossyCast(i64, stat.mtime.nanoseconds);
        if (latest) |other| if (other.mtime >= mtime) continue;
        latest = .{ .path = try std.fs.path.join(arena, &.{ root, name }), .size = stat.size, .mtime = mtime };
    }
    const file = latest orelse return null;
    const cached: []const Transcript = cache.load(arena, io, try cachePath(arena, environ)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => &.{},
    };
    for (cached) |entry| {
        if (entry.size == file.size and entry.mtime == file.mtime and std.mem.eql(u8, entry.path, file.path)) return entry;
    }
    const never: std.atomic.Value(bool) = .init(false);
    return transcript.read(gpa, arena, io, file, &never) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => file,
    };
}

fn work(self: *Transcripts, cached: []const Transcript) void {
    self.update(cached) catch |err| log.warn("cannot read the conversations: {t}", .{err});
    self.finished.store(true, .release);
    self.wake();
}

fn update(self: *Transcripts, cached: []const Transcript) !void {
    const files = try self.listFiles();
    var known: std.StringHashMapUnmanaged(Transcript) = .empty;
    defer known.deinit(self.gpa);
    for (cached) |entry| try known.put(self.gpa, entry.path, entry);

    const transcripts = try self.arena.allocator().alloc(Transcript, files.len);
    for (files, transcripts) |file, *entry| entry.* = known.get(file.path) orelse .{ .path = file.path };

    var changed = files.len != cached.len;
    var published: std.Io.Timestamp = .now(self.io, .awake);
    for (files, transcripts) |file, *entry| {
        if (entry.size == file.size and entry.mtime == file.mtime) continue;
        const latest = transcript.read(self.gpa, self.arena.allocator(), self.io, file, &self.stop) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        entry.* = latest orelse break;
        changed = true;
        if (published.untilNow(self.io, .awake).toMilliseconds() < publish_interval_ms) continue;
        try self.publish(transcripts);
        self.wake();
        published = .now(self.io, .awake);
    }
    try self.publish(transcripts);
    if (changed) cache.save(self.gpa, self.io, self.cache_path, transcripts) catch |err| log.warn("cannot write the cache: {t}", .{err});
}

fn publish(self: *Transcripts, transcripts: []const Transcript) !void {
    self.pending.store(try self.snapshot(transcripts), .release);
}

fn wake(self: *Transcripts) void {
    const one: u64 = 1;
    _ = linux.write(self.wake_fd, std.mem.asBytes(&one), @sizeOf(u64));
}

/// The session files with their size and mtime, latest first.
fn listFiles(self: *Transcripts) ![]Transcript {
    const io = self.io;
    const arena = self.arena.allocator();
    var files: std.ArrayList(Transcript) = .empty;
    const root = try std.fs.path.join(arena, &.{ self.config_dir, "projects" });
    var projects = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return files.items,
        else => return err,
    };
    defer projects.close(io);
    var project_names = projects.iterate();
    while (try project_names.next(io)) |project| {
        var sessions = projects.openDir(io, project.name, .{ .iterate = true }) catch continue;
        defer sessions.close(io);
        var names = sessions.iterate();
        while (names.next(io) catch null) |file| {
            if (!std.mem.endsWith(u8, file.name, ".jsonl") or std.mem.startsWith(u8, file.name, "agent-")) continue;
            const stat = sessions.statFile(io, file.name, .{}) catch continue;
            if (stat.kind != .file) continue;
            try files.append(arena, .{
                .path = try std.fs.path.join(arena, &.{ root, project.name, file.name }),
                .size = stat.size,
                .mtime = std.math.lossyCast(i64, stat.mtime.nanoseconds),
            });
        }
    }
    std.mem.sortUnstable(Transcript, files.items, {}, struct {
        fn later(_: void, a: Transcript, b: Transcript) bool {
            return a.mtime > b.mtime;
        }
    }.later);
    return files.items;
}

fn snapshot(self: *Transcripts, transcripts: []const Transcript) !*const Snapshot {
    const arena = self.arena.allocator();
    var shown: std.ArrayList(Transcript) = .empty;
    defer shown.deinit(self.gpa);
    for (transcripts) |entry| {
        if (isListed(entry)) try shown.append(self.gpa, entry);
    }
    std.mem.sort(Transcript, shown.items, {}, struct {
        fn later(_: void, a: Transcript, b: Transcript) bool {
            return a.last_used > b.last_used;
        }
    }.later);

    var running = try runningSessions(self.gpa, arena, self.io, self.config_dir);
    defer running.deinit(self.gpa);
    const list = try arena.alloc(types.Conversation, shown.items.len);
    const said = try arena.alloc([]const types.Message, shown.items.len);
    for (shown.items, list, said) |entry, *conversation, *lines| {
        conversation.* = conversationOf(self.io, entry, running);
        lines.* = entry.messages;
    }
    const result = try arena.create(Snapshot);
    result.* = .{ .conversations = list, .messages = said };
    return result;
}

fn isListed(entry: Transcript) bool {
    return entry.messages.len > 0 and entry.folder.len > 0;
}

fn conversationOf(io: std.Io, entry: Transcript, running: std.StringHashMapUnmanaged(i32)) types.Conversation {
    return .{
        .session_id = entry.sessionId(),
        .title = entry.title,
        .folder = entry.folder,
        .folder_exists = folders.isDirectory(io, entry.folder),
        .last_used = entry.last_used,
        .open_pid = running.get(entry.sessionId()),
    };
}

/// The process of each open session. `gpa` owns the map, and `arena` its keys.
pub fn runningSessions(gpa: Allocator, arena: Allocator, io: std.Io, config_dir: []const u8) !std.StringHashMapUnmanaged(i32) {
    var running: std.StringHashMapUnmanaged(i32) = .empty;
    errdefer running.deinit(gpa);
    const root = try std.fs.path.join(arena, &.{ config_dir, "sessions" });
    var sessions = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return running;
    defer sessions.close(io);
    var names = sessions.iterate();
    while (names.next(io) catch null) |file| {
        if (!std.mem.endsWith(u8, file.name, ".json")) continue;
        const Session = struct { sessionId: []const u8, pid: i32, procStart: []const u8 };
        const text = sessions.readFileAlloc(io, file.name, arena, .limited(1 << 20)) catch continue;
        const session = std.json.parseFromSliceLeaky(Session, arena, text, .{ .ignore_unknown_fields = true }) catch continue;
        var buffer: [1024]u8 = undefined;
        const start = processStart(io, session.pid, &buffer) orelse continue;
        if (std.mem.eql(u8, start, session.procStart)) try running.put(gpa, session.sessionId, session.pid);
    }
    return running;
}

/// Field 22 of /proc/<pid>/stat. A new process with the same pid has another one.
fn processStart(io: std.Io, pid: i32, buffer: *[1024]u8) ?[]const u8 {
    var path_buffer: [32]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/stat", .{pid}) catch return null;
    const stat = std.Io.Dir.cwd().readFile(io, path, buffer) catch return null;
    // The name of the program, field 2, may hold spaces and parentheses.
    const after_name = std.mem.cutScalarLast(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, after_name[1], ' ');
    for (3..22) |_| _ = fields.next();
    return fields.next();
}

const testing = std.testing;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8,
    environ: std.process.Environ.Map,

    fn init(self: *Fixture) !void {
        self.arena = .init(testing.allocator);
        self.tmp = testing.tmpDir(.{});
        self.root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", self.arena.allocator());
        self.environ = .init(testing.allocator);
        try self.environ.put("HOME", self.root);
        try self.tmp.dir.createDirPath(testing.io, ".claude/projects/p");
        try self.tmp.dir.createDirPath(testing.io, ".claude/sessions");
    }

    fn deinit(self: *Fixture) void {
        self.environ.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn session(self: *Fixture, comptime id: []const u8, lines: []const []const u8) !void {
        try self.write(".claude/projects/p/" ++ id ++ ".jsonl", try std.mem.join(self.arena.allocator(), "\n", lines));
    }

    /// One prompt, so that the session is listed.
    fn prompt(self: *Fixture, text: []const u8, time: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(),
            \\{{"type":"user","cwd":"/gone/app","timestamp":"{s}","message":{{"role":"user","content":"{s}"}}}}
        , .{ time, text });
    }

    fn open(self: *Fixture) !*Transcripts {
        return create(testing.allocator, testing.io, &self.environ);
    }

    fn openLoaded(self: *Fixture) !*Transcripts {
        const transcripts = try self.open();
        errdefer transcripts.destroy();
        try finish(transcripts);
        return transcripts;
    }

    fn finish(transcripts: *Transcripts) !void {
        while (transcripts.loading()) {
            var fds = [_]std.posix.pollfd{.{ .fd = transcripts.wake_fd, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, 10_000) == 0) return error.NeverWoken;
            var count: [8]u8 = undefined;
            _ = try std.posix.read(transcripts.wake_fd, &count);
            transcripts.refresh();
        }
    }

    fn find(self: *Fixture, transcripts: *Transcripts, query: []const u8) ![]types.Match {
        return transcripts.find(self.arena.allocator(), query);
    }
};

const noon = "2026-01-02T12:00:00.000Z";

test "messages are what the user typed and what Claude answered" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.session("s", &.{
        \\{"type":"user","cwd":"/gone/app","message":{"content":"Build a boat"}}
        ,
        \\{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"hidden"}]}}
        ,
        \\{"type":"assistant","message":{"content":[{"type":"text","text":"With \"sails\"?"},{"type":"tool_use","name":"hidden","input":{}}]}}
        ,
        \\{"type":"user","message":{"content":[{"type":"tool_result","content":[{"type":"text","text":"hidden"}]}]}}
        ,
        \\{"type":"user","message":{"content":[{"type":"image","source":{}},{"type":"text","text":"Yes\n<system-reminder>hidden</system-reminder>"}]}}
        ,
        \\{"type":"attachment","attachment":{"type":"queued_command","commandMode":"prompt","prompt":"Typed while busy","origin":{"kind":"human"}}}
        ,
        \\{"type":"attachment","attachment":{"type":"queued_command","commandMode":"prompt","prompt":"hidden","isMeta":true,"origin":{"kind":"peer"}}}
        ,
        \\{"type":"attachment","attachment":{"type":"queued_command","commandMode":"task-notification","prompt":"hidden"}}
        ,
        \\{"type":"user","isMeta":true,"message":{"content":"hidden"}}
        ,
        \\{"type":"user","isSidechain":true,"message":{"content":"hidden"}}
        ,
        \\{"type":"user","isCompactSummary":true,"message":{"content":"hidden"}}
        ,
        \\{"type":"user","origin":{"kind":"task-notification"},"message":{"content":"hidden"}}
        ,
        \\{"type":"user","message":{"content":"<system-reminder>hidden</system-reminder>"}}
        ,
        \\{"type":"user","message":{"content":"<command-name>/clear</command-name>\n<command-args></command-args>"}}
        ,
        \\{"type":"user","message":{"content":"<command-message>plan</command-message>\n<command-name>/plan</command-name>\n<command-args>the trip</command-args>"}}
        ,
        \\{"type":"user","message":{"content":"<local-command-stdout>hidden</local-command-stdout>"}}
        ,
        \\{"type":"user","message":{"content":"<bash-input>hidden</bash-input>"}}
        ,
        \\{"type":"user","message":{"content":"[Request interrupted by user]"}}
        ,
        \\{"type":"assistant","message":{"model":"<synthetic>","content":[{"type":"text","text":"hidden"}]}}
        ,
        \\{"type":"system","content":"hidden"}
    });
    const transcripts = try fixture.openLoaded();
    defer transcripts.destroy();

    const expected = [_]types.Message{
        .{ .from = .user, .text = "Build a boat" },
        .{ .from = .claude, .text = "With \"sails\"?" },
        .{ .from = .user, .text = "Yes" },
        .{ .from = .user, .text = "Typed while busy" },
        .{ .from = .user, .text = "/plan the trip" },
    };
    try testing.expectEqualDeep(@as([]const types.Message, &expected), transcripts.messages("s"));
    try testing.expectEqual(0, transcripts.messages("unknown").len);
}

test "the title is the custom one, else the last from Claude, else the first prompt" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const first =
        \\{"type":"ai-title","aiTitle":"First"}
    ;
    const last =
        \\{"type":"ai-title","aiTitle":"Last"}
    ;
    try fixture.session("custom", &.{ try fixture.prompt("a", noon), "{\"type\":\"custom-title\",\"customTitle\":\"Mine\"}", last });
    try fixture.session("claude", &.{ first, try fixture.prompt("a", noon), last });
    try fixture.session("prompt", &.{try fixture.prompt("Fix it\\nplease", noon)});
    const transcripts = try fixture.openLoaded();
    defer transcripts.destroy();

    try testing.expectEqual(3, transcripts.conversations().len);
    for (transcripts.conversations()) |conversation| {
        const expected = switch (conversation.session_id[1]) {
            'u' => "Mine",
            'l' => "Last",
            else => "Fix it",
        };
        try testing.expectEqualStrings(expected, conversation.title);
    }
}

test "conversations are sorted by their last message, latest first" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.session("middle", &.{try fixture.prompt("b", "2026-01-02T00:00:00Z")});
    try fixture.session("latest", &.{ try fixture.prompt("c", "2026-01-01T00:00:00Z"), try fixture.prompt("c", "2026-01-03T00:00:00Z") });
    try fixture.session("oldest", &.{try fixture.prompt("a", "1970-01-01T00:01:05Z")});
    const transcripts = try fixture.openLoaded();
    defer transcripts.destroy();

    const list = transcripts.conversations();
    try testing.expectEqual(3, list.len);
    for ([_][]const u8{ "latest", "middle", "oldest" }, list) |id, conversation| try testing.expectEqualStrings(id, conversation.session_id);
    try testing.expectEqual(65, list[2].last_used);
}

test "broken lines, subagents and sessions without a prompt are skipped" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const good = try fixture.prompt("good", noon);
    try fixture.session("good", &.{ "", "not json", "{\"type\":\"user\",\"message\":7}", "[\"user\"]", "\"user\"", "{\"type\":\"user\",\"message\":{\"content\":\"\xff\"}}", good, good[0 .. good.len - 9] });
    try fixture.session("agent-1", &.{good});
    try fixture.session("silent", &.{"{\"type\":\"assistant\",\"cwd\":\"/gone\",\"message\":{\"content\":\"hi\"}}"});
    try fixture.session("empty", &.{});
    try fixture.tmp.dir.createDirPath(testing.io, ".claude/projects/p/good/subagents");
    try fixture.write(".claude/projects/p/good/subagents/x.jsonl", good);
    try fixture.write(".claude/projects/stray.jsonl", good);
    const transcripts = try fixture.openLoaded();
    defer transcripts.destroy();

    try testing.expectEqual(1, transcripts.conversations().len);
    try testing.expectEqual(1, transcripts.messages("good").len);
}

test "the folder is the one the session can be resumed from" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const name = try arena.dupe(u8, fixture.root);
    for (name) |*byte| if (!std.ascii.isAlphanumeric(byte.*)) {
        byte.* = '-';
    };
    const project = try std.fmt.allocPrint(arena, ".claude/projects/{s}", .{name});
    try fixture.tmp.dir.createDirPath(testing.io, project);
    const moved = try std.fmt.allocPrint(arena, "{s}\n{{\"type\":\"user\",\"cwd\":\"{s}\",\"message\":{{\"content\":\"b\"}}}}\n{s}", .{ try fixture.prompt("a", noon), fixture.root, try fixture.prompt("c", noon) });
    try fixture.write(try std.fmt.allocPrint(arena, "{s}/moved.jsonl", .{project}), moved);
    try fixture.session("gone", &.{try fixture.prompt("a", "2026-01-01T00:00:00Z")});
    const transcripts = try fixture.openLoaded();
    defer transcripts.destroy();

    const list = transcripts.conversations();
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings(fixture.root, list[0].folder);
    try testing.expect(list[0].folder_exists);
    try testing.expectEqualStrings("/gone/app", list[1].folder);
    try testing.expect(!list[1].folder_exists);
}

test "one conversation is read again when its file changed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const id = "11111111-1111-4111-8111-111111111111";
    const silent = "22222222-2222-4222-8222-222222222222";
    try fixture.session(id, &.{try fixture.prompt("before", noon)});
    try fixture.session(silent, &.{"{\"type\":\"user\",\"cwd\":\"/gone\",\"message\":{\"content\":\"<bash-input>ls</bash-input>\"}}"});
    (try fixture.openLoaded()).destroy();
    try fixture.session(id, &.{ try fixture.prompt("before", noon), "{\"type\":\"ai-title\",\"aiTitle\":\"Afterwards\"}" });
    const pid = linux.getpid();
    var buffer: [1024]u8 = undefined;
    try fixture.write(".claude/sessions/1.json", try std.fmt.allocPrint(arena, "{{\"sessionId\":\"{s}\",\"pid\":{d},\"procStart\":\"{s}\"}}", .{ id, pid, processStart(testing.io, pid, &buffer).? }));

    const conversation = (try readConversation(testing.allocator, arena, testing.io, &fixture.environ, id)).?;
    try testing.expectEqualStrings("Afterwards", conversation.title);
    try testing.expectEqualStrings("/gone/app", conversation.folder);
    try testing.expect(!conversation.folder_exists);
    try testing.expectEqual(pid, conversation.open_pid);
    for ([_][]const u8{ silent, "33333333-3333-4333-8333-333333333333", "../p/" ++ id }) |other| {
        try testing.expectEqual(null, try readConversation(testing.allocator, arena, testing.io, &fixture.environ, other));
    }
}

test "a session is open only while its own process lives" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const pid = linux.getpid();
    var buffer: [1024]u8 = undefined;
    const start = processStart(testing.io, pid, &buffer).?;
    const arena = fixture.arena.allocator();
    const format = "{{\"sessionId\":\"{s}\",\"pid\":{d},\"procStart\":\"{s}\",\"cwd\":\"/\"}}";
    try fixture.write(".claude/sessions/1.json", try std.fmt.allocPrint(arena, format, .{ "open", pid, start }));
    try fixture.write(".claude/sessions/2.json", try std.fmt.allocPrint(arena, format, .{ "reused", pid, "1" }));
    try fixture.write(".claude/sessions/3.json", try std.fmt.allocPrint(arena, format, .{ "dead", std.math.maxInt(i32), start }));
    try fixture.write(".claude/sessions/4.json", "{");
    inline for (.{ "open", "reused", "dead" }) |id| try fixture.session(id, &.{try fixture.prompt("a", noon)});
    const transcripts = try fixture.openLoaded();
    defer transcripts.destroy();

    try testing.expectEqual(3, transcripts.conversations().len);
    for (transcripts.conversations()) |conversation| {
        const expected: ?i32 = if (std.mem.eql(u8, conversation.session_id, "open")) pid else null;
        try testing.expectEqual(expected, conversation.open_pid);
    }
}

test "find looks in titles, folders and messages" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    try fixture.session("boat", &.{
        try fixture.prompt("Paint the hull", "2026-01-03T00:00:00Z"),
        try fixture.prompt("The HULL again, in café blue", "2026-01-03T00:00:00Z"),
        "{\"type\":\"ai-title\",\"aiTitle\":\"Boat work\"}",
    });
    try fixture.session("house", &.{
        try std.fmt.allocPrint(arena, "{{\"type\":\"user\",\"cwd\":\"{s}/Homes\",\"timestamp\":\"{s}\",\"message\":{{\"content\":\"No boat here\"}}}}", .{ fixture.root, noon }),
        "{\"type\":\"ai-title\",\"aiTitle\":\"House\"}",
    });
    const transcripts = try fixture.openLoaded();
    defer transcripts.destroy();

    const Expected = struct { []const u8, ?[]const u8 };
    const cases = [_]struct { []const u8, []const Expected }{
        .{ "", &.{ .{ "boat", null }, .{ "house", null } } },
        .{ "  bOAT\n", &.{ .{ "boat", null }, .{ "house", "No boat here" } } },
        .{ "hull", &.{.{ "boat", "Paint the hull" }} },
        .{ "café BLUE", &.{.{ "boat", "The HULL again, in café blue" }} },
        .{ "~/homes", &.{.{ "house", null }} },
        .{ "/gone/app", &.{.{ "boat", null }} },
        .{ "submarine", &.{} },
    };
    for (cases) |case| {
        const query, const expected = case;
        errdefer std.debug.print("query: '{s}'\n", .{query});
        const matches = try fixture.find(transcripts, query);
        try testing.expectEqual(expected.len, matches.len);
        for (expected, matches) |want, match| {
            try testing.expectEqualStrings(want[0], match.conversation.session_id);
            try testing.expectEqualDeep(want[1], match.said);
        }
    }
}

const cache_file = ".cache/windowmancer/transcripts";

test "a warm cache answers at once, and only changed files are read again" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.session("same", &.{try fixture.prompt("before", noon)});
    try fixture.session("changed", &.{try fixture.prompt("before", noon)});
    try fixture.session("deleted", &.{try fixture.prompt("before", noon)});
    (try fixture.openLoaded()).destroy();

    const stat = try fixture.tmp.dir.statFile(testing.io, cache_file, .{});
    try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);

    // Same size and mtime: only a second read could tell the difference.
    const same = ".claude/projects/p/same.jsonl";
    const mtime = (try fixture.tmp.dir.statFile(testing.io, same, .{})).mtime;
    try fixture.session("same", &.{try fixture.prompt("unseen", noon)});
    try fixture.tmp.dir.setTimestamps(testing.io, same, .{ .modify_timestamp = .{ .new = mtime } });
    try fixture.session("changed", &.{try fixture.prompt("afterwards", noon)});
    try fixture.tmp.dir.deleteFile(testing.io, ".claude/projects/p/deleted.jsonl");

    const transcripts = try fixture.open();
    defer transcripts.destroy();
    try testing.expectEqual(3, transcripts.conversations().len);
    const old = transcripts.messages("changed");
    try testing.expectEqualStrings("before", old[0].text);
    try testing.expect(transcripts.loading());

    try Fixture.finish(transcripts);
    try testing.expectEqual(2, transcripts.conversations().len);
    try testing.expectEqualStrings("before", transcripts.messages("same")[0].text);
    try testing.expectEqualStrings("afterwards", transcripts.messages("changed")[0].text);
}

test "a cache that is corrupt or from another version is built again" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.session("s", &.{try fixture.prompt("hello", noon)});
    (try fixture.openLoaded()).destroy();
    const arena = fixture.arena.allocator();
    const good = try fixture.tmp.dir.readFileAlloc(testing.io, cache_file, arena, .unlimited);

    const flipped = try arena.dupe(u8, good);
    flipped[flipped.len - 1] ^= 1;
    const other_version = try arena.dupe(u8, good);
    other_version[17] += 1;
    for ([_][]const u8{ "", "junk", good[0..20], good[0 .. good.len - 1], flipped, other_version }) |bad| {
        try fixture.write(cache_file, bad);
        const transcripts = try fixture.open();
        defer transcripts.destroy();
        try testing.expectEqual(0, transcripts.conversations().len);
        try Fixture.finish(transcripts);
        try testing.expectEqualStrings("hello", transcripts.messages("s")[0].text);
    }
    try testing.expectEqualStrings(good, try fixture.tmp.dir.readFileAlloc(testing.io, cache_file, arena, .unlimited));
}

test "without session files the list is empty" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.environ.put("CLAUDE_CONFIG_DIR", "/nonexistent");
    const transcripts = try fixture.openLoaded();
    defer transcripts.destroy();
    try testing.expectEqual(0, transcripts.conversations().len);
}

test "destroy does not wait for the end of a file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.session("long", &.{try fixture.prompt("a", noon)});
    const file = try fixture.tmp.dir.openFile(testing.io, ".claude/projects/p/long.jsonl", .{ .mode = .read_write });
    // Sparse: takes no space on disk, and minutes to read in a debug build.
    try file.setLength(testing.io, 1 << 40);
    file.close(testing.io);

    const transcripts = try fixture.open();
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    const begin: std.Io.Timestamp = .now(testing.io, .awake);
    transcripts.destroy();
    try testing.expect(begin.untilNow(testing.io, .awake).toMilliseconds() < 2_000);
}

test "sessions that a program ran are left out until the user takes over" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scripted =
        \\{"type":"user","entrypoint":"sdk-cli","cwd":"/gone/app","timestamp":"2026-01-02T12:00:00.000Z","message":{"role":"user","content":"by a script"}}
    ;
    const typed =
        \\{"type":"user","entrypoint":"cli","cwd":"/gone/app","timestamp":"2026-01-02T12:00:00.000Z","message":{"role":"user","content":"by hand"}}
    ;
    try fixture.session("a", &.{scripted});
    try fixture.session("b", &.{ scripted, typed });
    const transcripts = try fixture.openLoaded();
    defer transcripts.destroy();
    try testing.expectEqual(1, transcripts.conversations().len);
    try testing.expectEqualStrings("b", transcripts.conversations()[0].session_id);
}
