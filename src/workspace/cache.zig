const std = @import("std");
const Allocator = std.mem.Allocator;
const Message = @import("types.zig").Message;
const Transcript = @import("transcript.zig").Transcript;

/// Change it with the format, and with what `transcript.read` keeps.
const magic = "wmcr-transcripts-1\n";
const header_len = magic.len + @sizeOf(u64);
const endian: std.builtin.Endian = .little;

/// The result points into one buffer that is never freed on its own.
pub fn load(arena: Allocator, io: std.Io, path: []const u8) ![]Transcript {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
    errdefer arena.free(bytes);
    if (bytes.len < header_len or !std.mem.startsWith(u8, bytes, magic)) return error.Corrupt;
    const payload = bytes[header_len..];
    if (std.mem.readInt(u64, bytes[magic.len..header_len], endian) != std.hash.Wyhash.hash(0, payload)) return error.Corrupt;

    var reader: std.Io.Reader = .fixed(payload);
    var transcripts: std.ArrayList(Transcript) = .empty;
    while (reader.bufferedLen() > 0) {
        var transcript: Transcript = .{
            .path = try takeText(&reader),
            .size = try reader.takeInt(u64, endian),
            .mtime = try reader.takeInt(i64, endian),
            .title = try takeText(&reader),
            .folder = try takeText(&reader),
            .last_used = try reader.takeInt(i64, endian),
        };
        const messages = try arena.alloc(Message, try reader.takeInt(u32, endian));
        for (messages) |*message| message.* = .{
            .from = if (try reader.takeByte() == 0) .user else .claude,
            .text = try takeText(&reader),
        };
        transcript.messages = messages;
        try transcripts.append(arena, transcript);
    }
    return transcripts.items;
}

/// Replaces the file in one step. Only the user can read it.
pub fn save(gpa: Allocator, io: std.Io, path: []const u8, transcripts: []const Transcript) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const writer = &out.writer;
    try writer.writeAll(magic);
    try writer.writeInt(u64, 0, endian);
    for (transcripts) |transcript| {
        try writeText(writer, transcript.path);
        try writer.writeInt(u64, transcript.size, endian);
        try writer.writeInt(i64, transcript.mtime, endian);
        try writeText(writer, transcript.title);
        try writeText(writer, transcript.folder);
        try writer.writeInt(i64, transcript.last_used, endian);
        try writer.writeInt(u32, @intCast(transcript.messages.len), endian);
        for (transcript.messages) |message| {
            try writer.writeByte(@intFromBool(message.from == .claude));
            try writeText(writer, message.text);
        }
    }
    const bytes = out.written();
    std.mem.writeInt(u64, bytes[magic.len..header_len], std.hash.Wyhash.hash(0, bytes[header_len..]), endian);

    const cwd = std.Io.Dir.cwd();
    _ = try cwd.createDirPathStatus(io, std.fs.path.dirname(path).?, .fromMode(0o700));
    var file = try cwd.createFileAtomic(io, path, .{ .permissions = .fromMode(0o600), .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

fn takeText(reader: *std.Io.Reader) ![]const u8 {
    return reader.take(try reader.takeInt(u32, endian));
}

fn writeText(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeInt(u32, @intCast(text.len), endian);
    try writer.writeAll(text);
}
