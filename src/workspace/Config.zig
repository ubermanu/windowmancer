const Config = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Color = @import("utils").Color;

const kdl = @import("kdl.zig");
const layout_file = @import("layout_file.zig");
const types = @import("types.zig");

accent: Color = .{ .r = 0x00, .g = 0x78, .b = 0xd4 },
/// `{folder}` and `{command}` are replaced in each argument.
terminal: []const []const u8 = &.{ "foot", "--working-directory={folder}", "sh", "-c", "{command}" },
/// Finds the window of a terminal that hands over to a running process. Empty matches any.
terminal_app_id: []const u8 = "foot",
/// `{url}` and `{folder}` are replaced in each argument.
browser: []const []const u8 = &.{ "xdg-open", "{url}" },
browser_app_id: []const u8 = "",
/// Name of the new context, from `{slot}` and `{folder}`.
name: []const u8 = "{slot} {folder}",
layout: types.Layout = .{ .columns = &.{
    .{ .width = 50, .tiles = &.{.{ .command = .{ .run = "claude" } }} },
    .{ .width = 50, .tiles = &.{
        .{ .command = .{ .run = "${EDITOR:-vi} ." }, .height = 65 },
        .{ .command = .{ .run = "${SHELL:-sh}" }, .height = 35 },
    } },
} },

pub fn load(arena: Allocator, io: std.Io, environ: *const std.process.Environ.Map) !Config {
    const path = try std.fs.path.join(arena, &.{ try userDir(arena, environ, "XDG_CONFIG_HOME", ".config"), "workspace.kdl" });
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    var problem: kdl.Problem = .{};
    return parse(arena, text, &problem) catch |err| {
        if (err == error.InvalidSyntax) std.log.warn("{s}, line {d}: {s}", .{ path, problem.line, problem.message });
        return err;
    };
}

/// The folder of windowmancer in one of the XDG base directories.
pub fn userDir(arena: Allocator, environ: *const std.process.Environ.Map, variable: []const u8, fallback: []const u8) ![]const u8 {
    if (environ.get(variable)) |base| {
        if (std.fs.path.isAbsolute(base)) return std.fs.path.join(arena, &.{ base, "windowmancer" });
    }
    const home = environ.get("HOME") orelse return error.HomeNotSet;
    return std.fs.path.join(arena, &.{ home, fallback, "windowmancer" });
}

const Setting = enum { accent, terminal, @"terminal-app-id", browser, @"browser-app-id", name, layout };

fn parse(arena: Allocator, text: []const u8, problem: *kdl.Problem) kdl.Error!Config {
    var config: Config = .{};
    for (try kdl.parse(arena, text, problem)) |node| {
        problem.* = .{ .line = node.line, .message = "unknown setting" };
        const setting = std.meta.stringToEnum(Setting, node.name) orelse return error.InvalidSyntax;
        if (setting == .layout) {
            config.layout = try layout_file.fromNodes(arena, node.line, node.children, problem);
            continue;
        }
        const words = try arena.alloc([]const u8, node.values.len);
        problem.message = "expected text in quotes";
        for (node.values, words) |value, *word| {
            if (!value.quoted) return error.InvalidSyntax;
            word.* = value.text;
        }
        if (words.len == 0 or node.properties.len > 0 or node.children.len > 0) return error.InvalidSyntax;
        switch (setting) {
            .layout => unreachable,
            .terminal => {
                problem.message = "the terminal needs {command}";
                if (!mentions(words, "{command}")) return error.InvalidSyntax;
                config.terminal = words;
            },
            .browser => {
                problem.message = "the browser needs {url}";
                if (!mentions(words, "{url}")) return error.InvalidSyntax;
                config.browser = words;
            },
            else => {
                problem.message = "expected one value";
                if (words.len != 1) return error.InvalidSyntax;
                switch (setting) {
                    .accent => {
                        problem.message = "expected a color such as \"#0078d4\"";
                        if (words[0].len != 7 or words[0][0] != '#') return error.InvalidSyntax;
                        const hex = try std.mem.concat(arena, u8, &.{ "0x", words[0][1..] });
                        config.accent = Color.parse(hex) catch return error.InvalidSyntax;
                    },
                    .@"terminal-app-id" => config.terminal_app_id = words[0],
                    .@"browser-app-id" => config.browser_app_id = words[0],
                    .name => config.name = words[0],
                    else => unreachable,
                }
            },
        }
    }
    return config;
}

fn mentions(words: []const []const u8, placeholder: []const u8) bool {
    for (words) |word| if (std.mem.find(u8, word, placeholder) != null) return true;
    return false;
}

fn expectProblem(message: []const u8, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var problem: kdl.Problem = .{};
    try std.testing.expectError(error.InvalidSyntax, parse(arena.allocator(), text, &problem));
    try std.testing.expectEqualStrings(message, problem.message);
}

test "a missing file gives the defaults" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var environ: std.process.Environ.Map = .init(arena.allocator());
    try environ.put("XDG_CONFIG_HOME", "/nonexistent");
    const config = try load(arena.allocator(), std.testing.io, &environ);
    try std.testing.expectEqual(Color{ .r = 0, .g = 0x78, .b = 0xd4 }, config.accent);
    try std.testing.expectEqual(3, config.layout.windowCount());
}

test "the file replaces the defaults it names" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "windowmancer");
    try tmp.dir.writeFile(io, .{ .sub_path = "windowmancer/workspace.kdl", .data =
        \\accent "#d97757"
        \\terminal "ghostty" "--working-directory={folder}" "-e" "zsh" "-ic" "{command}"
        \\terminal-app-id "com.mitchellh.ghostty"
        \\layout { column { run "claude" } }
    });
    var environ: std.process.Environ.Map = .init(arena.allocator());
    try environ.put("XDG_CONFIG_HOME", try tmp.dir.realPathFileAlloc(io, ".", arena.allocator()));
    const config = try load(arena.allocator(), io, &environ);
    try std.testing.expectEqual(Color{ .r = 0xd9, .g = 0x77, .b = 0x57 }, config.accent);
    try std.testing.expectEqual(6, config.terminal.len);
    try std.testing.expectEqualStrings("com.mitchellh.ghostty", config.terminal_app_id);
    try std.testing.expectEqual(1, config.layout.windowCount());
    try std.testing.expectEqualStrings("{slot} {folder}", config.name);
}

test "a mistake in the file is explained" {
    try expectProblem("unknown setting", "color \"#fff\"");
    try expectProblem("expected a color such as \"#0078d4\"", "accent \"red\"");
    try expectProblem("the terminal needs {command}", "terminal \"foot\"");
    try expectProblem("the browser needs {url}", "browser \"firefox\"");
    try expectProblem("expected text in quotes", "name 5");
    try expectProblem("expected one value", "name \"a\" \"b\"");
    try expectProblem("a layout needs a column", "layout { }");
}
