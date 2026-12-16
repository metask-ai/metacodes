const std = @import("std");
const view = @import("startup_view.zig");

pub const no_key_placeholder = "none";

pub const Listing = struct {
    aliases: []const Alias,
    variable_used: bool,

    pub const Alias = struct {
        name: []const u8,
        origin: enum { shell, local, unset },
        used: bool,
    };
};

pub const Request = union(enum) {
    variable: []const u8,
    profile: struct {
        aliases: []const view.KeyEnv,
        stored_path: ?[]const u8,
    },
};

pub const Probe = union(enum) {
    stored: []const u8,
    variable: struct {
        source: view.KeySource,
        secret: []const u8,
    },
};

pub const Reader = struct {
    root: []const u8,
    path: []const u8,
    list: *const fn (std.mem.Allocator, []const u8, []const view.KeyEnv) error{OutOfMemory}!Listing,
    probe: *const fn (std.mem.Allocator, []const u8, Request) ?Probe,
};

pub const Overrides = struct {
    ctx: *const anyopaque,
    find: *const fn (*const anyopaque, std.mem.Allocator, []const view.KeyEnv) ?Override,

    pub fn source(self: Overrides, arena: std.mem.Allocator, id: []const u8, sources: []const view.KeySources) ?view.KeySource {
        for (sources) |provider| {
            if (!std.mem.eql(u8, provider.id, id)) continue;
            const found = self.find(self.ctx, arena, provider.key.env) orelse return null;
            return .{ .name = found.name, .local = found.path != null };
        }
        return null;
    }
};

pub const Override = struct {
    name: []const u8,
    path: ?[]const u8,
};

pub const LoginConfig = struct {
    ctx: *anyopaque,
    overrides: Overrides,
    preview: *const fn (*anyopaque, view.Login) anyerror!view.Preview,
    close: *const fn (*anyopaque) void,
};

pub const MetaskLogout = struct {
    default_cleared: bool,
    shell_key: bool,
    local_key_path: ?[]const u8 = null,
};
