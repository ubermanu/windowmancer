const Icons = @This();

const std = @import("std");
const pixman = @import("pixman");
const oom = @import("utils").oom;
const png = @import("png.zig");

gpa: std.mem.Allocator,
io: std.Io,
environ: *const std.process.Environ.Map,
cache: std.ArrayList(Entry) = .empty,

const Entry = struct {
    app_id: []const u8,
    size: i32,
    icon: ?Icon,
};

const Icon = struct {
    pixels: []u32,
    image: *pixman.Image,
};

const theme_sizes = [_]u16{ 16, 20, 22, 24, 32, 36, 40, 48, 64, 72, 96, 128, 192, 256, 512, 1024 };
const max_file_size = 8 << 20;

pub fn deinit(self: *Icons) void {
    for (self.cache.items) |entry| {
        self.gpa.free(entry.app_id);
        if (entry.icon) |icon| {
            _ = icon.image.unref();
            self.gpa.free(icon.pixels);
        }
    }
    self.cache.deinit(self.gpa);
}

/// A square image with sides of `size` pixels.
pub fn get(self: *Icons, app_id: []const u8, size: i32) ?*pixman.Image {
    const entry = for (self.cache.items) |entry| {
        if (entry.size == size and std.mem.eql(u8, entry.app_id, app_id)) break entry;
    } else blk: {
        const entry: Entry = .{
            .app_id = self.gpa.dupe(u8, app_id) catch oom(),
            .size = size,
            .icon = self.load(app_id, size) catch |err| switch (err) {
                error.OutOfMemory => oom(),
            },
        };
        self.cache.append(self.gpa, entry) catch oom();
        break :blk entry;
    };
    return if (entry.icon) |icon| icon.image else null;
}

fn load(self: *Icons, app_id: []const u8, size: i32) error{OutOfMemory}!?Icon {
    if (size <= 0 or std.mem.findScalar(u8, app_id, '/') != null) return null;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data_dirs = try self.dataDirs(arena);
    const name = for (data_dirs) |dir| {
        const desktop = try self.read(arena, "{s}/applications/{s}.desktop", .{ dir, app_id }) orelse continue;
        break value(desktop, "Desktop Entry", "Icon") orelse return null;
    } else return null;

    const source = try self.find(arena, data_dirs, name, @intCast(size)) orelse return null;
    const pixels = try scale(self.gpa, source, @intCast(size));
    const image = pixman.Image.createBitsNoClear(.a8r8g8b8, size, size, pixels.ptr, size * 4) orelse oom();
    return .{ .pixels = pixels, .image = image };
}

fn dataDirs(self: *Icons, arena: std.mem.Allocator) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    try dirs.append(arena, try self.homeDir(arena, "XDG_DATA_HOME", ".local/share"));
    var it = std.mem.tokenizeScalar(u8, self.variable("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share", ':');
    while (it.next()) |dir| try dirs.append(arena, dir);
    return dirs.items;
}

fn homeDir(self: *Icons, arena: std.mem.Allocator, name: []const u8, default: []const u8) ![]const u8 {
    return self.variable(name) orelse
        std.fmt.allocPrint(arena, "{s}/{s}", .{ self.variable("HOME") orelse "", default });
}

fn variable(self: *Icons, name: []const u8) ?[]const u8 {
    const found = self.environ.get(name) orelse return null;
    return if (found.len == 0) null else found;
}

fn find(self: *Icons, arena: std.mem.Allocator, data_dirs: []const []const u8, icon: []const u8, size: u16) !?png.Image {
    if (std.fs.path.isAbsolute(icon)) return self.readPng(arena, "{s}", .{icon});
    const name = if (std.mem.endsWith(u8, icon, ".png")) icon[0 .. icon.len - 4] else icon;

    for ([_]?[]const u8{ try self.userTheme(arena), "hicolor" }) |maybe_theme| {
        const theme = maybe_theme orelse continue;
        for (bySuitability(size)) |theme_size| {
            for (data_dirs) |dir| {
                if (try self.readPng(arena, "{s}/icons/{s}/{d}x{d}/apps/{s}.png", .{ dir, theme, theme_size, theme_size, name })) |image| return image;
            }
        }
    }
    for (data_dirs) |dir| {
        if (try self.readPng(arena, "{s}/pixmaps/{s}.png", .{ dir, name })) |image| return image;
    }
    return null;
}

