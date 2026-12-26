const std = @import("std");
const log = std.log.scoped(.cmd);
const mem = std.mem;
const Allocator = mem.Allocator;

const wayland = @import("wayland");
const river = wayland.client.river;
const Modifiers = river.SeatV1.Modifiers;
const xkb = @import("xkbcommon");
const Keysym = xkb.Keysym;
const RuleListId = @import("Config.zig").RuleListId;
const globber = @import("utils").globber;

const window_id_len = 32;
const output_id_len = 16;

pub const Command = union(enum) {
    action: Action,
    query: Query,
    config_action: ConfigAction,

    pub fn parse(gpa: Allocator, args: []const []const u8) !Command {
        if (args.len < 1) return error.MissingArgument;

        if (args.len >= 2 and (mem.eql(u8, args[1], "list") or mem.eql(u8, args[1], "get"))) {
            return .{ .query = try Query.parse(gpa, args) };
        } else if (mem.eql(u8, args[0], "binding") or mem.eql(u8, args[0], "pointer-binding") or mem.eql(u8, args[0], "rule")) {
            return .{ .config_action = try ConfigAction.parse(gpa, args) };
        } else {
            return .{ .action = try Action.parse(gpa, args) };
        }
    }
};

/// Can be triggered by keybinding or IPC
pub const Action = union(enum) {
    window: Window,
    workspace: Workspace,
    output: Output,
    layout: Layout,
    config: Config,
    mode: Mode,

    exec: [][]u8,
    sh: []u8,

    exit: struct { windowmancer_only: bool = false },

    fn parse(gpa: Allocator, args: []const []const u8) !@This() {
        if (args.len < 1) return error.MissingArgument;

        const tag = try parseCommand(std.meta.Tag(@This()), args[0]);

        switch (tag) {
            .window => return .{ .window = try Window.parse(gpa, args[1..]) },
            .workspace => return .{ .workspace = try Workspace.parse(gpa, args[1..]) },

            .exec => {
                if (args.len < 2) return error.MissingArgument;

                const out = try gpa.alloc([]u8, args.len - 1);
                for (args[1..], 0..) |arg, idx| {
                    out[idx] = try gpa.dupe(u8, arg);
                }

                return .{ .exec = out };
            },

            .sh => {
                if (args.len < 2) return error.MissingArgument;
                if (args.len > 2) return error.TooManyArguments;

                return .{ .sh = try gpa.dupe(u8, args[1]) };
            },
            .layout => return .{ .layout = try Layout.parse(gpa, args[1..]) },
            .config => return .{ .config = try Config.parse(gpa, args[1..]) },
            .output => return .{ .output = try Output.parse(gpa, args[1..]) },
            .mode => return .{ .mode = try Mode.parse(gpa, args[1..]) },
            .exit => {
                if (args.len > 2) return error.TooManyArguments;
                const windowmancer_only = args.len == 2 and mem.eql(u8, args[1], "--windowmancer-only");
                if (args.len == 2 and !windowmancer_only) return error.InvalidCommand;
                return .{ .exit = .{ .windowmancer_only = windowmancer_only } };
            },
        }
    }

    pub fn deinit(self: *@This(), gpa: Allocator) void {
        switch (self.*) {
            .window => |*w| w.deinit(gpa),
            .workspace => |*c| c.deinit(gpa),
            .layout => |*l| l.deinit(gpa),
            .config => |*c| c.deinit(gpa),
            .exec => |argv| {
                for (argv) |arg| gpa.free(arg);
                gpa.free(argv);
            },
            .sh => |s| gpa.free(s),
            .mode => |m| switch (m) {
                .declare => |s| gpa.free(s),
                .enter => |s| gpa.free(s),
            },
            .output => |*o| o.deinit(gpa),
            else => {},
        }
    }

    const Mode = union(enum) {
        declare: []const u8,
        enter: []const u8,

        fn parse(gpa: Allocator, args: []const []const u8) !@This() {
            if (args.len < 2) return error.MissingArgument;
            const tag = try parseOperation(std.meta.Tag(@This()), args[0]);

            switch (tag) {
                .declare => return .{ .declare = try gpa.dupe(u8, args[1]) },
                .enter => return .{ .enter = try gpa.dupe(u8, args[1]) },
            }
        }
    };

    pub const Layout = union(enum) {
        set: SetArgs,
        @"switch": SwitchArgs,

        fn parse(gpa: Allocator, args: []const []const u8) !@This() {
            if (args.len < 1) return error.MissingArgument;
            const tag = try parseOperation(std.meta.Tag(@This()), args[0]);
            switch (tag) {
                .set => return .{ .set = try SetArgs.parse(gpa, args[1..]) },
                .@"switch" => return .{ .@"switch" = try SwitchArgs.parse(gpa, args[1..]) },
            }
        }

        pub fn deinit(self: *@This(), gpa: Allocator) void {
            switch (self.*) {
                .set => |*s| s.deinit(gpa),
                .@"switch" => |*s| s.deinit(gpa),
            }
        }

        pub const SwitchArgs = union(enum) {
            next,
            prev,
            name: []u8,

            fn parse(gpa: Allocator, args: []const []const u8) !@This() {
                if (args.len < 1) return error.MissingArgument;
                if (args.len > 1) return error.TooManyArguments;
                if (mem.eql(u8, args[0], "next")) return .next;
                if (mem.eql(u8, args[0], "prev")) return .prev;
                return .{ .name = try gpa.dupe(u8, args[0]) };
            }

            fn deinit(self: *@This(), gpa: Allocator) void {
                switch (self.*) {
                    .next, .prev => {},
                    .name => |n| gpa.free(n),
                }
            }
        };

        // key and value are raw strings, parsing is done by the layout's setParam.
        const SetArgs = struct {
            name: ?[]u8,
            key: []u8,
            value: []u8,

            fn parse(gpa: Allocator, args: []const []const u8) !@This() {
                var rest = args;
                var name: ?[]u8 = null;

                if (rest.len > 0 and mem.eql(u8, rest[0], "--name")) {
                    if (rest.len < 2) return error.MissingArgument;
                    name = try gpa.dupe(u8, rest[1]);
                    rest = rest[2..];
                }

                if (rest.len < 2) return error.MissingArgument;
                if (rest.len > 2) return error.TooManyArguments;
                return .{ .name = name, .key = try gpa.dupe(u8, rest[0]), .value = try gpa.dupe(u8, rest[1]) };
            }

            fn deinit(self: *@This(), gpa: Allocator) void {
                if (self.name) |n| gpa.free(n);
                gpa.free(self.key);
                gpa.free(self.value);
            }
        };
    };

    pub const Config = union(enum) {
        kv: KvArgs,
        layout_kv: LayoutKvArgs,
        repeat: RepeatArgs,

        // Two-tier parsing: Specific configs are parsed into types directly,
        // everything else passes into a generic <key> <value> form
        // that is validated in Config.zig
        fn parse(gpa: Allocator, args: []const []const u8) !@This() {
            if (args.len < 1) return error.MissingArgument;
            if (!mem.eql(u8, args[0], "set")) return error.InvalidOperation;
            const rest = args[1..];
            if (rest.len < 1) return error.MissingArgument;
            if (mem.eql(u8, rest[0], "repeat")) {
                return .{ .repeat = try RepeatArgs.parse(rest[1..]) };
            }
            if (rest.len == 3) {
                return .{ .layout_kv = try LayoutKvArgs.parse(gpa, rest) };
            }
            return .{ .kv = try KvArgs.parse(gpa, rest) };
        }

        pub fn deinit(self: *@This(), gpa: Allocator) void {
            switch (self.*) {
                .kv => |*s| s.deinit(gpa),
                .layout_kv => |*s| s.deinit(gpa),
                .repeat => {},
            }
        }

        pub const RepeatArgs = struct {
            rate: i32,
            delay: i32,

            fn parse(args: []const []const u8) !@This() {
                if (args.len < 2) return error.MissingArgument;
                if (args.len > 2) return error.TooManyArguments;
                return .{
                    .rate = std.fmt.parseInt(i32, args[0], 10) catch return error.InvalidValue,
                    .delay = std.fmt.parseInt(i32, args[1], 10) catch return error.InvalidValue,
                };
            }
        };

        pub const KvArgs = struct {
            key: []u8,
            value: []u8,

            fn parse(gpa: Allocator, args: []const []const u8) !@This() {
                if (args.len < 2) return error.MissingArgument;
                if (args.len > 2) return error.TooManyArguments;
                return .{ .key = try gpa.dupe(u8, args[0]), .value = try gpa.dupe(u8, args[1]) };
            }

            fn deinit(self: *@This(), gpa: Allocator) void {
                gpa.free(self.key);
                gpa.free(self.value);
            }
        };

        pub const LayoutKvArgs = struct {
            layout: []u8,
            key: []u8,
            value: []u8,

            fn parse(gpa: Allocator, args: []const []const u8) !@This() {
                return .{
                    .layout = try gpa.dupe(u8, args[0]),
                    .key = try gpa.dupe(u8, args[1]),
                    .value = try gpa.dupe(u8, args[2]),
                };
            }

            fn deinit(self: *@This(), gpa: Allocator) void {
                gpa.free(self.layout);
                gpa.free(self.key);
                gpa.free(self.value);
            }
        };
    };

    const Output = union(enum) {
        focus: OutputTarget,

        fn parse(gpa: Allocator, args: []const []const u8) !@This() {
            if (args.len < 1) return error.MissingArgument;

            const tag = try parseOperation(std.meta.Tag(@This()), args[0]);

            switch (tag) {
                .focus => return .{ .focus = try OutputTarget.parse(gpa, args[1..]) },
            }
        }

        fn deinit(self: *@This(), gpa: Allocator) void {
            switch (self.*) {
                .focus => |*t| t.deinit(gpa),
            }
        }
    };

    const Window = union(enum) {
        focus: WindowFocus,
        swap: WindowSwap,
        zoom,
        send: OutputTarget,
        attach: [window_id_len]u8,
        detach: ?[window_id_len]u8,
        toggle: [window_id_len]u8,
        close: ?[window_id_len]u8,
        float,
        fullscreen,
        merge: Side,
        split: Side,
        resize: ResizeArgs,

        fn parse(gpa: Allocator, args: []const []const u8) !@This() {
            if (args.len < 1) return error.MissingArgument;

            const tag = try parseOperation(std.meta.Tag(@This()), args[0]);

            switch (tag) {
                .focus => return .{ .focus = try WindowFocus.parse(args[1..]) },
                .swap => return .{ .swap = try WindowSwap.parse(args[1..]) },
                .zoom => {
                    if (args.len > 1) return error.TooManyArguments;
                    return .zoom;
                },
                .send => return .{ .send = try OutputTarget.parse(gpa, args[1..]) },
                .attach => {
                    if (args.len < 2) return error.MissingArgument;
                    if (args.len > 2) return error.TooManyArguments;
                    return .{ .attach = try parseWindowId(args[1]) };
                },
                .detach => {
                    if (args.len == 1) return .{ .detach = null };
                    if (args.len > 2) return error.TooManyArguments;
                    return .{ .detach = try parseWindowId(args[1]) };
                },
                .toggle => {
                    if (args.len < 2) return error.MissingArgument;
                    if (args.len > 2) return error.TooManyArguments;
                    return .{ .toggle = try parseWindowId(args[1]) };
                },
                .close => {
                    if (args.len == 1) return .{ .close = null };
                    if (args.len > 2) return error.TooManyArguments;
                    return .{ .close = try parseWindowId(args[1]) };
                },
                .float => {
                    if (args.len > 1) return error.TooManyArguments;
                    return .float;
                },
                .fullscreen => {
                    if (args.len > 1) return error.TooManyArguments;
                    return .fullscreen;
                },
                .merge => return .{ .merge = try Side.parse(args[1..]) },
                .split => return .{ .split = try Side.parse(args[1..]) },
                .resize => return .{ .resize = try ResizeArgs.parse(gpa, args[1..]) },
            }
        }

        fn deinit(self: *@This(), gpa: Allocator) void {
            switch (self.*) {
                .resize => |*r| r.deinit(gpa),
                .send => |*t| t.deinit(gpa),
                else => {},
            }
        }
    };

    const Workspace = union(enum) {
        @"switch": Switch,
        new: ?[]u8,
        rename: Rename,
        close: ?[]u8,

        fn parse(gpa: Allocator, args: []const []const u8) !@This() {
            if (args.len < 1) return error.MissingArgument;
            const tag = try parseOperation(std.meta.Tag(@This()), args[0]);

            switch (tag) {
                .@"switch" => return .{ .@"switch" = try Switch.parse(gpa, args[1..]) },
                .rename => return .{ .rename = try Rename.parse(gpa, args[1..]) },
                .close => {
                    if (args.len == 1) return .{ .close = null };
                    if (args.len == 2) return .{ .close = try gpa.dupe(u8, args[1]) };
                    return error.TooManyArguments;
                },
                .new => {
                    if (args.len == 1) return .{ .new = null };
                    if (args.len == 2) return .{ .new = try gpa.dupe(u8, args[1]) };
                    return error.TooManyArguments;
                },
            }
        }

        const Switch = union(enum) {
            last,
            name: []u8,

            fn parse(gpa: Allocator, args: []const []const u8) !@This() {
                if (args.len < 1) return error.MissingArgument;
                if (args.len > 1) return error.TooManyArguments;
                if (mem.eql(u8, args[0], "--last")) {
                    return .last;
                } else {
                    return .{ .name = try gpa.dupe(u8, args[0]) };
                }
            }
        };

        const Rename = struct {
            old_name: ?[]u8,
            name: []u8,

            fn parse(gpa: Allocator, args: []const []const u8) !@This() {
                if (args.len == 0) return error.MissingArgument;
                if (args.len == 1) return .{ .old_name = null, .name = try gpa.dupe(u8, args[0]) };
                if (args.len == 2) return .{ .old_name = try gpa.dupe(u8, args[0]), .name = try gpa.dupe(u8, args[1]) };
                return error.TooManyArguments;
            }

            fn deinit(self: *@This(), gpa: Allocator) void {
                if (self.old_name) |n| gpa.free(n);
                gpa.free(self.name);
            }
        };

        fn deinit(self: *@This(), gpa: Allocator) void {
            switch (self.*) {
                .@"switch" => |*sw| switch (sw.*) {
                    .last => {},
                    .name => |n| gpa.free(n),
                },
                .new => |n| if (n) |s| gpa.free(s),
                .rename => |*r| r.deinit(gpa),
                .close => |n| if (n) |s| gpa.free(s),
            }
        }
    };

    const ResizeArgs = struct {
        dimension: Dimension,
        value: []u8,

        fn parse(gpa: Allocator, args: []const []const u8) !@This() {
            if (args.len < 2) return error.MissingArgument;
            if (args.len > 2) return error.TooManyArguments;
            return .{
                .dimension = std.meta.stringToEnum(Dimension, args[0]) orelse return error.InvalidDimension,
                .value = try gpa.dupe(u8, args[1]),
            };
        }

        fn deinit(self: *@This(), gpa: Allocator) void {
            gpa.free(self.value);
        }
    };

    const Dimension = enum {
        width,
        height,
    };

    const Direction = enum {
        next,
        prev,

        fn parse(args: []const []const u8) !@This() {
            if (args.len < 1) return error.MissingArgument;
            if (args.len > 1) return error.TooManyArguments;

            return std.meta.stringToEnum(
                @This(),
                args[0],
            ) orelse error.InvalidDirection;
        }
    };

    const Side = enum {
        left,
        right,

        fn parse(args: []const []const u8) !@This() {
            if (args.len < 1) return error.MissingArgument;
            if (args.len > 1) return error.TooManyArguments;

            return std.meta.stringToEnum(
                @This(),
                args[0],
            ) orelse error.InvalidDirection;
        }
    };

    pub const OutputTarget = union(enum) {
        direction: Direction,
        id: [output_id_len]u8,
        name: []u8,

        fn parse(gpa: Allocator, args: []const []const u8) !@This() {
            if (args.len < 1) return error.MissingArgument;
            if (args.len > 1) return error.TooManyArguments;
            if (std.meta.stringToEnum(Direction, args[0])) |dir| return .{ .direction = dir };
            if (parseOutputId(args[0])) |id| return .{ .id = id };
            return .{ .name = try gpa.dupe(u8, args[0]) };
        }

        fn deinit(self: *@This(), gpa: Allocator) void {
            switch (self.*) {
                .name => |n| gpa.free(n),
                else => {},
            }
        }
    };

    const WindowFocus = union(enum) {
        direction: Direction,
        id: [window_id_len]u8,

        fn parse(args: []const []const u8) !@This() {
            if (args.len < 1) return error.MissingArgument;
            if (args.len > 1) return error.TooManyArguments;
            if (std.meta.stringToEnum(Direction, args[0])) |dir| return .{ .direction = dir };
            return .{ .id = try parseWindowId(args[0]) };
        }
    };

    const WindowSwap = union(enum) {
        direction: Direction,
        ids: struct {
            a: [window_id_len]u8,
            // null swaps with the focused window
            b: ?[window_id_len]u8,
        },

        fn parse(args: []const []const u8) !@This() {
            if (args.len < 1) return error.MissingArgument;
            if (std.meta.stringToEnum(Direction, args[0])) |dir| {
                if (args.len > 1) return error.TooManyArguments;
                return .{ .direction = dir };
            }
            if (args.len > 2) return error.TooManyArguments;
            return .{ .ids = .{
                .a = try parseWindowId(args[0]),
                .b = if (args.len == 2) try parseWindowId(args[1]) else null,
            } };
        }
    };
};

