const std = @import("std");
const sdk = @import("agentcore-sdk");
const app_mod = @import("metacodes-runner").app_root;
const abi_session = @import("abi_session.zig");
const Rules = @import("permission_rules.zig").Rules;
const PermissionChoice = @import("permission_choice.zig").PermissionChoice;
const host_tools = @import("host_tools.zig");
const skill_catalog = @import("skill_catalog.zig");

pub const unbound_credential = "none";
pub const unbound_model = "unbound";

pub const team_tools = host_tools.live ++ [_][]const u8{ "TeamCreate", "TeamDelete", "SendMessage", "SpawnTeammate" };

pub const RequestOverrides = struct {
    temperature: ?f32,
    top_p: ?f32,
    max_tokens: ?u32,
    prompt_cache_key: ?[]const u8,
    parallel_tool_calls: ?bool,
    response_format: ?[]const u8,
};

pub fn requestOverrides(app: *const app_mod.App) RequestOverrides {
    return .{
        .temperature = app.config.temperature,
        .top_p = app.config.top_p,
        .max_tokens = app.config.max_tokens,
        .prompt_cache_key = app.config.prompt_cache_key,
        .parallel_tool_calls = app.config.parallel_tool_calls,
        .response_format = app.config.response_format,
    };
}

pub fn permissionRules(gpa: std.mem.Allocator, app: *app_mod.App) app_mod.PermissionPolicy.Error!*Rules {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const snapshot = try app_mod.PermissionPolicy.snapshot(app, scratch.allocator());
    return Rules.create(gpa, .{
        .allow = snapshot.allow,
        .ask = snapshot.ask,
        .deny = snapshot.deny,
        .remembered = snapshot.remembered,
    });
}

