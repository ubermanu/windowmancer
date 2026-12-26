const std = @import("std");

/// Byte offset of the first place that has the needle, whatever the case of ASCII, Latin-1 and œ.
/// The match is as long as the needle.
pub fn find(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    const first = lower(0, needle[0]);
    outer: for (0..haystack.len - needle.len + 1) |at| {
        if (std.ascii.toLower(haystack[at]) != first) continue;
        for (1..needle.len) |i| {
            if (lower(haystack[at + i - 1], haystack[at + i]) != lower(needle[i - 1], needle[i])) continue :outer;
        }
        return at;
    }
    return null;
}

/// UTF-8 writes both cases of these letters with the same first byte.
fn lower(previous: u8, byte: u8) u8 {
    return switch (previous) {
        0xc3 => if (byte >= 0x80 and byte <= 0x9e and byte != 0x97) byte + 0x20 else byte,
        0xc5 => if (byte == 0x92) 0x93 else byte,
        else => std.ascii.toLower(byte),
    };
}

test "case is ignored, with accents too" {
    const expect = std.testing.expectEqual;
    try expect(3, find("un ÉTÉ", "été"));
    try expect(0, find("été", "ÉTÉ"));
    try expect(0, find("ŒUVRE", "œuvre"));
    try expect(4, find("The Date", "dATE"));
    try expect(null, find("ete", "été"));
    try expect(null, find("×", "÷"));
    try expect(null, find("a", "ab"));
    try expect(0, find("a", ""));
}
