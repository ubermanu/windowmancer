const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Message = @import("types.zig").Message;

/// What the screens need from one session file.
pub const Transcript = struct {
    path: []const u8,
    /// Size and mtime of the file when it was read.
    size: u64 = 0,
    mtime: i64 = 0,
    title: []const u8 = "",
    folder: []const u8 = "",
    last_used: i64 = 0,
    /// Empty unless the user said something.
    messages: []const Message = &.{},

    pub fn sessionId(self: Transcript) []const u8 {
        return std.fs.path.stem(self.path);
    }
};

const max_line = 64 << 20;

const Line = struct {
    type: []const u8 = "",
    isMeta: ?bool = null,
    isSidechain: ?bool = null,
    isCompactSummary: ?bool = null,
    timestamp: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    entrypoint: ?[]const u8 = null,
    aiTitle: ?[]const u8 = null,
    customTitle: ?[]const u8 = null,
    origin: ?Origin = null,
    message: ?struct { content: Value = .null, model: ?[]const u8 = null } = null,
    attachment: ?struct {
        type: []const u8 = "",
        isMeta: ?bool = null,
        commandMode: ?[]const u8 = null,
        origin: ?Origin = null,
        prompt: Value = .null,
    } = null,

    const Origin = struct { kind: ?[]const u8 = null };
    const Kind = enum { user, assistant, attachment, @"ai-title", @"custom-title" };
};

/// Null when `stop` was set before the end. `file` gives the path, size and mtime.
pub fn read(gpa: Allocator, arena: Allocator, io: std.Io, file: Transcript, stop: *const std.atomic.Value(bool)) !?Transcript {
    const handle = try std.Io.Dir.openFileAbsolute(io, file.path, .{});
    defer handle.close(io);
    const buffer = try gpa.alloc(u8, 256 << 10);
    defer gpa.free(buffer);
    var file_reader = handle.reader(io, buffer);
    const reader = &file_reader.interface;

    var line: std.Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var extract: Extract = .{ .gpa = gpa, .arena = arena, .project = std.fs.path.basename(std.fs.path.dirname(file.path).?) };
    defer extract.messages.deinit(gpa);

    var too_long = false;
    while (true) {
        if (stop.load(.monotonic)) return null;
        line.clearRetainingCapacity();
        _ = reader.streamDelimiterLimit(&line.writer, '\n', .limited(max_line)) catch |err| switch (err) {
            error.StreamTooLong => {
                too_long = true;
                continue;
            },
            error.WriteFailed => return error.OutOfMemory,
            error.ReadFailed => return error.ReadFailed,
        };
        if (!too_long) try extract.add(scratch.allocator(), line.written());
        too_long = false;
        _ = scratch.reset(.{ .retain_with_limit = 1 << 20 });
        if (reader.bufferedLen() == 0) break;
        reader.toss(1);
    }
    return try extract.finish(file);
}

