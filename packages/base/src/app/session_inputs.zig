const std = @import("std");
const Source = @import("skill_sources.zig").Source;

pub const Auth = union(enum) {
    bearer,
    api_key_header: []const u8,
    custom_header: struct { name: []const u8, value_prefix: []const u8 },
    signed_adapter: []const u8,
};

pub const Binding = struct {
    api_key: []const u8,
    model: []const u8,
    auth: ?Auth,
    route_vendor: ?[]const u8,
    model_vendor: ?[]const u8,
    request_profile: ?[]const u8,
};

pub const Protocol = enum { anthropic, openai, openai_responses, gemini, bedrock };

pub const Route = struct {
    protocol: Protocol,
    base_url: []const u8,
    binding: ?Binding,
    effort: ?[]const u8,
};

pub const Workspace = struct {
    root: []const u8,
    home: []const u8,
    additional_dirs: []const []const u8,
    agent_teams: bool,
    effort: ?[]const u8,
};

pub const Skills = struct {
    cwd: []const u8,
    state_root: []const u8,
    additional_dirs: []const []const u8,
    plugin_sources: []const Source,
    ctx: *const anyopaque,
    visibility: *const fn (*const anyopaque, []const u8) Visibility,

    pub const Visibility = enum { on, name_only, user_invocable_only, off };

    pub fn overrideState(self: Skills, name: []const u8) Visibility {
        return self.visibility(self.ctx, name);
    }
};

pub const PermissionRules = struct {
    allow: []const []const u8 = &.{},
    ask: []const []const u8 = &.{},
    deny: []const []const u8 = &.{},
    remembered: usize = 0,
};

pub const Permissions = struct {
    ctx: *anyopaque,
    snapshot: *const fn (*anyopaque, std.mem.Allocator) Error!PermissionRules,

    pub const Error = error{ OutOfMemory, InvalidRule, ResourceLimit };
};

pub const RequestOverrides = struct {
    temperature: ?f32,
    top_p: ?f32,
    max_tokens: ?u32,
    prompt_cache_key: ?[]const u8,
    parallel_tool_calls: ?bool,
    response_format: ?[]const u8,
};

pub const Tier = struct { model: ?[]const u8 = null, effort: ?[]const u8 = null };
pub const Tiers = struct { low: Tier, mid: Tier, high: Tier };

pub const Policy = struct {
    cwd: []const u8,
    progress_updates_observe: bool,
    harnessmm: bool,
    rsi: bool,
    rsi_policy_path: ?[]const u8,
    model_tiers: ?Tiers,
    request_overrides: RequestOverrides,
    host_command: []const u8,
};
