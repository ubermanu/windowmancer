const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;
const linux = std.os.linux;

const Config = @import("Config.zig");
const kdl = @import("kdl.zig");
const types = @import("types.zig");

const file_name = ".wmcr.kdl";

/// `error.InvalidSyntax` when the file has a mistake: `problem` says which.
pub fn load(arena: Allocator, io: Io, environ: *const Environ.Map, folder: []const u8) !types.FolderLayout {
    const text = try read(arena, io, folder) orelse return .{ .layout = .default, .origin = .default };
    var ignored: kdl.Problem = .{};
    const layout = try parse(arena, text, &ignored);
    const trusted = try isAllowed(arena, io, environ, folder, text) or
        writtenByUser(arena, io, environ, folder) catch false;
    return .{ .layout = layout, .origin = if (trusted) .trusted else .untrusted };
}

/// The mistake in the layout file of the folder, such as "line 3: unknown escape in this string".
pub fn problem(arena: Allocator, io: Io, folder: []const u8) !?[]const u8 {
    const text = try read(arena, io, folder) orelse return null;
    var found: kdl.Problem = .{};
    _ = parse(arena, text, &found) catch |err| switch (err) {
        error.InvalidSyntax => return try std.fmt.allocPrint(arena, "line {d}: {s}", .{ found.line, found.message }),
        else => return err,
    };
    return null;
}

/// Trusts the current content of the file in this folder. `seen` is the layout the user agreed to:
/// `error.LayoutChanged` when the file says something else by now.
pub fn allow(arena: Allocator, io: Io, environ: *const Environ.Map, folder: []const u8, seen: types.Layout) !void {
    const text = try read(arena, io, folder) orelse return error.LayoutChanged;
    var ignored: kdl.Problem = .{};
    const current = try std.json.Stringify.valueAlloc(arena, try parse(arena, text, &ignored), .{});
    if (!std.mem.eql(u8, current, try std.json.Stringify.valueAlloc(arena, seen, .{}))) return error.LayoutChanged;
    const path = try allowedPath(arena, io, environ, folder, text);
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "" });
}

fn read(arena: Allocator, io: Io, folder: []const u8) !?[]const u8 {
    const path = try std.fs.path.join(arena, &.{ folder, file_name });
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => err,
    };
}

fn isAllowed(arena: Allocator, io: Io, environ: *const Environ.Map, folder: []const u8, text: []const u8) !bool {
    Io.Dir.cwd().access(io, try allowedPath(arena, io, environ, folder, text), .{}) catch return false;
    return true;
}

fn allowedPath(arena: Allocator, io: Io, environ: *const Environ.Map, folder: []const u8, text: []const u8) ![]const u8 {
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    hash.update(try Io.Dir.cwd().realPathFileAlloc(io, folder, arena));
    hash.update(&.{0});
    hash.update(text);
    const name = std.fmt.bytesToHex(hash.finalResult(), .lower);
    return std.fs.path.join(arena, &.{ try Config.userDir(arena, environ, "XDG_STATE_HOME", ".local/state"), "allowed", &name });
}

fn writtenByUser(arena: Allocator, io: Io, environ: *const Environ.Map, folder: []const u8) !bool {
    const cwd: Io.Dir = .cwd();
    const link = try std.fs.path.join(arena, &.{ try cwd.realPathFileAlloc(io, folder, arena), file_name });
    const target = try cwd.realPathFileAlloc(io, link, arena);
    for ([_][:0]const u8{ try arena.dupeSentinel(u8, link, 0), target }) |path| {
        if (try owner(path) != linux.geteuid()) return false;
        if (try isTracked(arena, io, environ, path)) return false;
    }
    return true;
}

fn owner(path: [:0]const u8) !linux.uid_t {
    var stat: linux.Statx = undefined;
    const result = linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .UID = true }, &stat);
    if (linux.errno(result) != .SUCCESS or !stat.mask.UID) return error.UnknownOwner;
    return stat.uid;
}

