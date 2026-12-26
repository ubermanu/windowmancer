const std = @import("std");

pub const Command = union(enum) {
    run: []const u8,
    open: []const u8,

    pub fn text(self: Command) []const u8 {
        return switch (self) {
            inline else => |s| s,
        };
    }
};

pub const Tile = struct {
    command: Command,
    /// Percent of the column. Tiles without one share what is left.
    height: ?u8 = null,
    /// Set once the tile has run Claude.
    session_id: ?[]const u8 = null,
};

pub const Column = struct {
    /// Percent of the screen. Columns without one share what is left.
    width: ?u8 = null,
    tiles: []const Tile,
};

pub const Layout = struct {
    columns: []const Column,

    pub const claude_only: Layout = .{ .columns = &.{.{ .tiles = &.{.{ .command = .{ .run = "claude" } }} }} };

    /// For the folders without a layout file.
    pub const default: Layout = .{ .columns = &.{
        .{ .width = 50, .tiles = &.{.{ .command = .{ .run = "claude" } }} },
        .{ .width = 50, .tiles = &.{
            .{ .command = .{ .run = "${EDITOR:-vi} ." }, .height = 65 },
            .{ .command = .{ .run = "${SHELL:-sh}" }, .height = 35 },
        } },
    } };

    pub fn windowCount(self: Layout) usize {
        var count: usize = 0;
        for (self.columns) |column| count += column.tiles.len;
        return count;
    }
};

pub const FolderLayout = struct {
    layout: Layout,
    origin: Origin,

    pub const Origin = enum {
        /// The folder has no layout file.
        default,
        /// The user wrote the file, or allowed its current content.
        trusted,
        /// Someone else wrote the file.
        untrusted,
    };
};

pub const Folder = struct {
    /// Absolute.
    path: []const u8,
    /// Seconds since the epoch. Null when never used with Claude.
    last_used: ?i64 = null,
    exists: bool = true,
};

pub const Message = struct {
    from: enum { user, claude },
    text: []const u8,
};

pub const Conversation = struct {
    session_id: []const u8,
    title: []const u8,
    /// Absolute.
    folder: []const u8,
    folder_exists: bool,
    /// Seconds since the epoch.
    last_used: i64,
    /// Process of the running Claude.
    open_pid: ?i32 = null,
};

pub const Match = struct {
    conversation: Conversation,
    /// The first message that contains the query, when the title does not.
    said: ?[]const u8 = null,
};

pub const Outcome = union(enum) {
    cancelled,
    start: Start,
    @"resume": Resume,
    go_to: Conversation,

    pub const Start = struct { folder: Folder, layout: Layout, allow: bool = false };
    pub const Resume = struct { conversation: Conversation, layout: Layout };
};

test "a layout counts the windows of all its columns" {
    const tile: Tile = .{ .command = .{ .run = "claude" } };
    const layout: Layout = .{ .columns = &.{ .{ .tiles = &.{tile} }, .{ .tiles = &.{ tile, tile } } } };
    try std.testing.expectEqual(3, layout.windowCount());
    try std.testing.expectEqual(1, Layout.claude_only.windowCount());
}