pub fn rememberPermission(ctx: *anyopaque, tool: []const u8, choice: PermissionChoice) void {
    const app: *app_mod.App = @ptrCast(@alignCast(ctx));
    switch (choice) {
        .allow_always => app_mod.PermissionPolicy.rememberAllow(app, tool),
        .deny_tool_session => app_mod.PermissionPolicy.rememberDeny(app, tool),
        .allow_once, .deny_once => {},
    }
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

pub fn route(app: *app_mod.App) error{ProviderNotOnAbi}!abi_session.Route {
    const provider_code: u32, const base_url: []const u8 = switch (app.config.provider_kind) {
        .anthropic => .{ sdk.types.PROVIDER_ANTHROPIC, app.api_client.base_url },
        .openai => .{ sdk.types.PROVIDER_OPENAI, app.openai_client.?.base_url orelse "" },
        .gemini => .{ sdk.types.PROVIDER_GEMINI, app.gemini_client.?.base_url },
        .bedrock => .{ sdk.types.PROVIDER_BEDROCK, app.bedrock_client.?.base_url },
    };
    const unbound = app.unbound() != null;
    var scheme_buffer: [256]u8 = undefined;
    const scheme_text = if (unbound) null else authSchemeText(app.config.auth_scheme, &scheme_buffer) orelse return error.ProviderNotOnAbi;
    return .{
        .provider_kind_code = provider_code,
        .protocol_kind_code = if (app.config.provider_kind == .openai and app.config.openai_protocol == .responses) sdk.types.OPENAI_PROTOCOL_RESPONSES else sdk.types.PROTOCOL_DEFAULT,
        .base_url = base_url,
        .api_key = if (unbound or app.api_key.len == 0) unbound_credential else app.api_key,
        .model = if (unbound or app.activeModel().len == 0) unbound_model else app.activeModel(),
        .auth_scheme = abi_session.AuthScheme.of(scheme_text) catch return error.ProviderNotOnAbi,
        .dialect = if (unbound) null else dialectOf(app.config.dialect),
    };
}

fn authSchemeText(scheme: anytype, buffer: *[256]u8) ??[]const u8 {
    const value = scheme orelse return @as(?[]const u8, null);
    var writer: std.Io.Writer = .fixed(buffer);
    const written = switch (value) {
        .bearer => writer.writeAll("bearer"),
        .api_key_header => |name| writer.print("header:{s}", .{name}),
        .custom_header => |header| writer.print("header:{s}:{s}", .{ header.name, header.value_prefix }),
        .signed_adapter => |name| writer.print("signed:{s}", .{name}),
    };
    written catch return null;
    return writer.buffered();
}

fn dialectOf(declaration: anytype) ?abi_session.Dialect {
    const dialect: abi_session.Dialect = .{
        .route = if (declaration.route) |vendor| @tagName(vendor) else null,
        .model = if (declaration.model) |vendor| @tagName(vendor) else null,
        .request_profile = if (declaration.request_profile) |profile| @tagName(profile) else null,
    };
    if (dialect.route == null and dialect.model == null and dialect.request_profile == null) return null;
    return dialect;
}

pub fn workspaceRoot(app: *app_mod.App) []const u8 {
    const project_dir = app.project_dir_or_empty();
    return if (project_dir.len > 0) project_dir else app.cwdAbs();
}

pub fn resolveSkills(app: *app_mod.App, gpa: std.mem.Allocator, kernel: anytype, workspace_root: []const u8, workspace_home: []const u8) error{OutOfMemory}!*skill_catalog.Catalog {
    const cwd = app.cwdAbs();
    const repo_root = @import("metacodes-base").util.path.findRepoRoot(gpa, cwd) catch try gpa.dupe(u8, cwd);
    defer gpa.free(repo_root);
    return skill_catalog.Catalog.resolve(gpa, kernel.api, kernel.runtime, .{
        .workspace_root = workspace_root,
        .workspace_home = workspace_home,
        .cwd = cwd,
        .repo_root = repo_root,
        .state_root = app.stateRoot(),
        .codex_home = @import("platform").paths.codexHomeEnv() orelse "",
        .additional_dirs = app.additionalDirs(),
        .plugin_sources = if (app.plugin_snapshot) |snapshot| snapshot.skill_sources else &.{},
    }, &app.skill_runtime);
}

pub const RunPolicyParts = struct {
    configured_mcp: bool,
    stall_gate: ?[]const u8 = null,
};

const RunPolicy = struct {
    const Stall = struct { mode: []const u8 };
    const Tier = struct { model: ?[]const u8 = null, effort: ?[]const u8 = null };
    const Tiers = struct { low: Tier, mid: Tier, high: Tier };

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
    model_tiers: ?Tiers = null,
    request_overrides: RequestOverrides,
    host_command: []const u8,

    fn tier(spec: anytype) Tier {
        return .{ .model = spec.model, .effort = if (spec.effort) |effort| @tagName(effort) else null };
    }

    fn tiers(app: *const app_mod.App) ?Tiers {
        const configured = app.activeModelTiers() orelse return null;
        return .{ .low = tier(configured.low), .mid = tier(configured.mid), .high = tier(configured.high) };
    }
};

pub fn runPolicyJson(app: *app_mod.App, gpa: std.mem.Allocator, parts: RunPolicyParts) error{OutOfMemory}![]u8 {
    const rsi_policy: ?[]u8 = if (app.config.rsi) (if (app.config.rsi_policy_path) |path| try std.fs.path.resolve(gpa, &.{ app.cwdAbs(), path }) else null) else null;
    defer if (rsi_policy) |path| gpa.free(path);
    const policy: RunPolicy = .{
        .stall_gate = if (parts.stall_gate) |mode| .{ .mode = mode } else null,
        .progress_updates_observe = app.config.progress_updates_observe,
        .configured_mcp = parts.configured_mcp,
        .harnessmm = app.config.harnessmm,
        .rsi = app.config.rsi,
        .rsi_policy = rsi_policy,
        .model_tiers = RunPolicy.tiers(app),
        .request_overrides = requestOverrides(app),
        .host_command = app.command_name,
    };
    return std.json.Stringify.valueAlloc(gpa, policy, .{ .emit_null_optional_fields = false });
}

pub fn followModelTiers(app: *const app_mod.App, gpa: std.mem.Allocator, session: *abi_session.Session) abi_session.Error!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const held = if (session.run_policy_json.len > 0) session.run_policy_json else "{}";
    var policy = std.json.parseFromSliceLeaky(std.json.Value, arena, held, .{}) catch return error.Refused;
    if (policy != .object) return error.Refused;
    const before = try std.json.Stringify.valueAlloc(arena, policy, .{});
    if (RunPolicy.tiers(app)) |tiers| {
        const text = try std.json.Stringify.valueAlloc(arena, tiers, .{ .emit_null_optional_fields = false });
        try policy.object.put(arena, "model_tiers", std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.Refused);
    } else _ = policy.object.orderedRemove("model_tiers");
    const after = try std.json.Stringify.valueAlloc(arena, policy, .{});
    if (std.mem.eql(u8, before, after)) return;
    try session.setRunPolicy(after);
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

pub fn config(app: *app_mod.App, parts: Parts) abi_session.Config {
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
        .workspace_root = workspaceRoot(app),
        .workspace_home = app.homeDir(),
        .model = parts.route.model,
        .allowed_tools = if (app.config.agent_teams) &team_tools else &host_tools.live,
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
        .team = if (app.config.agent_teams) parts.team else null,
        .run_policy_json = parts.policy_json,
        .reasoning_effort = if (app.config.reasoning_effort) |effort| effort.name() else null,
        .additional_directories = app.additionalDirs(),
        .callback_flags = sdk.types.CALLBACK_FLAGS_ALL,
    };
}
