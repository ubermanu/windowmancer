const std = @import("std");
const Allocator = std.mem.Allocator;
const fold = @import("fold.zig");

const longest_excerpt = 4000;

pub const Excerpt = struct {
    text: []const u8,
    hit: ?Hit = null,

    pub const Hit = struct { start: usize, end: usize };
};

pub fn find(haystack: []const u8, query: []const u8) ?usize {
    if (query.len == 0) return null;
    return fold.find(haystack, query);
}

/// One line of valid UTF-8: no control characters, single spaces.
pub fn clean(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var points: Points = .{ .rest = raw };
    var space = false;
    while (points.next()) |point| {
        const code = point.code orelse std.unicode.replacement_character;
        if (isSpace(code) or isControl(code)) {
            space = out.items.len > 0;
            continue;
        }
        if (isHidden(code) and code != 0x200c and code != 0x200d) continue;
        if (space) try out.append(arena, ' ');
        space = false;
        try out.appendSlice(arena, if (point.code == null) &std.unicode.replacement_character_utf8 else point.bytes);
    }
    return out.items;
}

/// Shows what `clean` would remove, so that a command cannot hide a part of itself.
pub fn escape(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var points: Points = .{ .rest = raw };
    while (points.next()) |point| {
        const code = point.code orelse {
            try out.print(arena, "\\x{x:0>2}", .{point.bytes[0]});
            continue;
        };
        switch (code) {
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\t' => try out.appendSlice(arena, "\\t"),
            else => if (isControl(code) or isHidden(code) or (code != ' ' and isSpace(code)))
                try out.print(arena, "\\u{{{x}}}", .{code})
            else
                try out.appendSlice(arena, point.bytes),
        }
    }
    return out.items;
}

/// The text from at most `lead` words before the first hit.
pub fn excerpt(arena: Allocator, raw: []const u8, query: []const u8, lead: usize) Allocator.Error!Excerpt {
    const start = if (find(raw, query)) |at| leadStart(raw, at, lead) else 0;
    var end = @min(raw.len, start + longest_excerpt);
    while (end > start and end < raw.len and isContinuation(raw[end])) end -= 1;

    const words = try clean(arena, raw[start..end]);
    const text = if (start > 0) try arena.print("… {s}", .{words}) else words;
    const at = find(text, query) orelse return .{ .text = text };
    return .{ .text = text, .hit = .{ .start = at, .end = at + query.len } };
}

fn leadStart(raw: []const u8, at: usize, lead: usize) usize {
    const farthest = lead * 24;
    var words: usize = 0;
    var i = at;
    while (i > 0) : (i -= 1) {
        if (std.ascii.isWhitespace(raw[i - 1])) {
            words += 1;
            if (words > lead) return i;
        }
        if (at - i >= farthest and !isContinuation(raw[i])) return i;
    }
    return 0;
}

pub fn isContinuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

fn isControl(code: u21) bool {
    return code < 0x20 or (code >= 0x7f and code < 0xa0);
}

fn isSpace(code: u21) bool {
    return switch (code) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

fn isHidden(code: u21) bool {
    return switch (code) {
        0xad, 0x34f, 0x61c, 0x115f, 0x1160, 0x17b4, 0x17b5, 0x180b...0x180f, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x206f, 0x3164, 0xfe00...0xfe0f, 0xfeff, 0xffa0, 0xfff0...0xfffb, 0xe0000...0xe0fff => true,
        else => false,
    };
}

const Points = struct {
    rest: []const u8,

    const Point = struct { bytes: []const u8, code: ?u21 };

    fn next(self: *Points) ?Point {
        if (self.rest.len == 0) return null;
        const length = std.unicode.utf8ByteSequenceLength(self.rest[0]) catch return self.take(1, null);
        if (length > self.rest.len) return self.take(1, null);
        const code = std.unicode.utf8Decode(self.rest[0..length]) catch return self.take(1, null);
        return self.take(length, code);
    }

    fn take(self: *Points, length: usize, code: ?u21) Point {
        defer self.rest = self.rest[length..];
        return .{ .bytes = self.rest[0..length], .code = code };
    }
};

const testing = std.testing;

test "clean text is one line of valid UTF-8" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("one two é", try clean(a, "\n one\t\r\n two\x1b é \x00"));
    try testing.expectEqualStrings("\u{fffd}a\u{fffd}\u{fffd}", try clean(a, "\xffa\xe2\x82"));
    try testing.expectEqualStrings("evil", try clean(a, "\u{202e}evil\u{200b}"));
    try testing.expectEqualStrings("", try clean(a, " \n "));
    try testing.expectEqualStrings("", try clean(a, ""));
}

test "an escaped command shows its hidden characters" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        "a  b\\n\\u{1b}\\u{202e}\\u{a0}\\u{fe00}\\u{fe0f}\\xffé",
        try escape(arena.allocator(), "a  b\n\x1b\u{202e}\u{a0}\u{fe00}\u{fe0f}\xffé"),
    );
}

test "an excerpt starts a few words before the hit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const far = try excerpt(a, "one two three four five six DATE seven", "date", 2);
    try testing.expectEqualStrings("… five six DATE seven", far.text);
    try testing.expectEqualStrings("DATE", far.text[far.hit.?.start..far.hit.?.end]);
    const near = try excerpt(a, "no date", "date", 2);
    try testing.expectEqualStrings("no date", near.text);
    try testing.expectEqual(null, (try excerpt(a, "nothing", "date", 2)).hit);
    try testing.expectEqual(null, (try excerpt(a, "nothing", "", 2)).hit);
}

test "an excerpt never splits a character" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const repeat = @import("fakes.zig").repeat;
    const long = repeat("é", 5000) ++ "x" ++ repeat("é", 5000);
    const cut = try excerpt(arena.allocator(), long, "x", 4);
    try testing.expect(std.mem.find(u8, cut.text, "\u{fffd}") == null);
    try testing.expect(cut.text.len < longest_excerpt + 10);
    try testing.expect(cut.hit != null);
}