const Extract = struct {
    gpa: Allocator,
    arena: Allocator,
    /// Name of the directory that holds the file.
    project: []const u8,
    messages: std.ArrayList(Message) = .empty,
    first_prompt: ?[]const u8 = null,
    ai_title: []const u8 = "",
    custom_title: []const u8 = "",
    folder: []const u8 = "",
    in_project: bool = false,
    scripted: bool = false,
    last_used: ?i64 = null,

    fn add(self: *Extract, scratch: Allocator, text: []const u8) !void {
        if (!mayMatter(text)) return;
        const line = std.json.parseFromSliceLeaky(Line, scratch, text, .{
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .use_last,
            .parse_numbers = false,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        const kind = std.meta.stringToEnum(Line.Kind, line.type) orelse return;

        if (line.cwd) |cwd| try self.addFolder(cwd);
        if (line.entrypoint) |entrypoint| self.scripted = std.mem.startsWith(u8, entrypoint, "sdk-");
        if (line.isMeta orelse false or line.isSidechain orelse false or line.isCompactSummary orelse false) return;
        const before = self.messages.items.len;
        switch (kind) {
            .@"ai-title" => self.ai_title = try self.arena.dupe(u8, line.aiTitle orelse return),
            .@"custom-title" => self.custom_title = try self.arena.dupe(u8, line.customTitle orelse return),
            .user => if (typedByUser(line.origin)) try self.addTexts(scratch, .user, (line.message orelse return).content),
            .assistant => {
                const message = line.message orelse return;
                if (std.mem.eql(u8, message.model orelse "", "<synthetic>")) return;
                try self.addTexts(scratch, .claude, message.content);
            },
            // What the user types while Claude works is only recorded this way.
            .attachment => {
                const queued = line.attachment orelse return;
                if (!std.mem.eql(u8, queued.type, "queued_command")) return;
                if (!std.mem.eql(u8, queued.commandMode orelse "", "prompt")) return;
                if (queued.isMeta orelse false or !typedByUser(queued.origin)) return;
                try self.addTexts(scratch, .user, queued.prompt);
            },
        }
        if (self.messages.items.len == before) return;
        if (epochSeconds(line.timestamp orelse "")) |seconds| self.last_used = seconds;
    }

    fn addTexts(self: *Extract, scratch: Allocator, from: @FieldType(Message, "from"), content: Value) !void {
        switch (content) {
            .string => |text| try self.addText(scratch, from, text),
            .array => |blocks| for (blocks.items) |block| {
                if (block != .object) continue;
                const kind = block.object.get("type") orelse continue;
                const text = block.object.get("text") orelse continue;
                if (kind != .string or text != .string or !std.mem.eql(u8, kind.string, "text")) continue;
                try self.addText(scratch, from, text.string);
            },
            else => {},
        }
    }

    fn addText(self: *Extract, scratch: Allocator, from: @FieldType(Message, "from"), raw: []const u8) !void {
        const text = trim(if (from == .user) try typedText(scratch, raw) else raw);
        if (text.len == 0) return;
        const kept = try self.arena.dupe(u8, text);
        try self.messages.append(self.gpa, .{ .from = from, .text = kept });
        if (from == .user and self.first_prompt == null) self.first_prompt = kept;
    }

    /// Claude finds a session again only from the folder that its project directory is named after.
    fn addFolder(self: *Extract, cwd: []const u8) !void {
        if (self.in_project or !std.fs.path.isAbsolute(cwd)) return;
        self.in_project = isProjectOf(self.project, cwd);
        if (self.in_project or self.folder.len == 0) self.folder = try self.arena.dupe(u8, cwd);
    }

    fn finish(self: *Extract, file: Transcript) !Transcript {
        var result = file;
        result.folder = self.folder;
        if (self.scripted) return result;
        const prompt = self.first_prompt orelse return result;
        result.title = for ([_][]const u8{ self.custom_title, self.ai_title }) |title| {
            if (trim(title).len > 0) break trim(title);
        } else trim(std.mem.sliceTo(prompt, '\n'));
        result.last_used = self.last_used orelse @divFloor(file.mtime, std.time.ns_per_s);
        result.messages = try self.arena.dupe(Message, self.messages.items);
        return result;
    }
};

/// Most of the bytes are in lines of other types. Quotes inside a JSON string are escaped,
/// so this never drops a line that counts.
fn mayMatter(line: []const u8) bool {
    for ([_][]const u8{ "\"user\"", "\"assistant\"", "\"ai-title\"", "\"custom-title\"", "\"queued_command\"" }) |kind| {
        if (std.mem.find(u8, line, kind) != null) return true;
    }
    return false;
}

fn typedByUser(origin: ?Line.Origin) bool {
    const kind = (origin orelse return true).kind orelse return true;
    return std.mem.eql(u8, kind, "human");
}

/// Empty when Claude Code wrote all of it.
fn typedText(scratch: Allocator, raw: []const u8) ![]const u8 {
    const text = trim(try withoutReminders(scratch, raw));
    for ([_][]const u8{ "<local-command-", "<bash-", "<task-notification>", "[Request interrupted by user" }) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) return "";
    }
    for ([_][]const u8{ "<command-name>", "<command-message>" }) |prefix| {
        if (!std.mem.startsWith(u8, text, prefix)) continue;
        const arguments = trim(between(text, "<command-args>", "</command-args>") orelse "");
        if (arguments.len == 0) return "";
        const name = trim(between(text, "<command-name>", "</command-name>") orelse "");
        return std.mem.concat(scratch, u8, &.{ name, " ", arguments });
    }
    return text;
}