pub const PointerAction = union(enum) {
    action: Action,
    interactive_pointer_action: InteractivePointerAction,
};

pub const InteractivePointerAction = enum {
    @"move-window",
    @"resize-window",
    scroll,

    fn parse(args: []const []const u8) !@This() {
        if (args.len < 1) return error.MissingArgument;
        if (args.len > 1) return error.TooManyArguments;

        return parseOperation(@This(), args[0]);
    }
};

/// Triggered by IPC
pub const Query = union(enum) {
    list: List,
    get: Get,

    fn parse(_: Allocator, args: []const []const u8) !@This() {
        if (args.len < 2) return error.MissingArgument;
        if (mem.eql(u8, args[1], "list")) {
            return .{ .list = try List.parse(args) };
        } else if (mem.eql(u8, args[1], "get")) {
            return .{ .get = try Get.parse(args) };
        }
        return error.InvalidCommand;
    }

    const Args = struct {
        json: bool = false,
        watch: bool = false,

        fn parse(args: []const []const u8) !@This() {
            var result: @This() = .{};
            for (args) |arg| {
                if (mem.eql(u8, arg, "--json")) {
                    result.json = true;
                } else if (mem.eql(u8, arg, "--watch")) {
                    result.watch = true;
                } else {
                    return error.InvalidCommand;
                }
            }
            return result;
        }
    };

    fn parseWatchFlag(args: []const []const u8) !bool {
        var watch = false;
        for (args) |arg| {
            if (mem.eql(u8, arg, "--watch")) {
                watch = true;
            } else {
                return error.TooManyArguments;
            }
        }
        return watch;
    }

    const List = union(enum) {
        workspace: Args,
        window: Args,
        output: Args,
        rule: Args,

        fn parse(args: []const []const u8) !@This() {
            const tag = try parseCommand(std.meta.Tag(@This()), args[0]);
            const list_args = try Args.parse(args[2..]);
            // --watch cannot be combined with non-JSON output
            if (list_args.watch and !list_args.json) return error.InvalidValue;
            return switch (tag) {
                .workspace => .{ .workspace = list_args },
                .window => .{ .window = list_args },
                .output => .{ .output = list_args },
                .rule => .{ .rule = list_args },
            };
        }
    };

    const Get = union(enum) {
        mode: bool,
        layout: bool,
        workspace: bool,
        output: bool,
        window: bool,

        fn parse(args: []const []const u8) !@This() {
            const tag = try parseCommand(std.meta.Tag(@This()), args[0]);
            const watch = try parseWatchFlag(args[2..]);
            return switch (tag) {
                .mode => .{ .mode = watch },
                .layout => .{ .layout = watch },
                .workspace => .{ .workspace = watch },
                .output => .{ .output = watch },
                .window => .{ .window = watch },
            };
        }
    };
};

