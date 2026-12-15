const std = @import("std");
const sdk = @import("agentcore-sdk");
const inputs = @import("metacodes-base").app.session_inputs;
const abi_session = @import("abi_session.zig");
const Rules = @import("permission_rules.zig").Rules;
const Target = @import("model_switch.zig").Target;
const host_tools = @import("host_tools.zig");
const skill_catalog = @import("skill_catalog.zig");

pub const unbound_credential = "none";
pub const unbound_model = "unbound";

pub const team_tools = host_tools.live ++ [_][]const u8{ "TeamCreate", "TeamDelete", "SendMessage", "SpawnTeammate" };

pub fn permissionRules(gpa: std.mem.Allocator, permissions: inputs.Permissions) inputs.Permissions.Error!*Rules {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    return Rules.create(gpa, try permissions.snapshot(permissions.ctx, scratch.allocator()));
}

pub fn permissionCode(mode: anytype) u32 {
    return switch (mode) {
        .default, .prompt => sdk.types.PERMISSION_DEFAULT,
        .accept_edits => sdk.types.PERMISSION_ACCEPT_EDITS,
        .auto => sdk.types.PERMISSION_AUTO,
        .dont_ask => sdk.types.PERMISSION_DONT_ASK,
        .bypass_permissions, .bypass => sdk.types.PERMISSION_FULL_ACCESS,
    };
}

pub fn target(active: inputs.Route) error{ProviderNotOnAbi}!Target {
    return .{ .route = try route(active), .effort = active.effort };
}

pub fn route(active: inputs.Route) error{ProviderNotOnAbi}!abi_session.Route {
    var result: abi_session.Route = .{
        .provider_kind_code = switch (active.protocol) {
            .anthropic => sdk.types.PROVIDER_ANTHROPIC,
            .openai, .openai_responses => sdk.types.PROVIDER_OPENAI,
            .gemini => sdk.types.PROVIDER_GEMINI,
            .bedrock => sdk.types.PROVIDER_BEDROCK,
        },
        .protocol_kind_code = if (active.protocol == .openai_responses) sdk.types.OPENAI_PROTOCOL_RESPONSES else sdk.types.PROTOCOL_DEFAULT,
        .base_url = active.base_url,
        .api_key = unbound_credential,
        .model = unbound_model,
    };
    const binding = active.binding orelse return result;
    if (binding.api_key.len > 0) result.api_key = binding.api_key;
    if (binding.model.len > 0) result.model = binding.model;
    if (binding.auth) |scheme| result.auth_scheme = try authScheme(scheme);
    if (binding.route_vendor != null or binding.model_vendor != null or binding.request_profile != null) {
        result.dialect = .{ .route = binding.route_vendor, .model = binding.model_vendor, .request_profile = binding.request_profile };
    }
    return result;
}

fn authScheme(scheme: inputs.Auth) error{ProviderNotOnAbi}!abi_session.AuthScheme {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const written = switch (scheme) {
        .bearer => writer.writeAll("bearer"),
        .api_key_header => |name| writer.print("header:{s}", .{name}),
        .custom_header => |header| writer.print("header:{s}:{s}", .{ header.name, header.value_prefix }),
        .signed_adapter => |name| writer.print("signed:{s}", .{name}),
    };
    written catch return error.ProviderNotOnAbi;
    return abi_session.AuthScheme.of(writer.buffered()) catch return error.ProviderNotOnAbi;
}

pub fn resolveSkills(skills: inputs.Skills, gpa: std.mem.Allocator, kernel: anytype, workspace_root: []const u8, workspace_home: []const u8) error{OutOfMemory}!*skill_catalog.Catalog {
    const cwd = skills.cwd;
    const repo_root = @import("metacodes-base").util.path.findRepoRoot(gpa, cwd) catch try gpa.dupe(u8, cwd);
    defer gpa.free(repo_root);
    return skill_catalog.Catalog.resolve(gpa, kernel.api, kernel.runtime, .{
        .workspace_root = workspace_root,
        .workspace_home = workspace_home,
        .cwd = cwd,
        .repo_root = repo_root,
        .state_root = skills.state_root,
        .codex_home = @import("platform").paths.codexHomeEnv() orelse "",
        .additional_dirs = skills.additional_dirs,
        .plugin_sources = skills.plugin_sources,
    }, skills);
}

pub const RunPolicyParts = struct {
    configured_mcp: bool,
    stall_gate: ?[]const u8 = null,
};

