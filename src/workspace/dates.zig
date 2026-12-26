const std = @import("std");
const epoch = std.time.epoch;

const day_seconds = std.time.s_per_day;
const weekdays = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };
const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

pub const Clock = struct {
    /// Seconds since the epoch.
    now: i64,
    /// Seconds to add to UTC.
    utc_offset: i32 = 0,

    /// "today", "yesterday", "Wednesday", "30 Nov" or "30 Nov 2025".
    pub fn day(self: Clock, arena: std.mem.Allocator, seconds: i64) std.mem.Allocator.Error![]const u8 {
        const today = self.dayNumber(self.now);
        const then = self.dayNumber(seconds);
        if (then >= today) return "today";
        if (then == today - 1) return "yesterday";
        if (today - then < 7) return weekdays[@intCast(@mod(then + 3, 7))];
        const date = calendar(then);
        const month_day = date.calculateMonthDay();
        const month = months[month_day.month.numeric() - 1];
        if (date.year == calendar(today).year) return arena.print("{d} {s}", .{ month_day.day_index + 1, month });
        return arena.print("{d} {s} {d}", .{ month_day.day_index + 1, month, date.year });
    }

    /// Adds the time to the last two days.
    pub fn dayAndTime(self: Clock, arena: std.mem.Allocator, seconds: i64) std.mem.Allocator.Error![]const u8 {
        const name = try self.day(arena, seconds);
        if (self.dayNumber(seconds) < self.dayNumber(self.now) - 1) return name;
        const minutes: u32 = @intCast(@divFloor(@mod(seconds +| self.utc_offset, day_seconds), 60));
        return arena.print("{s} {d:0>2}:{d:0>2}", .{ name, minutes / 60, minutes % 60 });
    }

    fn dayNumber(self: Clock, seconds: i64) i64 {
        return @divFloor(seconds +| self.utc_offset, day_seconds);
    }

    fn calendar(number: i64) epoch.YearAndDay {
        const last_day = 20_000_000;
        return (epoch.EpochDay{ .day = @intCast(std.math.clamp(number, 0, last_day)) }).calculateYearDay();
    }
};

test "days are named from the nearest to the farthest" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saturday = 1798286400; // 2026-12-26 12:00 UTC
    const clock: Clock = .{ .now = saturday };
    const expect = std.testing.expectEqualStrings;
    try expect("today", try clock.day(a, saturday));
    try expect("today", try clock.day(a, saturday + 90 * day_seconds));
    try expect("yesterday", try clock.day(a, saturday - day_seconds));
    try expect("Wednesday", try clock.day(a, saturday - 3 * day_seconds));
    try expect("Sunday", try clock.day(a, saturday - 6 * day_seconds));
    try expect("19 Dec", try clock.day(a, saturday - 7 * day_seconds));
    try expect("26 Dec 2025", try clock.day(a, saturday - 365 * day_seconds));
    try expect("1 Jan 1970", try clock.day(a, std.math.minInt(i64)));
    try expect("yesterday 12:00", try clock.dayAndTime(a, saturday - day_seconds));
    try expect("Wednesday", try clock.dayAndTime(a, saturday - 3 * day_seconds));
}

test "the offset moves midnight" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const midnight_in_paris = 1798239600;
    const clock: Clock = .{ .now = midnight_in_paris + 60, .utc_offset = 3600 };
    try std.testing.expectEqualStrings("today 00:00", try clock.dayAndTime(arena.allocator(), midnight_in_paris));
    try std.testing.expectEqualStrings("yesterday 23:59", try clock.dayAndTime(arena.allocator(), midnight_in_paris - 1));
}