/// Triggered by IPC
pub const ConfigAction = union(enum) {
    binding: Binding,
    @"pointer-binding": PointerBinding,
    rule: Rule,

    fn parse(gpa: Allocator, args: []const []const u8) !@This() {
        if (args.len < 1) return error.MissingArgument;

        const tag = try parseCommand(std.meta.Tag(@This()), args[0]);

        switch (tag) {
            .binding => return .{ .binding = try Binding.parse(gpa, args[1..]) },
            .@"pointer-binding" => {
                return .{ .@"pointer-binding" = try PointerBinding.parse(gpa, args[1..]) };
            },
            .rule => return .{ .rule = try Rule.parse(gpa, args[1..]) },
        }
    }

    pub fn deinit(self: *@This(), gpa: Allocator) void {
        switch (self.*) {
            .rule => |*r| switch (r.*) {
                .add, .del => |a| {
                    if (a.app_id) |s| gpa.free(s);
                    if (a.title) |s| gpa.free(s);

                    if (a.args) |args| {
                        for (args) |arg| gpa.free(arg);
                        gpa.free(args);
                    }
                },
            },
            else => {},
        }
    }

    pub const Rule = union(enum) {
        add: AddArgs,
        del: AddArgs,

        fn parse(gpa: Allocator, args: []const []const u8) !@This() {
            if (args.len < 1) return error.MissingArgument;
            const tag = try parseCommand(std.meta.Tag(@This()), args[0]);
            switch (tag) {
                .add => return .{ .add = try AddArgs.parse(gpa, args[1..], true) },
                .del => return .{ .del = try AddArgs.parse(gpa, args[1..], false) },
            }
        }

        pub const Kind = enum {
            float,
            @"no-float",
            tearing,
            @"no-tearing",
            workspace,

            comptime {
                for (std.enums.values(RuleListId)) |id| {
                    for (std.enums.values(Kind)) |k| {
                        if (k.ruleListId() == id) break;
                    } else @compileError("rule not implemented in cmd.zig: " ++ @tagName(id));
                }
            }

            pub fn ruleListId(self: Kind) RuleListId {
                return switch (self) {
                    .float, .@"no-float" => .float,
                    .tearing, .@"no-tearing" => .tearing,
                    .workspace => .workspace,
                };
            }

            pub fn positive(self: Kind) bool {
                return switch (self) {
                    .float, .tearing => true,
                    .@"no-float", .@"no-tearing" => false,
                    .workspace => true,
                };
            }
        };

        const AddArgs = struct {
            kind: Kind,
            app_id: ?[]const u8 = null,
            title: ?[]const u8 = null,
            args: ?[]const []const u8 = null,

            fn parse(gpa: Allocator, args: []const []const u8, is_add: bool) !@This() {
                if (args.len < 1) return error.MissingArgument;
                const kind = std.meta.stringToEnum(Kind, args[0]) orelse
                    return error.InvalidAction;

                var out: @This() = .{ .kind = kind };
                var rest = args[1..];

                while (rest.len > 0) {
                    if (mem.eql(u8, rest[0], "--app-id")) {
                        if (rest.len < 2) return error.MissingArgument;
                        out.app_id = try dupeGlob(gpa, rest[1]);
                        rest = rest[2..];
                    } else if (mem.eql(u8, rest[0], "--title")) {
                        if (rest.len < 2) return error.MissingArgument;
                        out.title = try dupeGlob(gpa, rest[1]);
                        rest = rest[2..];
                    } else {
                        break;
                    }
                }

                if (is_add) {
                    if (kind == .workspace) {
                        if (rest.len == 0) return error.MissingArgument;
                    } else if (rest.len > 0) {
                        return error.TooManyArguments;
                    }
                } else {
                    // Silently ignore extra arguments for rule del
                    rest = &[_][]const u8{};
                }

                if (rest.len > 0) {
                    const out_args = try gpa.alloc([]const u8, rest.len);
                    var count: usize = 0;
                    errdefer {
                        for (out_args[0..count]) |arg| gpa.free(arg);
                        gpa.free(out_args);
                    }

                    for (rest, 0..) |arg, i| {
                        out_args[i] = try gpa.dupe(u8, arg);
                        count += 1;
                    }

                    out.args = out_args;
                }

                // Both can be null (catch-all)
                return out;
            }

            /// "*" glob is normalized to null
            fn dupeGlob(gpa: Allocator, s: []const u8) !?[]const u8 {
                if (mem.eql(u8, s, "*")) return null;
                globber.validate(s) catch return error.InvalidValue;
                return try gpa.dupe(u8, s);
            }
        };
    };

    const Binding = union(enum) {
        set: BindingArgs,
        unset: UnsetArgs,

        fn parse(gpa: Allocator, args: []const []const u8) !@This() {
            if (args.len < 1) return error.MissingArgument;

            const tag = try parseCommand(std.meta.Tag(@This()), args[0]);

            switch (tag) {
                .set => return .{ .set = try BindingArgs.parse(gpa, args[1..]) },
                .unset => return .{ .unset = try UnsetArgs.parse(args[1..]) },
            }
        }

        const BindingArgs = struct {
            mode: []const u8,
            modifiers: Modifiers,
            keysym: Keysym,
            action: Action,
            repeat: bool = false,
            release: bool = false, // TODO

            fn parse(gpa: Allocator, args: []const []const u8) !@This() {
                var rest = args;
                var repeat = false;

                if (rest.len > 0 and mem.eql(u8, rest[0], "--repeat")) {
                    repeat = true;
                    rest = rest[1..];
                }

                if (rest.len < 4) return error.MissingArgument;
                return .{
                    .mode = rest[0],
                    .modifiers = try parseModifiers(rest[1]),
                    .keysym = try parseKeysym(rest[2]),
                    .action = try Action.parse(gpa, rest[3..]),
                    .repeat = repeat,
                };
            }
        };

        const UnsetArgs = struct {
            mode: []const u8,
            modifiers: Modifiers,
            keysym: Keysym,

            fn parse(args: []const []const u8) !@This() {
                if (args.len < 3) return error.MissingArgument;
                if (args.len > 3) return error.TooManyArguments;
                return .{
                    .mode = args[0],
                    .modifiers = try parseModifiers(args[1]),
                    .keysym = try parseKeysym(args[2]),
                };
            }
        };
    };

    const PointerBinding = union(enum) {
        set: PointerBindingArgs,
        unset: PointerUnsetArgs,

        fn parse(gpa: Allocator, args: []const []const u8) !@This() {
            if (args.len < 1) return error.MissingArgument;

            const tag = try parseCommand(std.meta.Tag(@This()), args[0]);

            switch (tag) {
                .set => return .{ .set = try PointerBindingArgs.parse(gpa, args[1..]) },
                .unset => return .{ .unset = try PointerUnsetArgs.parse(args[1..]) },
            }
        }

        const PointerBindingArgs = struct {
            mode: []const u8,
            modifiers: Modifiers,
            event_code: u32,
            pointer_action: PointerAction,
            release: bool = false,

            fn parse(gpa: Allocator, args: []const []const u8) !@This() {
                if (args.len < 4) return error.MissingArgument;
                return .{
                    .mode = args[0],
                    .modifiers = try parseModifiers(args[1]),
                    .event_code = try parseEventCode(args[2]),
                    .pointer_action = if (std.meta.stringToEnum(InteractivePointerAction, args[3])) |ipa|
                        .{ .interactive_pointer_action = ipa }
                    else
                        .{ .action = try Action.parse(gpa, args[3..]) },
                };
            }
        };

        const PointerUnsetArgs = struct {
            mode: []const u8,
            modifiers: Modifiers,
            event_code: u32,

            fn parse(args: []const []const u8) !@This() {
                if (args.len < 3) return error.MissingArgument;
                if (args.len > 3) return error.TooManyArguments;
                return .{
                    .mode = args[0],
                    .modifiers = try parseModifiers(args[1]),
                    .event_code = try parseEventCode(args[2]),
                };
            }
        };
    };
};

