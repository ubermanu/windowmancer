const std = @import("std");
const posix = std.posix;
const mem = std.mem;
const log = std.log.scoped(.Ipc);

const wayland = @import("wayland");
const river = wayland.client.river;
const Modifiers = river.SeatV1.Modifiers;
const xkb = @import("xkbcommon");
const Keysym = xkb.Keysym;

const cmd = @import("cmd.zig");
const query_writer = @import("query.zig");
const WindowManager = @import("WindowManager.zig");
const Self = @This();

const MaxMessageSize: u32 = 64 * 1024;
const MaxWriteBuf: usize = 4 * 1024 * 1024;
const MaxClients: usize = 64;

const IpcAnswer = struct {
    msg: ?[]const u8 = null,
    err: ?[]const u8 = null,
};

allocator: mem.Allocator,
fd: posix.fd_t,

wm: *WindowManager,

clients: std.ArrayList(Connection) = .empty,

// Request from client:
// u32 little endian: byte length of the following payload
// payload as \0 separated cli arguments

// Answer to client:
// u8: 0/1 for success/fail
// u32 little endian: byte length of the following payload
// payload as string

pub fn init(allocator: mem.Allocator, wm: *WindowManager, path: []const u8) !Self {
    // Safe file permissions for socket file
    const old = std.c.umask(0o077);
    defer _ = std.c.umask(old);

    const path_z = try posix.toPosixPath(path);
    _ = posix.system.unlink(&path_z);

    const sock_fd: posix.fd_t = posix.system.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC, 0);
    if (sock_fd < 0) return error.SocketFailed;
    errdefer _ = posix.system.close(sock_fd);

    var addr = posix.sockaddr.un{ .family = posix.AF.UNIX, .path = std.mem.zeroes([108]u8) };
    if (path.len >= addr.path.len) return error.PathTooLong;
    @memcpy(addr.path[0..path.len], path);

    if (posix.system.bind(sock_fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un)) < 0) return error.BindFailed;
    if (posix.system.listen(sock_fd, 128) < 0) return error.ListenFailed;

    log.debug("listening on {s}", .{path});

    return Self{
        .allocator = allocator,
        .fd = sock_fd,
        .wm = wm,
    };
}

pub fn deinit(self: *Self) void {
    for (self.clients.items) |*conn| conn.deinit();
    self.clients.deinit(self.allocator);
    _ = posix.system.close(self.fd);
}

pub fn accept(self: *Self) !void {
    while (true) {
        const rc = posix.system.accept4(self.fd, null, null, posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC);
        if (rc < 0) {
            switch (posix.errno(rc)) {
                .AGAIN => return,
                .INTR => continue,
                else => |e| {
                    log.err("accept connection error: {}", .{e});
                    return;
                },
            }
        }
        if (self.clients.items.len >= MaxClients) {
            log.warn("connection limit of {d} reached, dropping client", .{MaxClients});
            _ = posix.system.close(@intCast(rc));
            continue;
        }
        try self.clients.append(self.allocator, .{
            .fd = @intCast(rc),
            .gpa = self.allocator,
        });
    }
}

pub fn handleClientEvent(self: *Self, index: usize, revents: i16) !void {
    const conn = &self.clients.items[index];
    if (conn.dead) return;

    if (revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR) != 0) {
        try conn.read(self);
    }
    if (conn.dead) return;
    if (revents & posix.POLL.OUT != 0) {
        conn.flush();
    }
    if (conn.dead) return;
    if (revents & (posix.POLL.HUP | posix.POLL.ERR) != 0) {
        conn.dead = true;
    }
}

pub fn sweep(self: *Self) void {
    var i: usize = 0;
    while (i < self.clients.items.len) {
        if (self.clients.items[i].dead) {
            var conn = self.clients.swapRemove(i);
            conn.deinit();
        } else {
            i += 1;
        }
    }
}

