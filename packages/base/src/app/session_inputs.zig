const std = @import("std");
const PermissionMode = @import("../util/permission_mode.zig").PermissionMode;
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
    remembered_count: ?*const fn (*anyopaque) usize = null,

    pub const Error = error{ OutOfMemory, InvalidRule, ResourceLimit };

    pub fn alwaysComesBack(writes_settings_file: bool, home: []const u8, write_root: []const u8, read_root: ?[]const u8) bool {
        const project = read_root orelse return false;
        if (!writes_settings_file or home.len == 0) return false;
        return std.mem.eql(u8, write_root, project);
    }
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

pub const Worktree = struct {
    state_root: []const u8,
    repo_root: []const u8,
};

pub const StallGate = enum { host_default, enforce, observe, off };

pub const TurnPolicy = struct {
    pub const Mode = enum { enforce, observe };
    pub const Check = struct { command: []const u8, mode: Mode, max_continuations: ?u8 };
    pub const Verifier = struct { mode: Mode, model: ?[]const u8 };
    pub const Cadence = struct { observe: bool, first: ?u32, second: ?u32 };

    check_gate: ?Check = null,
    isolated_verifier: ?Verifier = null,
    learning_turn: ?Mode = null,
    test_integrity: ?Mode = null,
    stall_gate: StallGate = .host_default,
    delivery_cadence: ?Cadence = null,
    progress_updates: bool = true,
    progress_updates_observe: bool = false,
};

pub const Turn = struct {
    pub const Model = struct {
        provider: []const u8,
        model: []const u8,
        permission_mode: []const u8,
        max_input_tokens: u64,
        max_output_tokens: u64,
    };

    model: Model,
    policy: TurnPolicy,
};

pub const Launch = struct {
    workspace: Workspace,
    route: Route,
    skills: Skills,
    permissions: Permissions,
    mode: PermissionMode,
    policy: Policy,
    configured_mcp: bool,
    stall_gate: StallGate,
    worktree: ?Worktree,
};

pub const Updates = struct {
    teammate_launch: ?*const fn (*anyopaque) ?Launch = null,
    ctx: *anyopaque,
    refresh_route: *const fn (*anyopaque) Routing,
    record_mode: *const fn (*anyopaque, PermissionMode) void,
    cwd: *const fn (*anyopaque) []const u8,
    mcp_dirs: *const fn (*anyopaque) ?[]const []const u8,
    poll_skills: *const fn (*anyopaque, bool) ?SkillUpdate,

    pub const Routing = struct {
        route: Route,
        tiers: ?Tiers,
        refresh_error: ?anyerror,
        credential_changed: bool = false,
        provider_profile: ?[]const u8 = null,
    };

    pub const SkillUpdate = struct {
        skills: Skills,
        home: []const u8,
    };
};
