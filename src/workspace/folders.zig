const std = @import("std");
const Allocator = std.mem.Allocator;
const fold = @import("fold.zig");
const types = @import("types.zig");
const Folder = types.Folder;

/// Folders of past conversations, latest first, then the others that zoxide knows, best first.
/// `transcripts` is sorted latest first.
pub fn list(arena: Allocator, io: std.Io, environ: *const std.process.Environ.Map, transcripts: []const types.Conversation) ![]Folder {
    var folders: std.array_hash_map.String(Folder) = .empty;
    for (transcripts) |conversation| {
        const entry = try folders.getOrPut(arena, conversation.folder);
        if (!entry.found_existing) entry.value_ptr.* = .{ .path = conversation.folder, .last_used = conversation.last_used };
    }
    var known = std.mem.tokenizeScalar(u8, askZoxide(arena, io, environ), '\n');
    while (known.next()) |path| {
        const entry = try folders.getOrPut(arena, path);
        if (!entry.found_existing) entry.value_ptr.* = .{ .path = path };
    }

    var kept: std.ArrayList(Folder) = .empty;
    for (folders.values()) |folder| {
        if (!isDirectory(io, folder.path) or isTemporary(environ, folder.path)) continue;
        if (try isInWorktree(arena, io, folder.path)) continue;
        try kept.append(arena, folder);
    }
    return kept.items;
}

/// Folders whose `~` form contains the query. When none of `all` is the folder that the query
/// names, a last entry offers to create it.
pub fn find(arena: Allocator, all: []const Folder, query: []const u8, home: []const u8) ![]Folder {
    const typed = std.mem.trim(u8, query, &std.ascii.whitespace);
    const needle = try short(arena, typed, home);
    const target = try named(arena, typed, home);

    var found: std.ArrayList(Folder) = .empty;
    var exists = false;
    for (all) |folder| {
        const is_target = if (target) |path| std.mem.eql(u8, folder.path, path) else false;
        exists = exists or is_target;
        if (is_target or fold.find(try short(arena, folder.path, home), needle) != null) try found.append(arena, folder);
    }
    if (target) |path| if (!exists) try found.append(arena, .{ .path = path, .exists = false });
    return found.items;
}

/// Writes the home directory as `~`.
pub fn short(arena: Allocator, path: []const u8, home: []const u8) ![]const u8 {
    if (home.len == 0) return path;
    const rest = std.mem.cutPrefix(u8, path, home) orelse return path;
    if (rest.len > 0 and rest[0] != '/') return path;
    return std.mem.concat(arena, u8, &.{ "~", rest });
}

/// The folder that the user means by `typed`. Null when it is not a usable name.
fn named(arena: Allocator, typed: []const u8, home: []const u8) !?[]const u8 {
    const base: []const u8, const name = if (std.mem.cutPrefix(u8, typed, "~/")) |rest|
        .{ home, rest }
    else if (std.mem.cutPrefix(u8, typed, "/")) |rest|
        .{ "", rest }
    else
        .{ try std.mem.concat(arena, u8, &.{ home, "/Code" }), typed };

    const trimmed = std.mem.trimEnd(u8, name, "/");
    var parts = std.mem.splitScalar(u8, trimmed, '/');
    while (parts.next()) |part| {
        for ([_][]const u8{ "", ".", "..", "~" }) |bad| if (std.mem.eql(u8, part, bad)) return null;
    }
    return try std.mem.concat(arena, u8, &.{ base, "/", trimmed });
}

fn askZoxide(arena: Allocator, io: std.Io, environ: *const std.process.Environ.Map) []const u8 {
    // `env` looks the program up in the PATH of `environ`, `run` would use the one of this process.
    const result = std.process.run(arena, io, .{
        .argv = &.{ "env", "zoxide", "query", "-l" },
        .environ_map = environ,
    }) catch return "";
    return if (result.term.success()) result.stdout else "";
}

pub fn isDirectory(io: std.Io, path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path)) return false;
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

fn isTemporary(environ: *const std.process.Environ.Map, path: []const u8) bool {
    if (std.mem.startsWith(u8, path, "/run/media/")) return false;
    for ([_][]const u8{ "/tmp", "/var/tmp", "/run", environ.get("TMPDIR") orelse "" }) |root| {
        const directory = std.mem.trimEnd(u8, root, "/");
        if (directory.len == 0) continue;
        const rest = std.mem.cutPrefix(u8, path, directory) orelse continue;
        if (rest.len == 0 or rest[0] == '/') return true;
    }
    return false;
}

/// In a linked worktree `.git` is a file that points into the `worktrees` of the repository.
fn isInWorktree(arena: Allocator, io: std.Io, path: []const u8) !bool {
    var directory: ?[]const u8 = path;
    while (directory) |current| : (directory = std.fs.path.dirname(current)) {
        const git = try std.fs.path.join(arena, &.{ current, ".git" });
        var buffer: [4096]u8 = undefined;
        const link = std.Io.Dir.cwd().readFile(io, git, &buffer) catch |err| switch (err) {
            error.IsDir => return false,
            else => continue,
        };
        return std.mem.find(u8, link, "/worktrees/") != null;
    }
    return false;
}

const testing = std.testing;