const Connection = struct {
    const Kind = enum { oneshot, watcher };

    const Frame = struct {
        bytes: []u8,
        sent: usize,
    };

    fd: posix.fd_t,
    gpa: mem.Allocator,

    read_state: enum { header, payload } = .header,
    header: [4]u8 = undefined,
    header_len: u8 = 0,
    payload: []u8 = &.{},
    payload_len: usize = 0,

    pending: std.ArrayList(Frame) = .empty,
    pending_bytes: usize = 0,

    kind: Kind = .oneshot,
    query: ?cmd.Query = null,
    last_snapshot: ?[]u8 = null,

    dead: bool = false,

    fn deinit(self: *Connection) void {
        _ = posix.system.close(self.fd);
        if (self.payload.len > 0) self.gpa.free(self.payload);
        for (self.pending.items) |frame| self.gpa.free(frame.bytes);
        self.pending.deinit(self.gpa);
        if (self.last_snapshot) |f| self.gpa.free(f);
    }

    pub fn writePending(self: *Connection) bool {
        return self.pending.items.len != 0;
    }

    fn read(self: *Connection, ipc: *Self) !void {
        if (self.kind == .watcher) {
            // we never read from a watcher again after its initial request
            self.dead = true;
            return;
        }
        while (!self.dead) {
            switch (self.read_state) {
                .header => switch (readOnce(self.fd, self.header[self.header_len..])) {
                    .again => return,
                    .eof => {
                        self.dead = true;
                        return;
                    },
                    .fail => |e| {
                        log.err("read failed: {}", .{e});
                        self.dead = true;
                        return;
                    },
                    .bytes => |n| {
                        self.header_len += @intCast(n);
                        if (self.header_len < self.header.len) continue;
                        const msg_len = mem.readInt(u32, &self.header, .little);
                        if (msg_len == 0 or msg_len > MaxMessageSize) {
                            log.warn("invalid message length: {}", .{msg_len});
                            try self.frameAnswer(self.gpa, .{ .err = try self.gpa.dupe(u8, "InvalidLength") });
                            return;
                        }
                        self.payload = try self.gpa.alloc(u8, msg_len);
                        self.payload_len = 0;
                        self.read_state = .payload;
                    },
                },
                .payload => switch (readOnce(self.fd, self.payload[self.payload_len..])) {
                    .again => return,
                    .eof => {
                        self.dead = true;
                        return;
                    },
                    .fail => |e| {
                        log.err("read failed: {}", .{e});
                        self.dead = true;
                        return;
                    },
                    .bytes => |n| {
                        self.payload_len += n;
                        if (self.payload_len < self.payload.len) continue;
                        const msg = self.payload;
                        self.payload = &.{};
                        self.read_state = .header;
                        self.header_len = 0;
                        try self.processRequest(ipc, msg);
                        self.gpa.free(msg);
                        return;
                    },
                },
            }
        }
    }

    fn processRequest(self: *Connection, ipc: *Self, msg: []const u8) !void {
        const argv = try ipc.splitArgs(msg);
        defer ipc.allocator.free(argv);

        if (argv.len == 0) {
            return try self.frameAnswer(ipc.allocator, .{
                .err = try ipc.allocator.dupe(u8, "InvalidCommand"),
            });
        }

        var command = cmd.Command.parse(ipc.allocator, argv) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.InvalidOperation,
            error.InvalidCommand,
            error.InvalidModifiers,
            error.MissingArgument,
            error.InvalidAction,
            error.InvalidKeysym,
            error.TooManyArguments,
            error.InvalidDirection,
            error.InvalidDimension,
            error.InvalidWindowId,
            error.InvalidValue,
            error.InvalidEventCode,
            => {
                return try self.frameAnswer(ipc.allocator, .{
                    .err = try std.fmt.allocPrint(
                        ipc.allocator,
                        "Error parsing command: {s}",
                        .{@errorName(err)},
                    ),
                });
            },
        };

        if (watchQuery(command)) |query| {
            const answer = query_writer.doQuery(ipc.wm, query) catch |err| switch (err) {
                error.OutOfMemory,
                error.WriteFailed,
                => return err,
                error.NoFocusedOutput,
                error.NoFocusedWindow,
                => {
                    return try self.frameAnswer(ipc.allocator, .{
                        .err = try std.fmt.allocPrint(
                            ipc.allocator,
                            "Error executing query: {s}",
                            .{@errorName(err)},
                        ),
                    });
                },
            };
            self.kind = .watcher;
            self.query = query;
            self.last_snapshot = try self.gpa.dupe(u8, answer);
            return try self.frameAnswer(ipc.allocator, .{ .msg = answer });
        }

        const ans = try ipc.dispatch(&command);
        try self.frameAnswer(ipc.allocator, ans);
    }

    fn frameAnswer(self: *Connection, gpa: mem.Allocator, ans: IpcAnswer) !void {
        defer {
            if (ans.msg) |m| gpa.free(m);
            if (ans.err) |e| gpa.free(e);
        }
        const payload: []const u8 = ans.err orelse ans.msg orelse &.{};
        const frame_len = 1 + 4 + payload.len;
        if (self.pending_bytes + frame_len > MaxWriteBuf) {
            log.warn("dropping client: write buffer cap exceeded", .{});
            self.dead = true;
            return;
        }
        const bytes = try gpa.alloc(u8, frame_len);
        const status: u8 = if (ans.err == null) 0 else 1;
        bytes[0] = status;
        var len_buf: [4]u8 = undefined;
        mem.writeInt(u32, &len_buf, @intCast(payload.len), .little);
        @memcpy(bytes[1..5], &len_buf);
        @memcpy(bytes[5..], payload);
        try self.pending.append(gpa, .{ .bytes = bytes, .sent = 0 });
        self.pending_bytes += frame_len;
        self.flush();
    }

    fn flush(self: *Connection) void {
        while (self.pending.items.len != 0) {
            const head = &self.pending.items[0];
            switch (writeOnce(self.fd, head.bytes[head.sent..])) {
                .again => return,
                .fail => {
                    self.dead = true;
                    return;
                },
                .bytes => |n| {
                    head.sent += n;
                    self.pending_bytes -= n;
                    if (head.sent == head.bytes.len) {
                        self.gpa.free(head.bytes);
                        _ = self.pending.orderedRemove(0);
                    }
                },
            }
        }
        if (self.kind == .oneshot) self.dead = true;
    }
};