fn isTracked(arena: Allocator, io: Io, environ: *const Environ.Map, path: []const u8) !bool {
    const folder = std.fs.path.dirname(path).?;
    if (!try insideRepository(arena, io, folder)) return false;

    var clean: Environ.Map = .init(arena);
    for (environ.keys(), environ.values()) |key, value| {
        if (!std.mem.startsWith(u8, key, "GIT_")) try clean.put(key, value);
    }
    // A partial clone would run the transport of its own config to fetch what is missing.
    try clean.put("GIT_NO_LAZY_FETCH", "1");

    const result = try std.process.run(arena, io, .{
        .argv = &.{
            "git",                 "--no-pager",
            "--no-optional-locks", "--literal-pathspecs",
            "-c",                  "core.fsmonitor=false",
            "-c",                  "core.hooksPath=/dev/null",
            "-c",                  "safe.bareRepository=explicit",
            "ls-files",            "--error-unmatch",
            "--",                  std.fs.path.basename(path),
        },
        .cwd = .{ .path = folder },
        .environ_map = &clean,
    });
    const not_tracked = 1;
    return switch (result.term) {
        .exited => |code| code != not_tracked,
        else => true,
    };
}

fn insideRepository(arena: Allocator, io: Io, folder: []const u8) !bool {
    var current: ?[]const u8 = folder;
    while (current) |dir| : (current = std.fs.path.dirname(dir)) {
        const git = try std.fs.path.join(arena, &.{ dir, ".git" });
        Io.Dir.cwd().access(io, git, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        return true;
    }
    return false;
}

fn parse(arena: Allocator, text: []const u8, found: *kdl.Problem) kdl.Error!types.Layout {
    const nodes = try kdl.parse(arena, text, found);
    if (nodes.len == 0) return fail(found, 1, "a layout needs a column");
    const columns = try arena.alloc(types.Column, nodes.len);
    const widths = try arena.alloc(?u8, nodes.len);
    for (nodes, columns, widths) |node, *column, *width| {
        if (!std.mem.eql(u8, node.name, "column")) return fail(found, node.line, "expected a column");
        if (node.values.len > 1 or node.properties.len > 0) return fail(found, node.line, "a column takes one width");
        width.* = if (node.values.len == 1) try percent(node.line, node.values[0], found) else null;
        column.* = .{ .width = width.*, .tiles = try tiles(arena, node, found) };
    }
    if (!fits(widths)) return fail(found, 1, "the columns are wider than 100 percent");
    return .{ .columns = columns };
}

fn tiles(arena: Allocator, column: kdl.Node, found: *kdl.Problem) kdl.Error![]const types.Tile {
    if (column.children.len == 0) return fail(found, column.line, "a column needs a window");
    const list = try arena.alloc(types.Tile, column.children.len);
    const heights = try arena.alloc(?u8, column.children.len);
    for (column.children, list, heights) |node, *tile, *height| {
        const kind = std.meta.stringToEnum(std.meta.Tag(types.Command), node.name) orelse
            return fail(found, node.line, "expected run or open");
        if (node.values.len != 1 or !node.values[0].quoted) return fail(found, node.line, "expected one text in quotes");
        if (node.children.len > 0) return fail(found, node.line, "a window has no block");
        const text = node.values[0].text;
        if (std.mem.trim(u8, text, " ").len == 0) return fail(found, node.line, "this text is empty");
        for (text) |char| {
            if (std.ascii.isControl(char)) return fail(found, node.line, "this text has a control character");
        }
        height.* = null;
        for (node.properties) |property| {
            if (!std.mem.eql(u8, property.name, "height")) return fail(found, node.line, "a window only takes a height");
            height.* = try percent(node.line, property.value, found);
        }
        tile.* = .{ .height = height.*, .command = switch (kind) {
            .run => .{ .run = text },
            .open => open: {
                if (text[0] == '-') return fail(found, node.line, "an address does not start with -");
                break :open .{ .open = text };
            },
        } };
    }
    if (!fits(heights)) return fail(found, column.line, "the windows are taller than 100 percent");
    return list;
}

fn percent(line: usize, value: kdl.Value, found: *kdl.Problem) kdl.Error!u8 {
    const number = std.fmt.parseInt(u8, value.text, 10) catch 0;
    if (value.quoted or number < 1 or number > 100) return fail(found, line, "expected a percentage from 1 to 100");
    return number;
}

fn fits(sizes: []const ?u8) bool {
    var total: usize = 0;
    for (sizes) |size| total += size orelse 1;
    return total <= 100;
}

fn fail(found: *kdl.Problem, line: usize, message: []const u8) error{InvalidSyntax} {
    found.* = .{ .line = line, .message = message };
    return error.InvalidSyntax;
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    environ: Environ.Map,
    /// Outside of any repository, unlike the folders of `std.testing.tmpDir`.
    root: []const u8,
    project: []const u8,

    const io = std.testing.io;
    const written = "column { run \"claude\" }";

    fn init(self: *Fixture) !void {
        self.arena = .init(std.testing.allocator);
        const arena = self.arena.allocator();
        var random: [8]u8 = undefined;
        io.random(&random);
        self.root = try std.fmt.allocPrint(arena, "/tmp/wmcr-test-{x}", .{&random});
        self.project = try std.fs.path.join(arena, &.{ self.root, "project" });
        try Io.Dir.cwd().createDirPath(io, self.project);
        self.environ = .init(arena);
        try self.environ.put("PATH", "/usr/local/bin:/usr/bin:/bin:/run/current-system/sw/bin");
        try self.environ.put("HOME", self.root);
        try self.environ.put("XDG_STATE_HOME", try std.fs.path.join(arena, &.{ self.root, "state" }));
        try self.write(written);
    }

    fn deinit(self: *Fixture) void {
        Io.Dir.cwd().deleteTree(io, self.root) catch {};
        self.arena.deinit();
    }

    fn write(self: *Fixture, text: []const u8) !void {
        const path = try std.fs.path.join(self.arena.allocator(), &.{ self.project, file_name });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
    }

    fn git(self: *Fixture, args: []const []const u8) !void {
        const arena = self.arena.allocator();
        const argv = try std.mem.concat(arena, []const u8, &.{ &.{"git"}, args });
        const result = try std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .path = self.project }, .environ_map = &self.environ });
        try std.testing.expect(result.term.success());
    }

    fn origin(self: *Fixture) !types.FolderLayout.Origin {
        return (try load(self.arena.allocator(), io, &self.environ, self.project)).origin;
    }

    fn allowCurrent(self: *Fixture) !void {
        const arena = self.arena.allocator();
        const loaded = try load(arena, io, &self.environ, self.project);
        try allow(arena, io, &self.environ, self.project, loaded.layout);
    }
};