fn withoutReminders(scratch: Allocator, text: []const u8) ![]const u8 {
    var kept: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.cut(u8, rest, "<system-reminder>")) |opened| {
        const closed = std.mem.cut(u8, opened[1], "</system-reminder>") orelse break;
        try kept.appendSlice(scratch, opened[0]);
        rest = closed[1];
    }
    try kept.appendSlice(scratch, rest);
    return kept.items;
}

fn between(text: []const u8, open: []const u8, close: []const u8) ?[]const u8 {
    const opened = std.mem.cut(u8, text, open) orelse return null;
    const closed = std.mem.cut(u8, opened[1], close) orelse return null;
    return closed[0];
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, &std.ascii.whitespace);
}

/// Claude names a project directory after its folder, with a dash for every UTF-16 unit that is
/// not an ASCII letter or digit.
fn isProjectOf(project: []const u8, folder: []const u8) bool {
    var i: usize = 0;
    for (folder) |byte| {
        const units: usize = if (byte & 0xc0 == 0x80) 0 else if (byte >= 0xf0) 2 else 1;
        for (0..units) |_| {
            if (i == project.len or project[i] != if (std.ascii.isAlphanumeric(byte)) byte else '-') return false;
            i += 1;
        }
    }
    return i == project.len;
}

/// Reads "2026-01-31T08:30:00.000Z".
fn epochSeconds(text: []const u8) ?i64 {
    const epoch = std.time.epoch;
    if (text.len < 19) return null;
    const year = std.fmt.parseInt(epoch.Year, text[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u4, text[5..7], 10) catch return null;
    if (year < epoch.epoch_year or month < 1 or month > 12) return null;
    var parts: [4]i64 = undefined;
    for (&parts, [_]usize{ 8, 11, 14, 17 }) |*part, at| part.* = std.fmt.parseInt(u8, text[at..][0..2], 10) catch return null;
    const day, const hour, const minute, const second = parts;
    var days = day - 1;
    for (epoch.epoch_year..year) |y| days += epoch.getDaysInYear(@intCast(y));
    for (1..month) |m| days += epoch.getDaysInMonth(year, @fromBackingInt(@as(u4, @intCast(m))));
    return ((days * 24 + hour) * 60 + minute) * 60 + second;
}

test "a timestamp becomes seconds since the epoch" {
    try std.testing.expectEqual(0, epochSeconds("1970-01-01T00:00:00.000Z"));
    try std.testing.expectEqual(1709210096, epochSeconds("2024-02-29T12:34:56.789Z"));
    try std.testing.expectEqual(null, epochSeconds("2024-13-01T00:00:00Z"));
    try std.testing.expectEqual(null, epochSeconds("yesterday"));
}

test "a project directory is matched to its folder" {
    try std.testing.expect(isProjectOf("-home-ada-my-app", "/home/ada/my.app"));
    try std.testing.expect(isProjectOf("-home-ada-caf-", "/home/ada/café"));
    try std.testing.expect(!isProjectOf("-home-ada", "/home/ada/app"));
    try std.testing.expect(!isProjectOf("-home-ada-app", "/home/ada"));
}
