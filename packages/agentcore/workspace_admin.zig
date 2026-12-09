const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const host_path = @import("host_path.zig");
const platform = @import("platform");
const overrides_mod = @import("metacodes-coding").skills.overrides;
const agent_set = @import("metacodes-coding").agents.set;
const agent_def = @import("metacodes-coding").agents.def;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;

const ChangeRequest = struct {
    name: []const u8,
    state: []const u8,
};

const OverridesRequest = struct {
    workspace_root: []const u8,
    changes: []const ChangeRequest = &.{},
    names: []const []const u8 = &.{},
};

const AgentsRequest = struct {
    workspace_root: ?[]const u8 = null,
};

pub fn setSkillOverrides(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var request = try provider.parse(OverridesRequest, arena, request_json, failure);
    request.workspace_root = try host_path.fromJson(arena, failure, "workspace_root", request.workspace_root);
    if (request.workspace_root.len == 0 or !std.fs.path.isAbsolute(request.workspace_root))
        return provider.invalid(failure, "invalid_workspace_root", &.{.{ .key = "workspace_root", .value = request.workspace_root }});
    var changes: std.ArrayList(overrides_mod.Change) = .empty;
    for (request.changes) |change| {
        if (change.name.len == 0) return provider.invalid(failure, "invalid_name", &.{.{ .key = "name", .value = change.name }});
        const state = overrides_mod.State.parse(change.state) orelse
            return provider.invalid(failure, "invalid_state", &.{ .{ .key = "name", .value = change.name }, .{ .key = "state", .value = change.state } });
        try provider.append(overrides_mod.Change, arena, &changes, .{ .name = change.name, .state = state }, failure);
    }

    var overrides = overrides_mod.Overrides.init(allocator);
    defer overrides.deinit();
    overrides.load(platform.paths.homeDir() orelse "", request.workspace_root) catch return auth.outOfMemory(failure);
    overrides.commit(changes.items) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.MalformedSettings => provider.reject(failure, wire.STATUS_INVALID_STATE, "the settings file is not a JSON object with a skillOverrides object", "settings_invalid", &.{.{ .key = "path", .value = overrides.local_path }}),
        else => provider.reject(failure, wire.STATUS_CORE_ERROR, "the settings file was not written", "write_failed", &.{ .{ .key = "path", .value = overrides.local_path }, .{ .key = "cause", .value = @errorName(err) } }),
    };

    var names: std.ArrayList([]const u8) = .empty;
    for (request.changes) |change| try provider.append([]const u8, arena, &names, change.name, failure);
    for (request.names) |name| try provider.append([]const u8, arena, &names, name, failure);
    var out = Writer.init();
    defer out.deinit();
    writeOverrides(&out, &overrides, names.items) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeOverrides(out: *Writer, overrides: *overrides_mod.Overrides, names: []const []const u8) !void {
    try out.raw("{\"settings_path\":");
    try out.optionalString(overrides.local_path);
    try out.raw(",\"states\":[");
    for (names, 0..) |name, index| {
        if (index > 0) try out.raw(",");
        const state = overrides.stateOf(name);
        try out.raw("{\"name\":");
        try out.string(name);
        try out.raw(",\"state\":");
        try out.string(state.wireName());
        try out.raw(",\"model_invocable\":");
        try out.boolean(state.modelInvocable());
        try out.raw(",\"user_invocable\":");
        try out.boolean(state.userInvocable());
        try out.raw("}");
    }
    try out.raw("]}");
}

pub fn listAgents(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var request = try provider.parse(AgentsRequest, arena, request_json, failure);
    request.workspace_root = try host_path.optionalFromJson(arena, failure, "workspace_root", request.workspace_root);
    const root = try auth.resolvedRoot(failure);
    var set = agent_set.AgentSet.init(allocator);
    defer set.deinit();
    set.loadFromStandardPathsWithPluginSources(request.workspace_root orelse "", &.{}, root, null) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        else => provider.reject(failure, wire.STATUS_CORE_ERROR, "the agent definitions cannot be read", "agents_unreadable", &.{.{ .key = "cause", .value = @errorName(err) }}),
    };
    var out = Writer.init();
    defer out.deinit();
    writeAgents(&out, &set) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeStrings(out: *Writer, values: []const []const u8) !void {
    try out.raw("[");
    for (values, 0..) |value, index| {
        if (index > 0) try out.raw(",");
        try out.string(value);
    }
    try out.raw("]");
}

fn writeAgents(out: *Writer, set: *const agent_set.AgentSet) !void {
    try out.raw("{\"agents\":[");
    for (set.agents.items, 0..) |*agent, index| {
        if (index > 0) try out.raw(",");
        try writeAgent(out, agent);
    }
    try out.raw("],\"load_failures\":[");
    for (set.load_failures.items, 0..) |failure, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{\"path\":");
        try out.string(failure.path);
        try out.raw(",\"reason\":");
        try out.string(failure.reason);
        try out.raw("}");
    }
    try out.raw("]}");
}

fn writeAgent(out: *Writer, agent: *const agent_def.AgentDef) !void {
    try out.raw("{\"name\":");
    try out.string(agent.name);
    try out.raw(",\"description\":");
    try out.string(agent.description);
    try out.raw(",\"origin\":");
    try out.string(@tagName(agent.origin));
    try out.raw(",\"source_path\":");
    try out.optionalString(if (agent.source_path.len == 0) null else agent.source_path);
    try out.raw(",\"model\":");
    try out.optionalString(if (agent.model.len == 0) null else agent.model);
    try out.raw(",\"effort\":");
    try out.optionalString(if (agent.effort) |effort| @tagName(effort) else null);
    try out.raw(",\"permission_mode\":");
    try out.optionalString(if (agent.permission_mode) |mode| @tagName(mode) else null);
    try out.raw(",\"tools\":");
    try writeStrings(out, agent.tools);
    try out.raw(",\"disallowed_tools\":");
    try writeStrings(out, agent.disallowed_tools);
    try out.raw(",\"background\":");
    try out.boolean(agent.background);
    try out.raw(",\"color\":");
    try out.string(@tagName(agent.color));
    try out.raw(",\"missing_description\":");
    try out.boolean(agent_set.AgentSet.missingDescription(agent));
    try out.raw("}");
}