fn parseCommand(comptime T: type, s: []const u8) !T {
    return std.meta.stringToEnum(T, s) orelse error.InvalidCommand;
}

fn parseOperation(comptime T: type, s: []const u8) !T {
    return std.meta.stringToEnum(T, s) orelse error.InvalidOperation;
}

fn parseOutputId(arg: []const u8) ?[output_id_len]u8 {
    if (arg.len != output_id_len) return null;
    for (arg) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    var id: [output_id_len]u8 = undefined;
    @memcpy(&id, arg);
    return id;
}

fn parseWindowId(arg: []const u8) ![window_id_len]u8 {
    if (arg.len != window_id_len) return error.InvalidWindowId;
    var id: [window_id_len]u8 = undefined;
    @memcpy(&id, arg);
    return id;
}

fn parseModifiers(arg: []const u8) !Modifiers {
    var out: Modifiers = .{};
    var it = std.mem.splitScalar(u8, arg, '+');
    while (it.next()) |s| {
        const t = std.mem.trim(u8, s, " \t\r\n");
        if (std.mem.eql(u8, t, "Shift")) {
            out.shift = true;
        } else if (std.mem.eql(u8, t, "Control")) {
            out.ctrl = true;
        } else if (std.mem.eql(u8, t, "Alt")) {
            out.mod1 = true;
        } else if (std.mem.eql(u8, t, "Mod3")) {
            out.mod3 = true;
        } else if (std.mem.eql(u8, t, "Super")) {
            out.mod4 = true;
        } else if (std.mem.eql(u8, t, "Mod5")) {
            out.mod5 = true;
        } else if (std.mem.eql(u8, t, "None")) {
            return .{};
        } else {
            return error.InvalidModifiers;
        }
    }
    if (std.meta.eql(out, .{})) {
        return error.InvalidModifiers;
    }
    return out;
}

fn parseKeysym(arg: []const u8) !Keysym {
    var buf: [128]u8 = undefined;
    if (arg.len >= buf.len) return error.InvalidKeysym;
    @memcpy(buf[0..arg.len], arg);
    buf[arg.len] = 0;

    const keysym = Keysym.fromName(buf[0..arg.len :0], .case_insensitive);
    if (keysym == .NoSymbol) return error.InvalidKeysym;
    return keysym;
}

fn parseEventCode(arg: []const u8) !u32 {
    const c = @import("c");

    var buf: [128]u8 = undefined;
    if (arg.len >= buf.len) return error.InvalidEventCode;
    @memcpy(buf[0..arg.len], arg);
    buf[arg.len] = 0;

    const event_code = c.libevdev_event_code_from_name(c.EV_KEY, buf[0..arg.len :0]);
    if (event_code < 1) return error.InvalidEventCode;

    return @intCast(event_code);
}
