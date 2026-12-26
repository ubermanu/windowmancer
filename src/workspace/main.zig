const std = @import("std");
const build_options = @import("build_options");
const App = @import("App.zig");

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
        .new => App.new(init) catch |err| try report(init, err),
        .@"resume" => App.@"resume"(init) catch |err| try report(init, err),
    }
}

/// Key bindings have no terminal, so the error goes to a notification as well.
fn report(init: std.process.Init, err: anyerror) !void {
    const words = switch (err) {
        error.LayoutChanged => "The layout file changed while you were reading it. Nothing was opened.",
        error.WindowAmbiguous => "This conversation is open, but several windows could hold it.",
        error.WindowNotFound => "This conversation is open, but not in a window.",
        error.TerminalNotSet => "Set TERMINAL to your terminal, such as ghostty.",
        error.WindowsMissing => "Some windows did not open. Run wmcr-workspace in a terminal to see which.",
        else => @errorName(err),
    };
    if (std.process.spawn(init.io, .{ .argv = &.{ "notify-send", "windowmancer", words }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore })) |child| {
        var notification = child;
        _ = notification.wait(init.io) catch {};
    } else |_| {}
    try fail(init.io, try std.fmt.allocPrint(init.arena.allocator(), "wmcr-workspace: {s}\n", .{words}));
}

fn print(io: std.Io, text: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, text);
}

fn fail(io: std.Io, text: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(io, text);
    std.process.exit(1);
}

test {
    _ = App;
    _ = @import("types.zig");
    _ = @import("Icons.zig");
    _ = @import("Keyboard.zig");
    _ = @import("png.zig");
    _ = @import("wrap.zig");
    _ = @import("Canvas.zig");
    _ = @import("Surface.zig");
    _ = @import("Transcripts.zig");
    _ = @import("cache.zig");
    _ = @import("claude_options.zig");
    _ = @import("folders.zig");
    _ = @import("fold.zig");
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