fn userTheme(self: *Icons, arena: std.mem.Allocator) !?[]const u8 {
    const config = try self.homeDir(arena, "XDG_CONFIG_HOME", ".config");
    const settings = try self.read(arena, "{s}/gtk-3.0/settings.ini", .{config}) orelse return null;
    return value(settings, "Settings", "gtk-icon-theme-name");
}

/// The sizes to scale down from, smallest first, then the ones to scale up from, largest first.
fn bySuitability(size: u16) [theme_sizes.len]u16 {
    var sizes = theme_sizes;
    std.mem.sort(u16, &sizes, size, struct {
        fn lessThan(wanted: u16, a: u16, b: u16) bool {
            if ((a >= wanted) != (b >= wanted)) return a >= wanted;
            return if (a >= wanted) a < b else a > b;
        }
    }.lessThan);
    return sizes;
}

fn readPng(self: *Icons, arena: std.mem.Allocator, comptime format: []const u8, args: anytype) !?png.Image {
    const bytes = try self.read(arena, format, args) orelse return null;
    return png.decode(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        else => null,
    };
}

fn read(self: *Icons, arena: std.mem.Allocator, comptime format: []const u8, args: anytype) !?[]const u8 {
    const path = try std.fmt.allocPrint(arena, format, args);
    return std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_file_size)) catch |err| switch (err) {
        error.OutOfMemory => |e| e,
        else => null,
    };
}

fn value(ini: []const u8, group: []const u8, key: []const u8) ?[]const u8 {
    var in_group = false;
    var lines = std.mem.tokenizeAny(u8, ini, "\r\n");
    while (lines.next()) |line| {
        if (line[0] == '[') {
            in_group = std.mem.eql(u8, std.mem.trim(u8, line, "[] \t"), group);
        } else if (in_group) {
            const equals = std.mem.findScalar(u8, line, '=') orelse continue;
            if (!std.mem.eql(u8, std.mem.trim(u8, line[0..equals], " \t"), key)) continue;
            const found = std.mem.trim(u8, line[equals + 1 ..], " \t");
            return if (found.len == 0) null else found;
        }
    }
    return null;
}

/// Averages the source pixels under each target pixel. Keeps the proportions, centered in the square.
fn scale(gpa: std.mem.Allocator, source: png.Image, size: usize) ![]u32 {
    const pixels = try gpa.alloc(u32, size * size);
    const ratio = @as(f32, @floatFromInt(@max(source.width, source.height))) / @as(f32, @floatFromInt(size));
    const margin_x = (@as(f32, @floatFromInt(size)) * ratio - @as(f32, @floatFromInt(source.width))) / 2;
    const margin_y = (@as(f32, @floatFromInt(size)) * ratio - @as(f32, @floatFromInt(source.height))) / 2;
    for (pixels, 0..) |*pixel, i| {
        const columns: Span = .init(i % size, ratio, margin_x, source.width);
        const rows: Span = .init(i / size, ratio, margin_y, source.height);
        var sum: @Vector(4, f32) = @splat(0);
        for (rows.first..rows.last) |y| {
            for (columns.first..columns.last) |x| {
                const channels: @Vector(4, u8) = @bitCast(source.pixels[y * source.width + x]);
                sum += @as(@Vector(4, f32), @floatFromInt(channels)) * @as(@Vector(4, f32), @splat(rows.weight(y) * columns.weight(x)));
            }
        }
        const rounded: @Vector(4, u8) = @intFromFloat(@min(@as(@Vector(4, f32), @splat(255)), sum / @as(@Vector(4, f32), @splat(ratio * ratio)) + @as(@Vector(4, f32), @splat(0.5))));
        pixel.* = @bitCast(rounded);
    }
    return pixels;
}

