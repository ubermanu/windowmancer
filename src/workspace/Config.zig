//! The programs that open the windows, from the environment.
const Config = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

/// `{folder}` and `{command}` are replaced in each argument. Null when `TERMINAL` is not set.
terminal: ?[]const []const u8,
/// Finds the window of a terminal that hands over to a running process. Empty matches any.
terminal_app_id: []const u8,
/// `{url}` is replaced in each argument.
browser: []const []const u8,
browser_app_id: []const u8,

const app_ids = std.StaticStringMap([]const u8).initComptime(.{
    .{ "alacritty", "Alacritty" },
    .{ "chromium", "chromium" },
    .{ "firefox", "firefox" },
    .{ "foot", "foot" },
    .{ "footclient", "foot" },
    .{ "ghostty", "com.mitchellh.ghostty" },
    .{ "google-chrome", "google-chrome" },
    .{ "google-chrome-stable", "google-chrome" },
    .{ "kitty", "kitty" },
    .{ "wezterm", "org.wezfurlong.wezterm" },
});

/// Reads `TERMINAL` and `BROWSER`. Both may hold arguments.
pub fn fromEnviron(arena: Allocator, environ: *const Environ.Map) Allocator.Error!Config {
    const terminal = try words(arena, environ.get("TERMINAL"));
    const browser = try words(arena, environ.get("BROWSER"));
    return .{
        .terminal = if (terminal) |argv| try std.mem.concat(arena, []const u8, &.{ argv, windowOptions(argv[0]), &.{ "-e", "sh", "-c", "{command}" } }) else null,
        .terminal_app_id = if (terminal) |argv| appId(argv[0]) else "",
        .browser = if (browser) |argv| try std.mem.concat(arena, []const u8, &.{ argv, &.{ "--new-window", "{url}" } }) else &.{ "xdg-open", "{url}" },
        .browser_app_id = if (browser) |argv| appId(argv[0]) else "",
    };
}

/// Only Ghostty leaves the folder to the process that already runs.
fn windowOptions(terminal: []const u8) []const []const u8 {
    if (!std.mem.eql(u8, std.fs.path.basename(terminal), "ghostty")) return &.{};
    return &.{ "+new-window", "--working-directory={folder}" };
}

fn words(arena: Allocator, value: ?[]const u8) Allocator.Error!?[]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var rest = std.mem.tokenizeScalar(u8, value orelse return null, ' ');
    while (rest.next()) |word| try list.append(arena, word);
    return if (list.items.len == 0) null else list.items;
}

fn appId(program: []const u8) []const u8 {
    return app_ids.get(std.fs.path.basename(program)) orelse "";
}

/// The folder of windowmancer in one of the XDG base directories.
pub fn userDir(arena: Allocator, environ: *const Environ.Map, variable: []const u8, fallback: []const u8) ![]const u8 {
    if (environ.get(variable)) |base| {
        if (std.fs.path.isAbsolute(base)) return std.fs.path.join(arena, &.{ base, "windowmancer" });
    }
    const home = environ.get("HOME") orelse return error.HomeNotSet;
    return std.fs.path.join(arena, &.{ home, fallback, "windowmancer" });
}

test "the environment picks the terminal and the browser" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { terminal: []const u8, browser: []const u8, expected: Config };
    for ([_]Case{
        .{ .terminal = "", .browser = "", .expected = .{
            .terminal = null,
            .terminal_app_id = "",
            .browser = &.{ "xdg-open", "{url}" },
            .browser_app_id = "",
        } },
        .{ .terminal = "/usr/bin/ghostty", .browser = "google-chrome-stable", .expected = .{
            .terminal = &.{ "/usr/bin/ghostty", "+new-window", "--working-directory={folder}", "-e", "sh", "-c", "{command}" },
            .terminal_app_id = "com.mitchellh.ghostty",
            .browser = &.{ "google-chrome-stable", "--new-window", "{url}" },
            .browser_app_id = "google-chrome",
        } },
        .{ .terminal = "my-term --fast", .browser = "my-browser", .expected = .{
            .terminal = &.{ "my-term", "--fast", "-e", "sh", "-c", "{command}" },
            .terminal_app_id = "",
            .browser = &.{ "my-browser", "--new-window", "{url}" },
            .browser_app_id = "",
        } },
    }) |case| {
        var environ: Environ.Map = .init(arena);
        try environ.put("TERMINAL", case.terminal);
        try environ.put("BROWSER", case.browser);
        try std.testing.expectEqualDeep(case.expected, try fromEnviron(arena, &environ));
    }
    const unset: Environ.Map = .init(arena);
    try std.testing.expectEqual(null, (try fromEnviron(arena, &unset)).terminal);
}
