const std = @import("std");
const posix = std.posix;

fn recvExact(fd: posix.fd_t, data: []u8) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        const rc = posix.system.read(fd, data[offset..].ptr, data.len - offset);
        if (rc < 0) return error.ReceiveFailed;
        if (rc == 0) return error.UnexpectedEOF;
        offset += @intCast(rc);
    }
}

fn writeAll(fd: posix.fd_t, data: []const u8) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        const rc = posix.system.write(fd, data[offset..].ptr, data.len - offset);
        if (rc < 0) return error.WriteFailed;
        if (rc == 0) return error.WriteFailed;
        offset += @intCast(rc);
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const argv = init.minimal.args.vector;

    const runtime = init.environ_map.get("XDG_RUNTIME_DIR") orelse "/tmp";
    const wayland = init.environ_map.get("WAYLAND_DISPLAY") orelse {
        try writeAll(2, "wmcrctl: WAYLAND_DISPLAY is not set\n");
        std.process.exit(1);
    };

    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/windowmancer-{s}.sock",
        .{ if (runtime.len == 0) "/tmp" else runtime, wayland },
    );
    defer allocator.free(path);

    const fd = posix.system.socket(
        posix.AF.UNIX,
        posix.SOCK.STREAM | posix.SOCK.CLOEXEC,
        0,
    );
    if (fd < 0) {
        try writeAll(2, "wmcrctl: could not create socket\n");
        std.process.exit(1);
    }
    const sock: posix.fd_t = @intCast(fd);
    defer _ = posix.system.close(sock);

    var addr = posix.sockaddr.un{
        .family = posix.AF.UNIX,
        .path = std.mem.zeroes([108]u8),
    };
    if (path.len >= addr.path.len) {
        try writeAll(2, "wmcrctl: socket path is too long\n");
        std.process.exit(1);
    }
    @memcpy(addr.path[0..path.len], path);

    const addr_len: posix.socklen_t = @intCast(
        @offsetOf(posix.sockaddr.un, "path") + path.len + 1,
    );
    const connected = posix.system.connect(
        sock,
        @ptrCast(&addr),
        addr_len,
    );
    if (connected < 0) {
        try writeAll(2, "wmcrctl: could not connect to windowmancer\n");
        std.process.exit(1);
    }

    var payload_len: usize = 0;
    for (argv[1..], 0..) |arg, i| {
        if (i != 0) payload_len += 1;
        payload_len += std.mem.span(arg).len;
    }

    if (payload_len > std.math.maxInt(u32)) {
        try writeAll(2, "wmcrctl: request too large\n");
        std.process.exit(1);
    }

    const payload = try allocator.alloc(u8, payload_len);
    defer allocator.free(payload);

    var offset: usize = 0;
    for (argv[1..], 0..) |arg, i| {
        if (i != 0) {
            payload[offset] = 0;
            offset += 1;
        }
        const bytes = std.mem.span(arg);
        @memcpy(payload[offset..][0..bytes.len], bytes);
        offset += bytes.len;
    }

    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, @intCast(payload.len), .little);
    try writeAll(sock, &header);
    try writeAll(sock, payload);

    while (true) {
        // An inner block ensures `defer` fires at the end of each iteration,
        // preventing memory accumulation during streaming commands like `--watch`.
        const should_continue = inner: {
            var status: [1]u8 = undefined;
            recvExact(sock, &status) catch |err| {
                if (err == error.UnexpectedEOF) break :inner false;
                return err;
            };

            var length_bytes: [4]u8 = undefined;
            recvExact(sock, &length_bytes) catch |err| {
                if (err == error.UnexpectedEOF) break :inner false;
                return err;
            };

            const length = std.mem.readInt(u32, &length_bytes, .little);
            const message = try allocator.alloc(u8, length);
            defer allocator.free(message); // Frees immediately at the end of this iteration

            recvExact(sock, message) catch |err| {
                if (err == error.UnexpectedEOF) break :inner false;
                return err;
            };

            if (status[0] != 0) {
                try writeAll(2, message);
                std.process.exit(1);
            }
            if (message.len != 0) {
                try writeAll(1, message);
                try writeAll(1, "\n");
            }
            break :inner true;
        };
        if (!should_continue) break;
    }
}
