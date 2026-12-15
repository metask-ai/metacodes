const std = @import("std");
const App = @import("../app.zig").App;
const permission = @import("metacodes-internal").permission;
const log = @import("metacodes-base").util.log;
const hooks = permission.hooks;

pub const Error = permission.settings.RuleSetError;

const inputs = @import("metacodes-base").app.session_inputs;
pub const Snapshot = inputs.PermissionRules;

pub fn forSession(app: *App) inputs.Permissions {
    return .{ .ctx = app, .snapshot = readSnapshot, .remembered_count = rememberedCount };
}

fn readSnapshot(ctx: *anyopaque, arena: std.mem.Allocator) Error!Snapshot {
    return snapshot(@ptrCast(@alignCast(ctx)), arena);
}

pub fn remember(ctx: *anyopaque, tool: []const u8, choice: @import("metacodes-base").wire_v1.PermissionChoice) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    switch (choice) {
        .allow_always => rememberAllow(app, tool),
        .deny_tool_session => rememberDeny(app, tool),
        .allow_once, .deny_once => {},
    }
}

pub fn snapshot(app: *App, arena: std.mem.Allocator) Error!Snapshot {
    var allow: Collector = .{};
    var ask: Collector = .{};
    var deny: Collector = .{};
    if (app.settings) |*settings| for (settings.layers) |layer| {
        for (layer.allow) |rule| try allow.add(arena, rule.raw);
        for (layer.ask) |rule| try ask.add(arena, rule.raw);
        for (layer.deny) |rule| try deny.add(arena, rule.raw);
    };
    if (app.rule_set) |*legacy| for (legacy.rules.items) |rule| {
        const qualified = rule.command_prefix != null or rule.path_glob != null;
        switch (rule.decision) {
            .allow => if (!qualified) try allow.add(arena, rule.tool),
            .ask => try ask.add(arena, rule.tool),
            .deny => try deny.add(arena, rule.tool),
        }
    };
    const remembered = remembered: {
        const session_rules = &app.session_rules;
        _ = session_rules.mutex.lock();
        defer _ = session_rules.mutex.unlock();
        for (session_rules.always_allow[0..session_rules.always_allow_count]) |tool| try allow.add(arena, try arena.dupe(u8, tool));
        for (session_rules.session_deny[0..session_rules.session_deny_count]) |tool| try deny.add(arena, try arena.dupe(u8, tool));
        break :remembered session_rules.always_allow_count + session_rules.session_deny_count;
    };
    const lists: permission.settings.RuleSetInput = .{ .allow = allow.items.items, .ask = ask.items.items, .deny = deny.items.items };
    var compiled = try permission.settings.buildRuleSet(arena, lists, .{});
    compiled.deinit();
    return .{ .allow = lists.allow, .ask = lists.ask, .deny = lists.deny, .remembered = remembered };
}

fn rememberedCount(ctx: *anyopaque) usize {
    const app: *App = @ptrCast(@alignCast(ctx));
    const session_rules = &app.session_rules;
    _ = session_rules.mutex.lock();
    defer _ = session_rules.mutex.unlock();
    return session_rules.always_allow_count + session_rules.session_deny_count;
}

pub fn rememberAllow(app: *App, tool: []const u8) void {
    app.session_rules.rememberAllow(tool);
    const context = &app.permission_ctx;
    if (context.always_allow != .settings_file or context.match_ctx.home.len == 0) return;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const project: ?[]const u8 = if (context.match_ctx.project_root.len > 0) context.match_ctx.project_root else null;
    _ = permission.settings_writer.addAllowRule(arena.allocator(), project, context.match_ctx.home, tool, &path) catch |err| {
        log.warn("permission", "the allow rule for {s} could not be saved: {s}", .{ tool, @errorName(err) });
    };
}

pub fn rememberDeny(app: *App, tool: []const u8) void {
    app.session_rules.rememberDeny(tool);
}

const Collector = struct {
    items: std.ArrayList([]const u8) = .empty,

    fn add(self: *Collector, a: std.mem.Allocator, rule: []const u8) error{OutOfMemory}!void {
        for (self.items.items) |existing| if (std.mem.eql(u8, existing, rule)) return;
        try self.items.append(a, rule);
    }
};

const Report = @import("metacodes-base").app.session_host.PermissionReport;

fn rawRules(arena: std.mem.Allocator, rules: []const permission.settings.Rule) ![]const []const u8 {
    const values = try arena.alloc([]const u8, rules.len);
    for (values, rules) |*value, rule| value.* = rule.raw;
    return values;
}

pub fn reportPermissions(ctx: *anyopaque, arena: std.mem.Allocator) error{OutOfMemory}!Report {
    const app: *App = @ptrCast(@alignCast(ctx));
    var report: Report = .{};
    if (app.rule_set) |*legacy| {
        const rules = try arena.alloc(Report.Rule, legacy.rules.items.len);
        for (rules, legacy.rules.items) |*item, rule| item.* = .{
            .decision = @tagName(rule.decision),
            .tool = rule.tool,
            .command_prefix = rule.command_prefix,
            .path_glob = rule.path_glob,
        };
        report.rules = rules;
    }
    if (app.settings) |*settings| {
        const layers = try arena.alloc(Report.Layer, settings.layers.len);
        for (layers, settings.layers) |*item, layer| item.* = .{
            .source = @tagName(layer.source),
            .allow = try rawRules(arena, layer.allow),
            .ask = try rawRules(arena, layer.ask),
            .deny = try rawRules(arena, layer.deny),
            .additional_directories = layer.additional_directories,
        };
        report.layers = layers;
        report.bypass_disabled = settings.isBypassDisabled();
        report.auto_disabled = settings.isAutoModeDisabled();
    }
    return report;
}

pub const HookReport = struct {
    pub const event_list = hooks.EVENT_LIST;
    pub const Group = struct {
        name: []const u8,
        tool_event: bool,
        entries: []const hooks.HookEntry,
    };

    groups: ?[std.enums.values(hooks.Event).len]Group,
    problems: []const hooks.Problem,
};

pub fn hookReport(app: *const App) HookReport {
    var report: HookReport = .{
        .groups = null,
        .problems = if (app.hook_diagnostics) |*diag| diag.items() else &.{},
    };
    if (app.hooks) |*set| {
        var groups: [std.enums.values(hooks.Event).len]HookReport.Group = undefined;
        for (std.enums.values(hooks.Event), &groups) |event, *group| {
            group.* = .{
                .name = @tagName(event),
                .tool_event = event == .PreToolUse or event == .PostToolUse,
                .entries = set.entries(event),
            };
        }
        report.groups = groups;
    }
    return report;
}
