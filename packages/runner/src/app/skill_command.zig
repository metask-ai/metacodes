const std = @import("std");
const App = @import("../app.zig").App;
const adapter = @import("metacodes-internal").skills.cli_adapter;
const commands = @import("metacodes-base").app.skill_commands;

pub fn bind(app: *App) commands.Session {
    return .{
        .ctx = app,
        .teamwork_enabled = teamworkEnabled,
        .completions = completions,
        .catalog = catalog,
        .save = save,
        .parse = parse,
        .status = status,
        .dispatch = dispatch,
        .clear = clear,
    };
}

fn session(ctx: *anyopaque) *App {
    return @ptrCast(@alignCast(ctx));
}

fn teamworkEnabled(ctx: *anyopaque) bool {
    return session(ctx).config.preview.features().teamwork;
}

fn completions(ctx: *anyopaque, arena: std.mem.Allocator) error{OutOfMemory}!commands.Completions {
    const app = session(ctx);
    const skills = app.currentSkills().skills.items;
    const rows = try arena.alloc(commands.Completion, skills.len);
    for (skills, rows) |skill, *row| {
        const visible = skill.user_invocable and app.skill_runtime.overrideState(skill.name).userInvocable();
        row.* = .{
            .name = skill.name,
            .description = skill.description,
            .argument_hint = skill.argument_hint,
            .takes_arguments = skill.arguments.len != 0,
            .user_invocable = visible,
        };
        if (visible) {
            if (app.skill_runtime.findRecord(skill.name)) |record| row.scope = record.source_scope;
        }
    }
    return .{
        .skills = rows,
        .show_models = app.hasAccountKeyList(),
        .show_teamwork = teamworkEnabled(ctx),
    };
}

fn catalog(ctx: *anyopaque, arena: std.mem.Allocator) error{OutOfMemory}!?commands.Catalog {
    const app = session(ctx);
    const snapshot = app.skill_runtime.currentSnapshot() orelse return null;
    const skills = try arena.alloc(commands.Skill, snapshot.skills.len);
    const states = try arena.alloc(@import("metacodes-base").app.session_inputs.Skills.Visibility, snapshot.skills.len);
    for (snapshot.skills, skills, states) |record, *skill, *state| {
        skill.* = .{
            .name = record.invocation_name,
            .description = record.definition.description,
            .when_to_use = record.definition.when_to_use,
            .scope = record.source_scope,
            .author_locked = record.definition.disable_model_invocation,
        };
        state.* = switch (app.skill_overrides.stateOf(record.invocation_name)) {
            .on => .on,
            .name_only => .name_only,
            .user_invocable_only => .user_invocable_only,
            .off => .off,
        };
    }
    return .{ .skills = skills, .states = states, .issue_count = snapshot.issues.len };
}

fn save(ctx: *anyopaque, arena: std.mem.Allocator, changes: []const commands.Change) commands.SaveError!void {
    const native = try arena.alloc(@import("metacodes-internal").skills.overrides.Change, changes.len);
    for (changes, native) |change, *item| item.* = .{
        .name = change.name,
        .state = switch (change.state) {
            .on => .on,
            .name_only => .name_only,
            .user_invocable_only => .user_invocable_only,
            .off => .off,
        },
    };
    try session(ctx).applySkillOverrides(native);
}

fn clear(ctx: *anyopaque) void {
    session(ctx).clearActiveSkill();
}

fn parse(line: []const u8) ?commands.Command {
    if (line.len < 2 or line[0] != '/') return null;
    const rest = line[1..];
    return switch (adapter.parseSlashSyntax(rest)) {
        .command => |name| .{ .name = name, .rest = rest },
        .not_a_command => null,
    };
}

fn status(ctx: *anyopaque, command: commands.Command) commands.Status {
    const app = session(ctx);
    const runtime = &app.skill_runtime;
    const exists = runtime.findRecord(command.name) != null;
    if (!exists and runtime.findIssue(command.name) == null) return .unknown;
    if (!runtime.overrideState(command.name).userInvocable()) return .disabled;
    return if (exists) .ready else .unavailable;
}

fn dispatch(ctx: *anyopaque, command: commands.Command, arena: *std.heap.ArenaAllocator, in_catalog: bool) anyerror!commands.Action {
    const app = session(ctx);
    if (in_catalog and app.skill_runtime.overrideState(command.name).userInvocable()) {
        const raw = std.mem.trim(u8, command.rest[command.name.len..], " \t");
        const values = adapter.parseSlashValues(arena.allocator(), raw) catch |err| return .{ .invalid_arguments = err };
        return .{ .catalog = if (values.len == 0) null else try std.json.Stringify.valueAlloc(arena.allocator(), .{ .values = values }, .{}) };
    }
    return switch (try adapter.handleSlash(app, arena.child_allocator, command.rest)) {
        .handled => .handled,
        .disabled => .disabled,
        .unknown_command => .unknown,
        .run => .missing_from_catalog,
        .not_a_command => unreachable,
    };
}