/// The source pixels that one target pixel covers on one axis.
const Span = struct {
    from: f32,
    to: f32,
    first: usize,
    last: usize,

    fn init(target: usize, ratio: f32, margin: f32, limit: usize) Span {
        const max: f32 = @floatFromInt(limit);
        const from = std.math.clamp(@as(f32, @floatFromInt(target)) * ratio - margin, 0, max);
        const to = std.math.clamp(@as(f32, @floatFromInt(target + 1)) * ratio - margin, 0, max);
        return .{ .from = from, .to = to, .first = @intFromFloat(@floor(from)), .last = @intFromFloat(@ceil(to)) };
    }

    fn weight(self: Span, position: usize) f32 {
        const start: f32 = @floatFromInt(position);
        return @max(0, @min(self.to, start + 1) - @max(self.from, start));
    }
};

const testing = std.testing;

const red_png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90\x77\x53\xde" ++
    "\x00\x00\x00\x0cIDAT\x78\x9c\x63\xf8\xcf\xc0\x00\x00\x03\x01\x01\x00\xc9\xfe\x92\xef\x00\x00\x00\x00IEND\xae\x42\x60\x82";

const Fixture = struct {
    tmp: testing.TmpDir,
    environ: std.process.Environ.Map,
    icons: Icons,

    fn init(self: *Fixture) !void {
        self.tmp = testing.tmpDir(.{});
        self.environ = .init(testing.allocator);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try self.tmp.dir.realPath(testing.io, &buffer)];
        for ([_][]const u8{ "XDG_DATA_HOME", "XDG_DATA_DIRS", "XDG_CONFIG_HOME" }) |name| try self.environ.put(name, root);
        self.icons = .{ .gpa = testing.allocator, .io = testing.io, .environ = &self.environ };
    }

    fn deinit(self: *Fixture) void {
        self.icons.deinit();
        self.environ.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(path).?);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }
};

test "finds the icon that the desktop file names" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("applications/app.desktop", "[Desktop Action new]\nIcon=other\n[Desktop Entry]\nName=App\nIcon=red\n");
    try fixture.write("icons/hicolor/48x48/apps/red.png", red_png);

    const image = fixture.icons.get("app", 3) orelse return error.NoIcon;
    try testing.expectEqual(3, image.getWidth());
    for (image.getData().?[0..9]) |pixel| try testing.expectEqual(0xffff0000, pixel);
    try testing.expectEqual(image, fixture.icons.get("app", 3));
}

test "prefers the theme of the user, and falls back to pixmaps" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("gtk-3.0/settings.ini", "[Settings]\ngtk-icon-theme-name=Mine\n");
    try fixture.write("applications/a.desktop", "[Desktop Entry]\nIcon=a\n");
    try fixture.write("icons/Mine/16x16/apps/a.png", red_png);
    try fixture.write("icons/hicolor/48x48/apps/a.png", "broken");
    try fixture.write("applications/b.desktop", "[Desktop Entry]\nIcon=b.png\n");
    try fixture.write("pixmaps/b.png", red_png);

    try testing.expect(fixture.icons.get("a", 20) != null);
    try testing.expect(fixture.icons.get("b", 20) != null);
}

test "has no icon for an unknown app, an SVG or a broken file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("applications/svg.desktop", "[Desktop Entry]\nIcon=svg\n");
    try fixture.write("icons/hicolor/scalable/apps/svg.svg", "<svg/>");
    try fixture.write("applications/broken.desktop", "[Desktop Entry]\nIcon=broken\n");
    try fixture.write("icons/hicolor/48x48/apps/broken.png", "broken");

    for ([_][]const u8{ "unknown", "svg", "broken", "../applications/svg", "" }) |app_id| {
        try testing.expectEqual(null, fixture.icons.get(app_id, 20));
    }
}

test "scaling averages the pixels and centers a wide image" {
    var pixels = [_]u32{ 0xffffffff, 0xff000000, 0xff000000, 0xffffffff };
    const small = try scale(testing.allocator, .{ .width = 2, .height = 2, .pixels = &pixels }, 1);
    defer testing.allocator.free(small);
    try testing.expectEqual(0xff808080, small[0]);

    var wide_pixels = pixels ++ pixels;
    const wide = try scale(testing.allocator, .{ .width = 4, .height = 2, .pixels = &wide_pixels }, 4);
    defer testing.allocator.free(wide);
    try testing.expectEqualSlices(u32, &@as([4]u32, @splat(0)), wide[0..4]);
    try testing.expectEqualSlices(u32, &pixels, wide[4..8]);
}