const ReadResult = union(enum) {
    again,
    eof,
    fail: posix.E,
    bytes: usize,
};

const WriteResult = union(enum) {
    again,
    fail: posix.E,
    bytes: usize,
};

fn readOnce(fd: posix.fd_t, buf: []u8) ReadResult {
    const rc = posix.system.read(fd, buf.ptr, buf.len);
    if (rc < 0) {
        return switch (posix.errno(rc)) {
            .AGAIN, .INTR => .again,
            else => |e| .{ .fail = e },
        };
    }
    if (rc == 0) return .eof;
    return .{ .bytes = @intCast(rc) };
}

fn writeOnce(fd: posix.fd_t, buf: []const u8) WriteResult {
    const rc = posix.system.write(fd, buf.ptr, buf.len);
    if (rc < 0) {
        return switch (posix.errno(rc)) {
            .AGAIN, .INTR => .again,
            else => |e| .{ .fail = e },
        };
    }
    if (rc == 0) return .{ .fail = .PIPE };
    return .{ .bytes = @intCast(rc) };
}

pub fn emitFrames(self: *Self) !void {
    for (self.clients.items) |*conn| {
        if (conn.dead or conn.kind != .watcher) continue;

        const answer = query_writer.doQuery(self.wm, conn.query.?) catch |err| switch (err) {
            error.OutOfMemory,
            error.WriteFailed,
            => return err,
            // keep the connection and the stale snapshot, once the query
            // works again the next frame is sent as usual
            error.NoFocusedOutput,
            error.NoFocusedWindow,
            => {
                log.debug("suspending watcher: nothing to focus", .{});
                continue;
            },
        };

        if (conn.last_snapshot) |old| {
            if (mem.eql(u8, old, answer)) {
                self.allocator.free(answer);
                continue;
            }
        }
        const snapshot = try self.allocator.dupe(u8, answer);
        if (conn.last_snapshot) |old| self.allocator.free(old);
        conn.last_snapshot = snapshot;
        try conn.frameAnswer(self.allocator, .{ .msg = answer });
    }
}

fn watchQuery(command: cmd.Command) ?cmd.Query {
    if (command != .query) return null;
    const query = command.query;
    switch (query) {
        .list => {
            const args = switch (query.list) {
                inline else => |a| a,
            };
            if (!args.watch) return null;
        },
        .get => {
            const watch = switch (query.get) {
                inline else => |w| w,
            };
            if (!watch) return null;
        },
    }
    return query;
}

fn dispatch(self: *Self, command: *cmd.Command) !IpcAnswer {
    switch (command.*) {
        .action => |*action| {
            defer action.deinit(self.allocator);
            self.wm.doAction(action.*) catch |err| switch (err) {
                // errors to propagate
                error.OutOfMemory,
                error.NoFont,
                => return err,
                // errors to send via IPC
                error.EnterLockedMode,
                error.LeaveLockedMode,
                error.ModeNotExisting,
                error.UnknownLayout,
                error.UnknownLayoutParam,
                error.UnknownConfigParam,
                error.NoSpaceLeft,
                error.InvalidValue,
                error.InvalidCharacter,
                error.Overflow,
                error.WorkspaceExists,
                => {
                    return IpcAnswer{
                        .err = try std.fmt.allocPrint(
                            self.allocator,
                            "Error executing action: {s}",
                            .{@errorName(err)},
                        ),
                    };
                },
            };

            return IpcAnswer{};
        },

        .query => |query| {
            const answer = query_writer.doQuery(self.wm, query) catch |err| switch (err) {
                error.OutOfMemory,
                error.WriteFailed,
                => return err,
                error.NoFocusedOutput,
                error.NoFocusedWindow,
                => {
                    return IpcAnswer{
                        .err = try std.fmt.allocPrint(
                            self.allocator,
                            "Error executing query: {s}",
                            .{@errorName(err)},
                        ),
                    };
                },
            };

            return IpcAnswer{
                .msg = answer,
            };
        },

        .config_action => |*cfg| {
            defer cfg.deinit(self.allocator);
            self.wm.doConfigAction(cfg.*) catch |err| switch (err) {
                // errors to propagate
                error.OutOfMemory,
                => return err,
                // errors to send via IPC
                error.ModeNotExisting,
                => {
                    return IpcAnswer{
                        .err = try std.fmt.allocPrint(
                            self.allocator,
                            "Error executing config: {s}",
                            .{@errorName(err)},
                        ),
                    };
                },
            };
            return IpcAnswer{};
        },
    }
}

fn splitArgs(self: *Self, msg: []const u8) ![]const []const u8 {
    var it = std.mem.splitScalar(u8, msg, '\x00');

    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(self.allocator);

    while (it.next()) |token| {
        if (token.len == 0) continue;
        try list.append(self.allocator, token);
    }

    return try list.toOwnedSlice(self.allocator);
}
