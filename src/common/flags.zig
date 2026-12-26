// SPDX-FileCopyrightText: © 2023 Isaac Freund
// SPDX-License-Identifier: 0BSD

const std = @import("std");
const mem = std.mem;

pub const Flag = struct {
    kind: enum { boolean, arg },
    opt: union(enum) {
        short: u8,
        long: []const u8,
        both: struct { short: u8, long: []const u8 },
    },
};

pub fn parser(comptime flags: []const Flag) type {
    return struct {
        pub const Result = struct {
            /// Remaining args after the recognized flags
            args: []const [:0]const u8,
            /// Data obtained from parsed flags
            flags: Flags,

            pub const Flags = flags_type: {
                const Attributes = std.builtin.Type.Struct.FieldAttributes;
                var names: [flags.len][]const u8 = undefined;
                var types: [flags.len]type = undefined;
                var attrs: [flags.len]Attributes = undefined;
                for (flags, &names, &types, &attrs) |flag, *name, *ty, *attr| {
                    name.* = switch (flag.opt) {
                        .short => |c| &[1]u8{c},
                        .long => |l| l,
                        .both => |b| b.long,
                    };
                    switch (flag.kind) {
                        .boolean => {
                            ty.* = bool;
                            attr.* = .{ .default_value_ptr = &false };
                        },
                        .arg => {
                            ty.* = ?[:0]const u8;
                            attr.* = .{ .default_value_ptr = &@as(ty.*, null) };
                        },
                    }
                }
                break :flags_type @Struct(.auto, null, &names, &types, &attrs);
            };
        };

        pub fn parse(args: []const [:0]const u8) error{MissingFlagArgument}!Result {
            var result_flags: Result.Flags = .{};

            var i: usize = 0;
            outer: while (i < args.len) : (i += 1) {
                inline for (flags) |flag| {
                    const field_name = comptime switch (flag.opt) {
                        .short => |c| &[1]u8{c},
                        .long => |l| l,
                        .both => |b| b.long,
                    };
                    const matched = switch (flag.opt) {
                        .short => |c| mem.eql(u8, "-" ++ &[1]u8{c}, args[i]),
                        .long => |l| mem.eql(u8, "--" ++ l, args[i]),
                        .both => |b| mem.eql(u8, "-" ++ &[1]u8{b.short}, args[i]) or
                            mem.eql(u8, "--" ++ b.long, args[i]),
                    };
                    if (matched) {
                        switch (flag.kind) {
                            .boolean => @field(result_flags, field_name) = true,
                            .arg => {
                                i += 1;
                                if (i == args.len) {
                                    const opt_str = comptime switch (flag.opt) {
                                        .short => |c| "-" ++ &[1]u8{c},
                                        .long => |l| "--" ++ l,
                                        .both => |b| "-" ++ &[1]u8{b.short} ++ "/--" ++ b.long,
                                    };
                                    std.log.err("option '" ++ opt_str ++
                                        "' requires an argument but none was provided!", .{});
                                    return error.MissingFlagArgument;
                                }
                                @field(result_flags, field_name) = args[i];
                            },
                        }
                        continue :outer;
                    }
                }
                break;
            }

            return .{
                .args = args[i..],
                .flags = result_flags,
            };
        }
    };
}
