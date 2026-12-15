const std = @import("std");
const Effort = @import("../util/reasoning_effort.zig").ReasoningEffort;

pub const Source = struct {
    ctx: *anyopaque,
    status: *const fn (*anyopaque, Kind) Status,
    key: *const fn (*anyopaque, usize) Key,
    model: *const fn (*anyopaque, usize) Model,
    reasoning: *const fn (*anyopaque, usize) Reasoning,
};

pub const Kind = enum { keys, models };
pub const Status = struct { count: usize, loading: bool };

pub const Key = struct {
    label: []const u8,
    group: []const u8,
    suffix: []const u8,
};

pub const Capability = enum { web_search, server_tool, extended_thinking, prompt_cache, structured_output };

pub const Model = struct {
    model_id: []const u8,
    current: bool,
    max_input_tokens: ?u32,
    max_tokens: ?u32,
    capabilities: std.EnumSet(Capability),
};

pub const Reasoning = struct {
    model_id: ?[]const u8 = null,
    choices: [8]Choice = undefined,
    len: usize = 0,

    pub const Choice = struct {
        label: []const u8,
        effort: ?Effort,
    };
};
