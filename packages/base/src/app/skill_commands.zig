const std = @import("std");
const Scope = @import("skill_sources.zig").SourceScope;
const Visibility = @import("session_inputs.zig").Skills.Visibility;

pub const Completion = struct {
    name: []const u8,
    description: []const u8,
    argument_hint: []const u8 = "",
    takes_arguments: bool = false,
    user_invocable: bool = true,
    scope: ?Scope = null,
};

pub const Completions = struct {
    skills: []const Completion,
    show_models: bool,
    show_teamwork: bool,
};

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    when_to_use: []const u8 = "",
    scope: Scope,
    author_locked: bool = false,
};

pub const Catalog = struct {
    skills: []const Skill,
    states: []const Visibility,
    issue_count: usize = 0,
};

pub const Change = struct { name: []const u8, state: Visibility };
pub const SaveError = error{ NoProjectRoot, SettingsUnreadable, MalformedSettings, WriteFailed, PathTooLong, OutOfMemory };

pub const Command = struct { name: []const u8, rest: []const u8 };
pub const Status = enum { unknown, disabled, unavailable, ready };
pub const Action = union(enum) {
    catalog: ?[]const u8,
    invalid_arguments: anyerror,
    handled,
    disabled,
    unknown,
    missing_from_catalog,
};

pub const Session = struct {
    ctx: *anyopaque,
    teamwork_enabled: *const fn (*anyopaque) bool,
    completions: *const fn (*anyopaque, std.mem.Allocator) error{OutOfMemory}!Completions,
    catalog: *const fn (*anyopaque, std.mem.Allocator) error{OutOfMemory}!?Catalog,
    save: *const fn (*anyopaque, std.mem.Allocator, []const Change) SaveError!void,
    parse: *const fn ([]const u8) ?Command,
    status: *const fn (*anyopaque, Command) Status,
    dispatch: *const fn (*anyopaque, Command, *std.heap.ArenaAllocator, bool) anyerror!Action,
    clear: *const fn (*anyopaque) void,
};
