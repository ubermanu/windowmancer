//! Finds the options of a `claude` command that still apply when its conversation is resumed.
const std = @import("std");
const Allocator = std.mem.Allocator;

const Values = enum { none, one, many };

/// Left out: the prompt, `--worktree` as the conversation already runs in it, and unknown options,
/// as nothing tells their value from the prompt.
const kept = std.StaticStringMap(Values).initComptime(.{
    .{ "--add-dir", .many },
    .{ "--agent", .one },
    .{ "--agents", .one },
    .{ "--allow-dangerously-skip-permissions", .none },
    .{ "--allowed-tools", .many },
    .{ "--allowedTools", .many },
    .{ "--append-system-prompt", .one },
    .{ "--betas", .many },
    .{ "--chrome", .none },
    .{ "--dangerously-skip-permissions", .none },
    .{ "--disable-slash-commands", .none },
    .{ "--disallowed-tools", .many },
    .{ "--disallowedTools", .many },
    .{ "--effort", .one },
    .{ "--fallback-model", .one },
    .{ "--ide", .none },
    .{ "--mcp-config", .many },
    .{ "--model", .one },
    .{ "--no-chrome", .none },
    .{ "--permission-mode", .one },
    .{ "--plugin-dir", .one },
    .{ "--restricted", .none },
    .{ "--safe-mode", .none },
    .{ "--setting-sources", .one },
    .{ "--settings", .one },
    .{ "--strict-mcp-config", .none },
    .{ "--system-prompt", .one },
    .{ "--tools", .many },
    .{ "--verbose", .none },
});

/// The options as the shell reads them, each after a space.
pub fn keep(arena: Allocator, command: []const u8) Allocator.Error![]const u8 {
    const words = try split(arena, command) orelse return "";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < words.len) {
        const word = words[i];
        i += 1;
        if (std.mem.eql(u8, word, "--")) break;
        const name = word[0 .. std.mem.findScalar(u8, word, '=') orelse word.len];
        const values = kept.get(name) orelse continue;
        const first = i;
        if (name.len == word.len) switch (values) {
            .none => {},
            .one => i = @min(i + 1, words.len),
            .many => while (i < words.len and words[i][0] != '-') : (i += 1) {},
        };
        if (values != .none and name.len == word.len and i == first) continue;
        try out.print(arena, " {s}", .{word});
        for (words[first..i]) |value| try out.print(arena, " {s}", .{value});
    }
    return out.items;
}

/// The words of the first command, quotes included. Null when they cannot be told apart.
fn split(arena: Allocator, command: []const u8) Allocator.Error!?[]const []const u8 {
    if (std.mem.find(u8, command, "$(") != null or std.mem.findScalar(u8, command, '`') != null) return null;
    var words: std.ArrayList([]const u8) = .empty;
    var start: ?usize = null;
    var quote: ?u8 = null;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const char = command[i];
        if (quote) |open| {
            if (char == open) quote = null else if (char == '\\' and open == '"') i += 1;
            continue;
        }
        switch (char) {
            ' ', '\t' => {
                if (start) |from| try words.append(arena, command[from..i]);
                start = null;
                continue;
            },
            '\n', ';', '&', '|', '<', '>', '(', ')' => break,
            '#' => if (start == null) break,
            '\'', '"' => quote = char,
            '\\' => {
                if (start == null) start = i;
                i += 1;
                continue;
            },
            else => {},
        }
        if (start == null) start = i;
    }
    if (quote != null or i > command.len) return null;
    if (start) |from| try words.append(arena, command[from..i]);
    return words.items;
}

test "only the options that still apply are kept" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "claude", "" },
        .{ "claude \"fix it\"", "" },
        .{ "claude --model opus --add-dir ../lib ../doc --verbose 'fix it'", " --model opus --add-dir ../lib ../doc --verbose" },
        .{ "claude --model=opus \"--verbose\"", " --model=opus" },
        .{ "claude --append-system-prompt \"be \\\"brief\\\"; ok\" go", " --append-system-prompt \"be \\\"brief\\\"; ok\"" },
        .{ "claude --worktree fix --effort high", " --effort high" },
        .{ "claude --unknown x --effort high", " --effort high" },
        .{ "claude --effort high; exec sh --verbose", " --effort high" },
        .{ "claude --add-dir a\\ b -- --verbose", " --add-dir a\\ b" },
        .{ "claude --verbose --model", " --verbose" },
        .{ "claude --model \"$(cat model)\"", "" },
        .{ "claude --model \"opus", "" },
        .{ "claude --model opus\\", "" },
    }) |case| {
        errdefer std.debug.print("command: {s}\n", .{case[0]});
        try std.testing.expectEqualStrings(case[1], try keep(arena.allocator(), case[0]));
    }
}
