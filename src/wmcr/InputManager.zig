const std = @import("std");
const mem = std.mem;
const log = std.log.scoped(.InputManager);

const wayland = @import("wayland");
const river = wayland.client.river;

const Config = @import("Config.zig");
const oom = @import("utils").oom;

const Self = @This();

gpa: mem.Allocator,
object: *river.InputManagerV1,
config: *Config,

input_devices: std.ArrayList(*river.InputDeviceV1) = .empty,

pub fn create(gpa: mem.Allocator, object: *river.InputManagerV1, config: *Config) !*Self {
    const self = try gpa.create(Self);
    self.* = .{
        .gpa = gpa,
        .object = object,
        .config = config,
    };

    object.setListener(*Self, inputManagerListener, self);

    return self;
}

pub fn destroy(self: *Self) void {
    for (self.input_devices.items) |device| device.destroy();
    self.input_devices.deinit(self.gpa);
    self.gpa.destroy(self);
}

pub fn applyRepeatInfo(self: *Self) void {
    const rate = self.config.repeat_rate orelse return;
    const delay = self.config.repeat_delay orelse return;
    for (self.input_devices.items) |device| {
        device.setRepeatInfo(rate, delay);
    }
}

fn inputManagerListener(_: *river.InputManagerV1, event: river.InputManagerV1.Event, self: *Self) void {
    switch (event) {
        .input_device => |ev| {
            self.input_devices.append(self.gpa, ev.id) catch oom();
            if (self.config.repeat_rate) |rate| {
                if (self.config.repeat_delay) |delay| {
                    ev.id.setRepeatInfo(rate, delay);
                }
            }
        },
        .finished => {},
    }
}
