const std = @import("std");

pub const Selection = union(enum) { all, one: []const u8 };
pub const Request = struct {
    state_root: []const u8,
    cwd: []const u8,
    workspace_root: []const u8,
    select: Selection,
};

pub const Result = struct {
    name: []const u8,
    outcome: union(enum) {
        not_checked,
        connected: struct { tool_count: usize, protocol_version: []const u8 },
        credentials_refused,
        login_required,
        failed: []const u8,
    },
};

pub const Checker = struct {
    io: std.Io,
    check: *const fn (std.mem.Allocator, std.Io, Request) error{OutOfMemory}![]const Result,
};