fn expectProblem(line: usize, message: []const u8, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var found: kdl.Problem = .{};
    try std.testing.expectError(error.InvalidSyntax, parse(arena.allocator(), text, &found));
    try std.testing.expectEqualStrings(message, found.message);
    try std.testing.expectEqual(line, found.line);
}

test "a layout has columns of windows" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var found: kdl.Problem = .{};
    const layout = try parse(arena.allocator(),
        \\column 50 { run "claude" }
        \\column {
        \\  open "http://localhost:8080"
        \\  run "npm run dev" height=35
        \\}
    , &found);
    try std.testing.expectEqual(2, layout.columns.len);
    try std.testing.expectEqual(50, layout.columns[0].width);
    try std.testing.expectEqualStrings("claude", layout.columns[0].tiles[0].command.run);
    try std.testing.expectEqual(null, layout.columns[1].width);
    try std.testing.expectEqualStrings("http://localhost:8080", layout.columns[1].tiles[0].command.open);
    try std.testing.expectEqual(null, layout.columns[1].tiles[0].height);
    try std.testing.expectEqual(35, layout.columns[1].tiles[1].height);
}

test "a malformed layout names the line" {
    try expectProblem(1, "a layout needs a column", "// nothing");
    try expectProblem(2, "expected a column", "\nrun \"claude\"");
    try expectProblem(1, "a column needs a window", "column 50");
    try expectProblem(1, "expected a percentage from 1 to 100", "column 0 { run \"a\" }");
    try expectProblem(1, "expected a percentage from 1 to 100", "column 300 { run \"a\" }");
    try expectProblem(1, "expected a percentage from 1 to 100", "column \"50\" { run \"a\" }");
    try expectProblem(1, "a column takes one width", "column 50 50 { run \"a\" }");
    try expectProblem(1, "the columns are wider than 100 percent", "column 60 { run \"a\" }\ncolumn 60 { run \"b\" }");
    try expectProblem(1, "the columns are wider than 100 percent", "column 100 { run \"a\" }\ncolumn { run \"b\" }");
    try expectProblem(1, "the windows are taller than 100 percent", "column { run \"a\" height=90; run \"b\" height=20 }");
    try expectProblem(2, "expected run or open", "column {\n exec \"a\"\n}");
    try expectProblem(1, "expected one text in quotes", "column { run }");
    try expectProblem(1, "expected one text in quotes", "column { run claude }");
    try expectProblem(1, "expected one text in quotes", "column { run \"a\" \"b\" }");
    try expectProblem(1, "a window only takes a height", "column { run \"a\" width=5 }");
    try expectProblem(1, "this text is empty", "column { run \" \" }");
    try expectProblem(1, "this text has a control character", "column { run \"ls\\nrm x\" }");
    try expectProblem(1, "an address does not start with -", "column { open \"--flag\" }");
}