const RunPolicy = struct {
    const Stall = struct { mode: []const u8 };
    stall_gate: ?Stall = null,
    progress_updates_observe: bool,
    background_job_notifications: bool = true,
    project_instructions: bool = true,
    session_start_date: bool = true,
    defer_mcp_tools: bool = true,
    configured_mcp: bool,
    harnessmm: bool,
    rsi: bool,
    rsi_policy: ?[]const u8 = null,
    model_tiers: ?inputs.Tiers = null,
    request_overrides: inputs.RequestOverrides,
    host_command: []const u8,
};

pub fn runPolicyJson(source: inputs.Policy, gpa: std.mem.Allocator, parts: RunPolicyParts) error{OutOfMemory}![]u8 {
    const rsi_policy: ?[]u8 = if (source.rsi) (if (source.rsi_policy_path) |path| try std.fs.path.resolve(gpa, &.{ source.cwd, path }) else null) else null;
    defer if (rsi_policy) |path| gpa.free(path);
    const policy: RunPolicy = .{
        .stall_gate = if (parts.stall_gate) |mode| .{ .mode = mode } else null,
        .progress_updates_observe = source.progress_updates_observe,
        .configured_mcp = parts.configured_mcp,
        .harnessmm = source.harnessmm,
        .rsi = source.rsi,
        .rsi_policy = rsi_policy,
        .model_tiers = source.model_tiers,
        .request_overrides = source.request_overrides,
        .host_command = source.host_command,
    };
    return std.json.Stringify.valueAlloc(gpa, policy, .{ .emit_null_optional_fields = false });
}

pub fn followModelTiers(current: ?inputs.Tiers, gpa: std.mem.Allocator, session: *abi_session.Session) abi_session.Error!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const held = if (session.run_policy_json.len > 0) session.run_policy_json else "{}";
    var policy = std.json.parseFromSliceLeaky(std.json.Value, arena, held, .{}) catch return error.Refused;
    if (policy != .object) return error.Refused;
    const before = try std.json.Stringify.valueAlloc(arena, policy, .{});
    if (current) |tiers| {
        const text = try std.json.Stringify.valueAlloc(arena, tiers, .{ .emit_null_optional_fields = false });
        try policy.object.put(arena, "model_tiers", std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.Refused);
    } else _ = policy.object.orderedRemove("model_tiers");
    const after = try std.json.Stringify.valueAlloc(arena, policy, .{});
    if (std.mem.eql(u8, before, after)) return;
    try session.setRunPolicy(after);
}

pub fn leadTeam() sdk.types.TeamConfigV1 {
    var team = std.mem.zeroes(sdk.types.TeamConfigV1);
    team.struct_size = @sizeOf(sdk.types.TeamConfigV1);
    team.role_code = sdk.types.TEAM_ROLE_LEAD;
    return team;
}

pub const SessionId = union(enum) { new: []const u8, saved: []const u8 };

pub const Parts = struct {
    route: abi_session.Route,
    session_id: SessionId,
    permission_mode_code: u32,
    rules: *const sdk.types.PermissionRuleSetV1,
    skills: ?*const skill_catalog.Catalog,
    team: *const sdk.types.TeamConfigV1,
    policy_json: []const u8,
};

pub fn config(workspace: inputs.Workspace, parts: Parts) abi_session.Config {
    return .{
        .provider_kind_code = parts.route.provider_kind_code,
        .protocol_kind_code = parts.route.protocol_kind_code,
        .permission_mode_code = parts.permission_mode_code,
        .permission_rules = parts.rules,
        .api_key = parts.route.api_key,
        .base_url = parts.route.base_url,
        .auth_scheme = parts.route.auth_scheme,
        .dialect = parts.route.dialect,
        .skill_catalog = if (parts.skills) |skills| skills.handle else null,
        .skill_policy = if (parts.skills) |skills| &skills.policy else null,
        .skill_policy_version = if (parts.skills) |skills| skills.version else 0,
        .workspace_root = workspace.root,
        .workspace_home = workspace.home,
        .model = parts.route.model,
        .allowed_tools = if (workspace.agent_teams) &team_tools else &host_tools.live,
        .saved_session_id = switch (parts.session_id) {
            .saved => |id| id,
            .new => "",
        },
        .new_session_id = switch (parts.session_id) {
            .saved => "",
            .new => |id| id,
        },
        .run_control_flags = sdk.types.RUN_CONTROL_ALL,
        .run_journal_mode_code = sdk.types.RUN_JOURNAL_DURABLE_WORKSPACE,
        .team = if (workspace.agent_teams) parts.team else null,
        .run_policy_json = parts.policy_json,
        .reasoning_effort = workspace.effort,
        .additional_directories = workspace.additional_dirs,
        .callback_flags = sdk.types.CALLBACK_FLAGS_ALL,
    };
}
