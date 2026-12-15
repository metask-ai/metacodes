const std = @import("std");

pub const Session = struct {
    ctx: *anyopaque,
    valid_id: *const fn ([]const u8) bool,
    list: *const fn (*anyopaque, Visit) anyerror!Summary,
    set_enabled: *const fn (*anyopaque, []const u8, bool) anyerror!bool,
    remove: *const fn (*anyopaque, []const u8, RemoveDefinition) anyerror!Removal,
    refresh: *const fn (*anyopaque, ?DownloadNotice) anyerror!Refresh,
};

pub const Visit = *const fn (Route) void;
pub const Summary = struct { total: usize, revision: u64 };
pub const Route = struct {
    provider: []const u8,
    channel: []const u8,
    protocol: []const u8,
    model: []const u8,
    account: ?[]const u8,
    context_window: ?u32,
    priced: bool,
    is_current: bool,
};

pub const DownloadNotice = *const fn () void;
pub const Refresh = struct {
    count: usize = 0,
    last_error: ?anyerror = null,
};

pub const RemoveDefinition = *const fn (std.mem.Allocator, []const u8) RemoveError!?Removal;
pub const RemoveError = error{ NotConfigured, Rejected, ConfigUnavailable, RuntimeNotStarted, OutOfMemory, LockBusy, RevisionConflict, WriteFailed };
pub const Removal = struct {
    in_use: bool = false,
    config_revision: ?u64 = null,
    definition: bool = false,
    settings: bool = false,
    default_forgotten: bool = false,
    key: bool = false,
    key_left: bool = false,
    login: bool = false,
    login_left: bool = false,
};
