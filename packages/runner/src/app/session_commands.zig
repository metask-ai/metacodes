const std = @import("std");
const App = @import("../app.zig").App;
const inputs = @import("metacodes-base").app.session_inputs;
const Updates = inputs.Updates;
const commands = @import("metacodes-base").app.session_commands;
const models = @import("metacodes-base").app.session_models;
const PermissionMode = @import("metacodes-base").util.permission_mode.PermissionMode;
const ReasoningEffort = @import("metacodes-base").util.reasoning_effort.ReasoningEffort;

pub fn bind(app: *App) commands.Commands {
    return .{
        .ctx = app,
        .select_model = selectModel,
        .current_mode = currentMode,
        .mode_refusal = modeRefusal,
        .set_mode = setMode,
        .compact = compact,
        .add_directory = addDirectory,
        .set_effort = setEffort,
        .state_root = stateRoot,
    };
}

fn session(ctx: *anyopaque) *App {
    return @ptrCast(@alignCast(ctx));
}

fn selectModel(ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8, source: commands.ModelSource) commands.ModelError!commands.ModelResult {
    const app = session(ctx);
    const resolved = switch (source) {
        .resolved_command => name,
        .command, .message => models.resolveTier(app.activeModelTiers(), name),
    };
    const provider: models.ProviderKind = switch (app.config.provider_kind) {
        .anthropic => .anthropic,
        .openai => .openai,
        .gemini => .gemini,
        .bedrock => .bedrock,
    };
    const candidates = try models.collectCandidates(allocator, provider, app.api_client.catalog.entries.items);
    defer allocator.free(candidates);
    if (!models.canUseInCurrentProvider(provider, candidates, resolved)) return error.ModelUnavailable;

    const changed = !std.mem.eql(u8, resolved, app.activeModel());
    if (!changed and source == .message) {
        app.announceModel();
    } else {
        app.switchModel(resolved) catch |err| return .{ .failed = @errorName(err) };
        if (changed) app.clearReasoningEffort();
        if (source != .message) app.persistLoginSelection();
    }
    return .{ .selected = app.activeModel() };
}

fn currentMode(ctx: *anyopaque) PermissionMode {
    return session(ctx).permMode();
}

fn modeRefusal(ctx: *anyopaque, mode: PermissionMode) ?[]const u8 {
    return session(ctx).permissionModeRefusal(mode);
}

fn setMode(ctx: *anyopaque, mode: PermissionMode) commands.ModeResult {
    const app = session(ctx);
    if (app.permissionModeRefusal(mode)) |reason| return .{ .refused = reason };
    app.setPermMode(mode);
    return .{ .applied = app.permMode() };
}

fn compact(ctx: *anyopaque) commands.CompactResult {
    const app = session(ctx);
    return app.compactWindow(app.manualCompactThreshold());
}

fn addDirectory(ctx: *anyopaque, dir: []const u8) !void {
    try session(ctx).addDirectory(dir);
}

fn setEffort(ctx: *anyopaque, requested: ?ReasoningEffort) !void {
    const app = session(ctx);
    const effort = requested orelse return app.clearReasoningEffort();
    if (app.routeReasoningLevels()) |levels| {
        if (levels.count() == 0) return error.NoReasoningLevels;
        if (!levels.contains(effort)) return error.UnsupportedReasoningLevel;
    }
    try app.setReasoningEffort(effort);
}

fn stateRoot(ctx: *anyopaque) []const u8 {
    return session(ctx).stateRoot();
}

pub fn updates(app: *App) Updates {
    return .{
        .ctx = app,
        .teammate_launch = teammateLaunch,
        .refresh_route = refreshRoute,
        .record_mode = recordMode,
        .cwd = cwd,
        .mcp_dirs = mcpDirs,
        .poll_skills = pollSkills,
    };
}

fn teammateLaunch(ctx: *anyopaque) ?inputs.Launch {
    const app = session(ctx);
    return if (app.config.agent_teams) app.sessionLaunch() else null;
}

fn refreshRoute(ctx: *anyopaque) Updates.Routing {
    const app = session(ctx);
    var failure: ?anyerror = null;
    const changed = app.refreshRouteCredential() catch |err| blk: {
        failure = err;
        break :blk false;
    };
    return .{
        .route = app.sessionRoute(),
        .tiers = app.sessionTiers(),
        .refresh_error = failure,
        .credential_changed = changed,
        .provider_profile = app.config.provider_profile,
    };
}

fn recordMode(ctx: *anyopaque, mode: PermissionMode) void {
    session(ctx).setPermMode(mode);
}

fn cwd(ctx: *anyopaque) []const u8 {
    return session(ctx).cwdAbs();
}

fn mcpDirs(ctx: *anyopaque) ?[]const []const u8 {
    return session(ctx).sessionMcpDirs();
}

fn pollSkills(ctx: *anyopaque, retry: bool) ?Updates.SkillUpdate {
    const app = session(ctx);
    const before = app.currentSkills();
    app.pollSkillChanges();
    if (!retry and app.currentSkills() == before) return null;
    return .{ .skills = app.sessionSkills(), .home = app.homeDir() };
}
