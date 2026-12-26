//! The part of KDL that the workspace files use: nodes, quoted strings, bare numbers and words,
//! properties, children and comments.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = struct { text: []const u8, quoted: bool };

pub const Property = struct { name: []const u8, value: Value };

pub const Node = struct {
    name: []const u8,
    line: usize,
    values: []const Value,
    properties: []const Property,
    children: []const Node,
};

pub const Problem = struct {
    line: usize = 0,
    message: []const u8 = "",
};

pub const Error = error{InvalidSyntax} || Allocator.Error;

const max_depth = 8;

pub fn parse(arena: Allocator, text: []const u8, problem: *Problem) Error![]const Node {
    var parser: Parser = .{ .arena = arena, .text = text, .problem = problem };
    if (!std.unicode.utf8ValidateSlice(text)) return parser.fail("the file is not UTF-8");
    return parser.nodes(0);
}

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    problem: *Problem,
    at: usize = 0,
    line: usize = 1,

    fn fail(self: *Parser, message: []const u8) error{InvalidSyntax} {
        self.problem.* = .{ .line = self.line, .message = message };
        return error.InvalidSyntax;
    }

    fn peek(self: *const Parser) ?u8 {
        return if (self.at < self.text.len) self.text[self.at] else null;
    }

    fn startsWith(self: *const Parser, prefix: []const u8) bool {
        return std.mem.startsWith(u8, self.text[self.at..], prefix);
    }

    fn skipSpace(self: *Parser) Error!void {
        while (self.peek()) |char| {
            if (char == ' ' or char == '\t' or char == '\r') {
                self.at += 1;
            } else if (self.startsWith("//")) {
                self.at = std.mem.findScalarPos(u8, self.text, self.at, '\n') orelse self.text.len;
            } else if (self.startsWith("/*")) {
                const end = std.mem.findPos(u8, self.text, self.at + 2, "*/") orelse
                    return self.fail("this comment does not end");
                self.line += std.mem.countScalar(u8, self.text[self.at..end], '\n');
                self.at = end + 2;
            } else return;
        }
    }

    fn nodes(self: *Parser, depth: usize) Error![]const Node {
        if (depth > max_depth) return self.fail("too many nested blocks");
        const opened_on = self.line;
        var list: std.ArrayList(Node) = .empty;
        while (true) {
            try self.skipSpace();
            const char = self.peek() orelse {
                if (depth == 0) return list.items;
                self.line = opened_on;
                return self.fail("this block has no closing }");
            };
            switch (char) {
                '\n' => {
                    self.at += 1;
                    self.line += 1;
                },
                ';' => self.at += 1,
                '}' => {
                    if (depth == 0) return self.fail("this } closes nothing");
                    self.at += 1;
                    return list.items;
                },
                else => try list.append(self.arena, try self.node(depth)),
            }
        }
    }

    fn node(self: *Parser, depth: usize) Error!Node {
        const line = self.line;
        const name = try self.word();
        var values: std.ArrayList(Value) = .empty;
        var properties: std.ArrayList(Property) = .empty;
        var children: []const Node = &.{};
        var has_children = false;
        while (true) {
            const before = self.at;
            try self.skipSpace();
            switch (self.peek() orelse '\n') {
                '\n', ';', '}' => break,
                else => {},
            }
            if (has_children) return self.fail("expected a new line after }");
            if (self.peek() == '{') {
                self.at += 1;
                children = try self.nodes(depth + 1);
                has_children = true;
                continue;
            }
            if (self.at == before) return self.fail("expected a space");
            if (self.peek() == '"') {
                try values.append(self.arena, try self.string());
                continue;
            }
            const text = try self.word();
            if (self.peek() != '=') {
                try values.append(self.arena, .{ .text = text, .quoted = false });
                continue;
            }
            self.at += 1;
            for (properties.items) |property| {
                if (std.mem.eql(u8, property.name, text)) return self.fail("this property appears twice");
            }
            try properties.append(self.arena, .{
                .name = text,
                .value = if (self.peek() == '"') try self.string() else .{ .text = try self.word(), .quoted = false },
            });
        }
        return .{
            .name = name,
            .line = line,
            .values = values.items,
            .properties = properties.items,
            .children = children,
        };
    }

    fn word(self: *Parser) Error![]const u8 {
        const start = self.at;
        while (self.peek()) |char| : (self.at += 1) {
            if (!std.ascii.isAlphanumeric(char) and std.mem.findScalar(u8, "-_.+", char) == null) break;
        }
        if (self.at == start) return self.fail("unexpected character");
        return self.text[start..self.at];
    }

    fn string(self: *Parser) Error!Value {
        self.at += 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            const char = self.peek() orelse '\n';
            if (char == '\n') return self.fail("this string has no closing \"");
            self.at += 1;
            switch (char) {
                '"' => return .{ .text = out.items, .quoted = true },
                '\\' => {
                    const escaped = self.peek() orelse '\n';
                    try out.append(self.arena, switch (escaped) {
                        '"', '\\' => escaped,
                        'n' => '\n',
                        't' => '\t',
                        else => return self.fail("unknown escape in this string"),
                    });
                    self.at += 1;
                },
                else => try out.append(self.arena, char),
            }
        }
    }
};

fn expectProblem(line: usize, message: []const u8, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var problem: Problem = .{};
    try std.testing.expectError(error.InvalidSyntax, parse(arena.allocator(), text, &problem));
    try std.testing.expectEqualStrings(message, problem.message);
    try std.testing.expectEqual(line, problem.line);
}

test "nodes carry values, properties, children and their line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var problem: Problem = .{};
    const nodes = try parse(arena.allocator(),
        \\// a comment
        \\/* two
        \\lines */ first 50 "a \"b\" \\ c" height=35 { child; other "x" }
        \\second
    , &problem);
    try std.testing.expectEqual(2, nodes.len);
    try std.testing.expectEqual(3, nodes[0].line);
    try std.testing.expectEqualStrings("50", nodes[0].values[0].text);
    try std.testing.expectEqualStrings("a \"b\" \\ c", nodes[0].values[1].text);
    try std.testing.expectEqualStrings("35", nodes[0].properties[0].value.text);
    try std.testing.expectEqualStrings("other", nodes[0].children[1].name);
    try std.testing.expectEqualStrings("second", nodes[1].name);
    try std.testing.expectEqual(4, nodes[1].line);
}

test "malformed text names the line" {
    try expectProblem(2, "this block has no closing }", "\ncolumn {\n run \"a\"\n");
    try expectProblem(1, "this } closes nothing", "}");
    try expectProblem(2, "this string has no closing \"", "a\nrun \"b\nc\"");
    try expectProblem(1, "unknown escape in this string", "run \"\\x\"");
    try expectProblem(1, "this comment does not end", "/* a");
    try expectProblem(1, "unexpected character", "/-column 50");
    try expectProblem(1, "expected a space", "run\"a\"");
    try expectProblem(1, "expected a new line after }", "a { b } c");
    try expectProblem(1, "this property appears twice", "a b=1 b=2");
    try expectProblem(1, "too many nested blocks", "a{a{a{a{a{a{a{a{a{a{");
    try expectProblem(1, "the file is not UTF-8", "\xff");
}
