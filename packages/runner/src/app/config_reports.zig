const std = @import("std");
const App = @import("../app.zig").App;
const reports = @import("metacodes-base").app.config_reports;
const permission = @import("metacodes-internal").permission;

pub fn read(app: *const App, arena: std.mem.Allocator, section: reports.Section) error{OutOfMemory}!reports.Report {
    return switch (section) {
        .hooks => .{ .hooks = try hooks(app, arena) },
        .agents => .{ .agents = try agents(app, arena) },
        .skills => .{ .skills = .{ .state_root = app.stateRoot(), .catalog = try catalog(app, arena) } },
    };
}

fn hooks(app: *const App, arena: std.mem.Allocator) !reports.Hooks {
    const diagnostics = if (app.hook_diagnostics) |*diag| diag.items() else &.{};
    const problems = try arena.alloc(reports.Hooks.Problem, diagnostics.len);
    for (problems, diagnostics) |*item, diagnostic| item.* = .{
        .source = diagnostic.source,
        .location = diagnostic.location,
        .message = diagnostic.message,
    };
    var result: reports.Hooks = .{ .event_list = permission.hooks.EVENT_LIST, .groups = null, .problems = problems };
    const set = if (app.hooks) |*set| set else return result;
    var groups: std.ArrayList(reports.Hooks.Group) = .empty;
    for (std.enums.values(permission.hooks.Event)) |event| {
        const entries = set.entries(event);
        if (entries.len == 0) continue;
        var commands: std.ArrayList(reports.Hooks.Command) = .empty;
        for (entries) |entry| {
            const matcher = if (event == .PreToolUse or event == .PostToolUse) entry.matcher else null;
            if (entry.commands.len == 0) try commands.append(arena, .{ .matcher = matcher, .text = null });
            for (entry.commands) |command| {
                const text = switch (command.form) {
                    .exec => |args| try std.mem.join(arena, " ", try std.mem.concat(arena, []const u8, &.{ &.{command.command}, args })),
                    .shell, .unrunnable => command.command,
                };
                try commands.append(arena, .{ .matcher = matcher, .text = text, .timeout_ms = if (command.timeout_ms > 0) command.timeout_ms else null });
            }
        }
        try groups.append(arena, .{ .name = @tagName(event), .commands = commands.items });
    }
    result.groups = groups.items;
    return result;
}

fn agents(app: *const App, arena: std.mem.Allocator) !reports.Agents {
    const failures = try arena.alloc(reports.Agents.Failure, app.agents.load_failures.items.len);
    for (failures, app.agents.load_failures.items) |*item, failure| item.* = .{ .path = failure.path, .reason = failure.reason };
    const entries = try arena.alloc(reports.Agents.Agent, app.agents.len());
    for (entries, app.agents.agents.items) |*item, *agent| {
        const mode = if (agent.permission_mode) |m| @tagName(m) else null;
        item.* = .{
            .name = agent.name,
            .origin = @tagName(agent.origin),
            .description = agent.description,
            .missing_description = @TypeOf(app.agents).missingDescription(agent),
            .tools = agent.tools,
            .disallowed_tools = agent.disallowed_tools,
            .model = agent.model,
            .permission_mode = mode,
            .mode_disabled = if (mode) |m| app.permissionModeRefusal(permission.mode.parse(m)) != null else false,
            .preload_skills = agent.preload_skills,
            .source_path = agent.source_path,
        };
    }
    return .{ .entries = entries, .failures = failures };
}

fn catalog(app: *const App, arena: std.mem.Allocator) !?reports.Skills.Catalog {
    const snapshot = app.skill_runtime.currentSnapshot() orelse return null;
    const skills = try arena.alloc(reports.Skills.Skill, snapshot.skills.len);
    for (skills, snapshot.skills) |*item, record| {
        const definition = record.definition;
        const override = app.skill_runtime.overrideState(record.invocation_name);
        item.* = .{
            .invocation_name = record.invocation_name,
            .source_scope = switch (record.source_scope) {
                .enterprise => .enterprise,
                .personal => .personal,
                .project => .project,
                .plugin => .plugin,
            },
            .disable_model_invocation = definition.disable_model_invocation,
            .user_invocable = definition.user_invocable,
            .override = if (override == .on) null else override.wireName(),
            .description = definition.description,
            .description_source = switch (definition.description_source) {
                .frontmatter => .frontmatter,
                .body_first_line => .body_first_line,
                .missing => .missing,
            },
            .blank_description = definition.warnings.contains(.blank_description),
            .blank_name = definition.warnings.contains(.blank_name),
            .directory = record.live_dir orelse record.source_root,
        };
    }
    const issues = try arena.alloc(reports.Skills.Issue, snapshot.issues.len);
    for (issues, snapshot.issues) |*item, issue| item.* = .{
        .invocation_name = issue.invocation_name,
        .code = @tagName(issue.code),
        .reason = if (issue.reason) |reason| @tagName(reason) else null,
    };
    const skipped = try arena.alloc(reports.Skills.Skipped, snapshot.skipped_sources.len);
    for (skipped, snapshot.skipped_sources) |*item, source| item.* = .{
        .root = source.root,
        .reason = switch (source.reason) {
            .unreadable => .unreadable,
            .scan_limit => .scan_limit,
        },
    };
    return .{ .skills = skills, .issues = issues, .skipped_sources = skipped };
}
