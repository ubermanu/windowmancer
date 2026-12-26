const std = @import("std");
const App = @import("App.zig");

const usage =
    \\Usage: wmcrctl workspace <command>
    \\
    \\Commands:
    \\  new [FOLDER]   Open the windows of a folder in a new context.
    \\  resume [ID]    Open a past Claude conversation again.
    \\
    \\Without FOLDER or ID, a screen lets you pick one.
    \\
;

const Command = enum { new, @"resume", @"-h", @"--help" };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const command = if (args.len == 2 or args.len == 3) std.meta.stringToEnum(Command, args[1]) else null;
    const target: ?[]const u8 = if (args.len == 3) args[2] else null;
    const result = switch (command orelse return fail(init.io, usage)) {
        .@"-h", .@"--help" => return print(init.io, usage),
        .new => if (target) |folder| App.newIn(init, folder) else App.new(init),
        .@"resume" => if (target) |id| App.resumeId(init, id) else App.@"resume"(init),
    };
    result catch |err| try report(init, err);
}

/// Key bindings have no terminal, so the error goes to a notification as well.
fn report(init: std.process.Init, err: anyerror) !void {
    const words = switch (err) {
        error.ConversationNotFound => "No conversation has this ID.",
        error.FolderNotFound => "This folder does not exist.",
        error.InvalidSyntax => "The layout file has a mistake. Run wmcrctl workspace in a terminal to see the line.",
        error.LayoutNotAllowed => "Someone else may have written this layout file. Run wmcrctl workspace new and pick the folder to approve it.",
        error.LayoutChanged => "The layout file changed while you were reading it. Nothing was opened.",
        error.WindowAmbiguous => "This conversation is open, but several windows could hold it.",
        error.WindowNotFound => "This conversation is open, but not in a window.",
        error.TerminalNotSet => "Set TERMINAL to your terminal, such as ghostty.",
        error.WindowsMissing => "Some windows did not open. Run wmcrctl workspace in a terminal to see which.",
        else => @errorName(err),
    };
    if (std.process.spawn(init.io, .{ .argv = &.{ "notify-send", "windowmancer", words }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore })) |child| {
        var notification = child;
        _ = notification.wait(init.io) catch {};
    } else |_| {}
    try fail(init.io, try std.fmt.allocPrint(init.arena.allocator(), "wmcrctl: {s}\n", .{words}));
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
