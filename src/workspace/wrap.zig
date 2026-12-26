const std = @import("std");

pub const Line = struct {
    /// Byte range in the text.
    start: usize,
    end: usize,
    width: i32,
    ellipsis: bool = false,
};

pub const ellipsis = '…';

/// Splits a text into lines. `Font` has `fn advance(self, codepoint: u21) i32`.
pub fn Wrapper(comptime Font: type) type {
    return struct {
        const Self = @This();

        font: Font,
        text: []const u8,
        width: i32,
        max_lines: usize,
        position: usize = 0,
        count: usize = 0,

        pub fn init(font: Font, text: []const u8, width: i32, max_lines: usize) Self {
            return .{ .font = font, .text = std.mem.trimEnd(u8, text, "\r\n"), .width = width, .max_lines = max_lines };
        }

        pub fn next(self: *Self) ?Line {
            if (self.count == self.max_lines or self.position == self.text.len) return null;
            self.count += 1;
            const line, const after = self.fit();
            if (self.count == self.max_lines and after < self.text.len) return self.truncate();
            self.position = after;
            return line;
        }

        /// The next line, and where the one after it starts.
        fn fit(self: *Self) struct { Line, usize } {
            const start = self.position;
            var line: Line = .{ .start = start, .end = start, .width = 0 };
            var word_end: ?Line = null;
            var break_at: ?struct { Line, usize } = null;
            var after_space = true;
            var i = start;
            while (i < self.text.len) {
                line.end = i;
                const codepoint = decode(self.text, &i);
                if (codepoint == '\n') return .{ line, i };
                const space = isSpace(codepoint);
                if (space and !after_space) word_end = line;
                after_space = space;

                const advance = self.font.advance(codepoint);
                if (line.width + advance > self.width and line.end > start) {
                    if (space) return .{ word_end orelse line, self.skipSpaces(line.end) };
                    return break_at orelse .{ line, line.end };
                }
                line.width += advance;
                if (space) if (word_end) |end| {
                    break_at = .{ end, i };
                };
            }
            line.end = self.text.len;
            return .{ line, self.text.len };
        }

        fn truncate(self: *Self) Line {
            const mark = self.font.advance(ellipsis);
            var line: Line = .{ .start = self.position, .end = self.position, .width = mark, .ellipsis = true };
            var width = mark;
            var i = self.position;
            while (i < self.text.len) {
                const codepoint = decode(self.text, &i);
                width += self.font.advance(codepoint);
                if (codepoint == '\n' or width > self.width) break;
                if (!isSpace(codepoint)) {
                    line.end = i;
                    line.width = width;
                }
            }
            return line;
        }

        fn skipSpaces(self: *Self, from: usize) usize {
            const next_word = std.mem.findNonePos(u8, self.text, from, " \t\r") orelse return self.text.len;
            return if (self.text[next_word] == '\n') next_word + 1 else next_word;
        }
    };
}

/// Moves past one codepoint. An invalid byte counts as a replacement character.
pub fn decode(text: []const u8, i: *usize) u21 {
    const rest = text[i.*..];
    if (std.unicode.utf8ByteSequenceLength(rest[0])) |len| {
        if (len <= rest.len) if (std.unicode.utf8Decode(rest[0..len])) |codepoint| {
            i.* += len;
            return codepoint;
        } else |_| {};
    } else |_| {}
    i.* += 1;
    return std.unicode.replacement_character;
}

fn isSpace(codepoint: u21) bool {
    return codepoint == ' ' or codepoint == '\t' or codepoint == '\r';
}

const testing = std.testing;

const Fixed = struct {
    fn advance(_: Fixed, _: u21) i32 {
        return 10;
    }
};

fn expectLines(expected: []const []const u8, text: []const u8, width: i32, max_lines: usize) !void {
    var wrapper: Wrapper(Fixed) = .init(.{}, text, width, max_lines);
    for (expected) |want| {
        const line = wrapper.next() orelse return error.TooFewLines;
        var buffer: [256]u8 = undefined;
        const got = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ text[line.start..line.end], if (line.ellipsis) "…" else "" });
        try testing.expectEqualStrings(want, got);
        if (std.unicode.utf8CountCodepoints(got)) |count| {
            try testing.expectEqual(@as(i32, @intCast(count * 10)), line.width);
        } else |_| {}
    }
    try testing.expectEqual(null, wrapper.next());
}

test "wraps at words" {
    try expectLines(&.{ "one two", "three" }, "one two three", 80, 9);
    try expectLines(&.{ "one two", "three" }, "one two   three", 70, 9);
}

test "breaks a word that is longer than the line" {
    try expectLines(&.{ "a", "long", "word" }, "a longword", 40, 9);
    try expectLines(&.{ "é", "é" }, "éé", 1, 9);
}

test "ends with an ellipsis when lines are missing" {
    try expectLines(&.{"one t…"}, "one two three", 60, 1);
    try expectLines(&.{"one…"}, "one two three", 50, 1);
    try expectLines(&.{ "one", "tw…" }, "one two three", 35, 2);
    try expectLines(&.{"…"}, "one two", 0, 1);
}

test "keeps a text that fits exactly" {
    try expectLines(&.{"one two"}, "one two", 70, 1);
    try expectLines(&.{ "one", "two" }, "one two", 30, 2);
}

test "breaks at newlines and keeps empty lines" {
    try expectLines(&.{ "a", "", "b" }, "a\n\nb\n", 100, 9);
    try expectLines(&.{ "one", "two" }, "one \ntwo", 30, 9);
    try expectLines(&.{"a…"}, "a\nb", 100, 1);
}

test "keeps the spaces at both ends, for text being typed" {
    try expectLines(&.{"  a "}, "  a ", 100, 1);
}

test "an empty text has no lines" {
    try expectLines(&.{}, "", 100, 3);
    try expectLines(&.{}, "\n", 100, 3);
    try expectLines(&.{}, "text", 100, 0);
}

test "invalid bytes take the room of one character each" {
    try expectLines(&.{ "\xff\xfe", "\xe2\x82" }, "\xff\xfe\xe2\x82", 20, 9);
    try expectLines(&.{"\xf0a"}, "\xf0a", 20, 1);
}

test "invalid bytes decode one by one to replacement characters" {
    const text = "\xff\x80\xed\xa0é\xc3";
    var i: usize = 0;
    for ([_]u21{ 0xfffd, 0xfffd, 0xfffd, 0xfffd, 'é', 0xfffd }) |expected| try testing.expectEqual(expected, decode(text, &i));
    try testing.expectEqual(text.len, i);
}

test "any bytes, at any width, give lines inside the text" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..2000) |_| {
        var bytes: [40]u8 = undefined;
        random.bytes(&bytes);
        for (&bytes) |*byte| if (random.boolean()) {
            byte.* = " \n\ta"[random.uintLessThan(usize, 4)];
        };
        const width = random.intRangeAtMost(i32, -5, 100);
        var wrapper: Wrapper(Fixed) = .init(.{}, &bytes, width, random.uintAtMost(usize, 60));
        var last: usize = 0;
        while (wrapper.next()) |line| {
            try testing.expect(last <= line.start and line.start <= line.end and line.end <= bytes.len);
            try testing.expect(line.width <= @max(width, 10));
            last = line.end;
        }
    }
}