fn expectPaths(expected: []const []const u8, folders: []const Folder) !void {
    try testing.expectEqual(expected.len, folders.len);
    for (expected, folders) |path, folder| try testing.expectEqualStrings(path, folder.path);
}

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
        try self.environ.put("PATH", try self.path("bin"));
        // The checkout that runs the tests may itself be a worktree.
        try self.makeDirs(&.{ "bin", ".git" });
    }

    fn deinit(self: *Fixture) void {
        self.environ.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn path(self: *Fixture, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, name });
    }

    fn makeDirs(self: *Fixture, names: []const []const u8) !void {
        for (names) |name| try self.tmp.dir.createDirPath(testing.io, name);
    }

    fn zoxideKnows(self: *Fixture, names: []const []const u8) !void {
        var script: std.Io.Writer.Allocating = .init(self.arena.allocator());
        try script.writer.writeAll("#!/bin/sh\n[ \"$*\" = \"query -l\" ] || exit 1\n");
        for (names) |name| try script.writer.print("echo '{s}'\n", .{try self.path(name)});
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/zoxide", .data = script.written(), .flags = .{ .permissions = .executable_file } });
    }

    fn conversation(self: *Fixture, name: []const u8, last_used: i64) !types.Conversation {
        return .{ .session_id = "s", .title = "t", .folder = try self.path(name), .folder_exists = true, .last_used = last_used };
    }

    fn folders(self: *Fixture, conversations: []const types.Conversation) ![]Folder {
        return list(self.arena.allocator(), testing.io, &self.environ, conversations);
    }
};

test "past folders come first, once each, then what zoxide knows" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.makeDirs(&.{ "new", "old", "other" });
    try fixture.zoxideKnows(&.{ "old", "other", "gone" });

    const folders = try fixture.folders(&.{
        try fixture.conversation("new", 30),
        try fixture.conversation("deleted", 25),
        try fixture.conversation("old", 20),
        try fixture.conversation("new", 10),
    });
    try expectPaths(&.{ try fixture.path("new"), try fixture.path("old"), try fixture.path("other") }, folders);
    try testing.expectEqual(30, folders[0].last_used);
    try testing.expectEqual(null, folders[2].last_used);
}

test "the list works without zoxide" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.makeDirs(&.{"app"});
    try expectPaths(&.{try fixture.path("app")}, try fixture.folders(&.{try fixture.conversation("app", 1)}));
}

test "temp folders and git worktrees stay out of the list" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.makeDirs(&.{ "tree/src", "module", "scratch/x", "scratchy" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "tree/.git", .data = "gitdir: /repo/.git/worktrees/tree\n" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "module/.git", .data = "gitdir: ../.git/modules/module\n" });
    try fixture.environ.put("TMPDIR", try fixture.path("scratch/"));

    var in_tmp = try fixture.conversation("", 1);
    in_tmp.folder = "/tmp";
    const folders = try fixture.folders(&.{
        in_tmp,
        try fixture.conversation("tree", 1),
        try fixture.conversation("tree/src", 1),
        try fixture.conversation("scratch/x", 1),
        try fixture.conversation("scratchy", 1),
        try fixture.conversation("module", 1),
    });
    try expectPaths(&.{ try fixture.path("scratchy"), try fixture.path("module") }, folders);
}

test "removable drives are not temporary" {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try testing.expect(!isTemporary(&environ, "/run/media/ada/disk/app"));
    try testing.expect(isTemporary(&environ, "/run/user/1000/app"));
    try testing.expect(isTemporary(&environ, "/run/mediator"));
}

test "short writes the home directory as a tilde" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("~", try short(a, "/home/ada", "/home/ada"));
    try testing.expectEqualStrings("~/Code", try short(a, "/home/ada/Code", "/home/ada"));
    try testing.expectEqualStrings("/home/adam", try short(a, "/home/adam", "/home/ada"));
    try testing.expectEqualStrings("/etc", try short(a, "/etc", ""));
}

test "find filters on the short form and offers to create what is missing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = "/home/ada";
    const all: []const Folder = &.{ .{ .path = "/home/ada/Code/Engine" }, .{ .path = "/home/ada/Code/engine-docs" }, .{ .path = "/srv/www" } };
    const engine = all[0].path;
    const docs = all[1].path;

    const cases = [_]struct { []const u8, []const []const u8, ?[]const u8 }{
        .{ "", &.{ engine, docs, "/srv/www" }, null },
        .{ " ENGINE ", &.{ engine, docs }, "/home/ada/Code/ENGINE" },
        .{ "Engine", &.{ engine, docs }, null },
        .{ "~/code/engine-", &.{docs}, "/home/ada/code/engine-" },
        .{ "~/Code/Engine/", &.{engine}, null },
        .{ "/home/ada/Code/Engine", &.{ engine, docs }, null },
        .{ "ada", &.{}, "/home/ada/Code/ada" },
        .{ "/srv", &.{"/srv/www"}, "/srv" },
        .{ "a/b", &.{}, "/home/ada/Code/a/b" },
        .{ "../x", &.{}, null },
        .{ "/srv/../x", &.{}, null },
        .{ "~/a//b", &.{}, null },
        .{ "~/..", &.{}, null },
    };
    for (cases) |case| {
        const query, const existing, const created = case;
        errdefer std.debug.print("query: '{s}'\n", .{query});
        const found = try find(a, all, query, home);
        const last = if (created == null) found.len else found.len - 1;
        try expectPaths(existing, found[0..last]);
        for (found[0..last]) |folder| try testing.expect(folder.exists);
        if (created) |path| {
            try testing.expectEqualStrings(path, found[last].path);
            try testing.expect(!found[last].exists);
        }
    }
}