test "a folder without a file gets the default layout" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const loaded = try load(fixture.arena.allocator(), Fixture.io, &fixture.environ, fixture.root);
    try std.testing.expectEqual(.default, loaded.origin);
    try std.testing.expectEqual(3, loaded.layout.windowCount());
}

test "a mistake is an error, with an explanation" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    try std.testing.expectEqual(null, try problem(arena, Fixture.io, fixture.project));
    try fixture.write("column {\n  run claude\n}");
    try std.testing.expectError(error.InvalidSyntax, fixture.origin());
    try std.testing.expectEqualStrings("line 2: expected one text in quotes", (try problem(arena, Fixture.io, fixture.project)).?);
}

test "a file of the user is trusted, outside of a repository and untracked" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try std.testing.expectEqual(.trusted, try fixture.origin());
    try fixture.git(&.{ "init", "-q" });
    try std.testing.expectEqual(.trusted, try fixture.origin());
}

test "a tracked file is untrusted until its exact content is allowed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.git(&.{ "init", "-q" });
    try fixture.git(&.{ "add", file_name });
    try std.testing.expectEqual(.untrusted, try fixture.origin());
    try fixture.allowCurrent();
    try std.testing.expectEqual(.trusted, try fixture.origin());
    try fixture.write(Fixture.written ++ " // changed");
    try std.testing.expectEqual(.untrusted, try fixture.origin());
}

test "allowing one folder does not allow the same content in another" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    try fixture.allowCurrent();
    try std.testing.expect(try isAllowed(arena, Fixture.io, &fixture.environ, fixture.project, Fixture.written));
    try std.testing.expect(!try isAllowed(arena, Fixture.io, &fixture.environ, fixture.root, Fixture.written));
}

test "a file that changed since the user saw it is not allowed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const seen = (try load(arena, Fixture.io, &fixture.environ, fixture.project)).layout;
    try fixture.write("column { run \"something else\" }");
    try std.testing.expectError(error.LayoutChanged, allow(arena, Fixture.io, &fixture.environ, fixture.project, seen));
}

test "a repository that git cannot read is untrusted" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const git_file = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.project, ".git" });
    try Io.Dir.cwd().writeFile(Fixture.io, .{ .sub_path = git_file, .data = "gitdir: /nonexistent" });
    try std.testing.expectEqual(.untrusted, try fixture.origin());
}

test "a repository committed beside a tracked file does not hide it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    try fixture.git(&.{ "init", "-q", fixture.root });
    try fixture.git(&.{ "add", file_name });
    for ([_][]const u8{ "objects", "refs" }) |name| {
        const folder = try std.fs.path.join(arena, &.{ fixture.project, name });
        try Io.Dir.cwd().createDirPath(Fixture.io, folder);
        try Io.Dir.cwd().writeFile(Fixture.io, .{ .sub_path = try std.fs.path.join(arena, &.{ folder, ".keep" }), .data = "" });
    }
    for ([_][2][]const u8{
        .{ "HEAD", "ref: refs/heads/main\n" },
        .{ "config", "[core]\nrepositoryformatversion = 0\nbare = false\nworktree = .\n" },
    }) |file| {
        try Io.Dir.cwd().writeFile(Fixture.io, .{ .sub_path = try std.fs.path.join(arena, &.{ fixture.project, file[0] }), .data = file[1] });
    }
    try std.testing.expectEqual(.untrusted, try fixture.origin());
}

test "a link to a tracked file is untrusted" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.git(&.{ "init", "-q" });
    const arena = fixture.arena.allocator();
    const link = try std.fs.path.join(arena, &.{ fixture.project, file_name });
    const target = try std.fs.path.join(arena, &.{ fixture.project, "layout.kdl" });
    try Io.Dir.renameAbsolute(link, target, Fixture.io);
    try fixture.git(&.{ "add", "layout.kdl" });
    try Io.Dir.symLinkAbsolute(Fixture.io, target, link, .{});
    try std.testing.expectEqual(.untrusted, try fixture.origin());
}

test "the config of the repository runs nothing during the check" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    try fixture.git(&.{ "init", "-q" });
    try fixture.git(&.{ "add", file_name });
    const mark = try std.fs.path.join(arena, &.{ fixture.root, "ran" });
    try fixture.git(&.{ "config", "core.fsmonitor", try std.fmt.allocPrint(arena, "touch {s}; false", .{mark}) });
    try std.testing.expectEqual(.untrusted, try fixture.origin());
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(Fixture.io, mark, .{}));
}

test "a file of another user is untrusted" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    try std.testing.expect(try owner("/etc/passwd") != linux.geteuid());
}
