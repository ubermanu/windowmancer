const std = @import("std");
const build_options = @import("build_options");

const usage =
    \\Usage: wmcr-workspace <command>
    \\
    \\Commands:
    \\  new      Pick a folder and open its windows in a new context.
    \\  resume   Pick a past Claude conversation and open it again.
    \\
    \\Options:
    \\  -h, --help   Print this help message and exit.
    \\  --version    Print the version number and exit.
    \\
;

const Command = enum { new, @"resume", @"-h", @"--help", @"--version" };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const command = if (args.len == 2) std.meta.stringToEnum(Command, args[1]) else null;
    switch (command orelse return fail(init.io, usage)) {
        .@"-h", .@"--help" => try print(init.io, usage),
        .@"--version" => try print(init.io, build_options.version ++ "\n"),
        .new, .@"resume" => return fail(init.io, "wmcr-workspace: not wired yet\n"),
    }
}

fn print(io: std.Io, text: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, text);
}

fn fail(io: std.Io, text: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(io, text);
    std.process.exit(1);
}

test {
    _ = @import("types.zig");
    _ = @import("Canvas.zig");
    _ = @import("Surface.zig");
    _ = @import("Transcripts.zig");
    _ = @import("cache.zig");
    _ = @import("folders.zig");
    _ = @import("transcript.zig");
    _ = @import("kdl.zig");
    _ = @import("Config.zig");
    _ = @import("layout_file.zig");
    _ = @import("Records.zig");
    _ = @import("Wmcr.zig");
    _ = @import("launch.zig");
    _ = @import("NewScreen.zig");
    _ = @import("ResumeScreen.zig");
    _ = @import("List.zig");
    _ = @import("TextField.zig");
    _ = @import("dates.zig");
    _ = @import("layout_map.zig");
    _ = @import("text.zig");
    _ = @import("theme.zig");
}
