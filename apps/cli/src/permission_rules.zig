const std = @import("std");
const sdk = @import("agentcore-sdk");
const app_mod = @import("metacodes-runner").app_root;
const permission = @import("metacodes-internal").permission;
const permission_settings = permission.settings;
const PermissionChoice = @import("metacodes-internal").core.protocol.permission_choice.PermissionChoice;
const log = @import("metacodes-base").util.log;

pub const Error = permission_settings.RuleSetError;

pub const Lists = struct {
    allow: []const []const u8 = &.{},
    ask: []const []const u8 = &.{},
    deny: []const []const u8 = &.{},
};

fn offered(request: sdk.protocol.PermissionRequest, choice: sdk.protocol.PermissionChoice) bool {
    return std.mem.indexOfScalar(sdk.protocol.PermissionChoice, request.responses, choice) != null;
}

pub fn response(request: sdk.protocol.PermissionRequest, choice: PermissionChoice) sdk.protocol.PermissionResponse {
    const selected: sdk.protocol.PermissionChoice = switch (choice) {
        .allow_once => .allow_once,
        .deny_once => .deny_once,
        .allow_always => if (offered(request, .allow_tool)) .allow_tool else .allow_once,
        .deny_tool_session => if (offered(request, .deny_tool)) .deny_tool else .deny_once,
    };
    return .{ .permission = selected, .request_id = request.request_id, .policy_generation = request.policy_generation };
}

pub fn rememberAllow(app: *app_mod.App, tool: []const u8) void {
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

pub fn rememberDeny(app: *app_mod.App, tool: []const u8) void {
    app.session_rules.rememberDeny(tool);
}

pub const Rules = struct {
    arena: std.heap.ArenaAllocator,
    set: sdk.types.PermissionRuleSetV1,
    remembered: usize = 0,

    pub fn create(gpa: std.mem.Allocator, lists: Lists) error{OutOfMemory}!*Rules {
        const self = try gpa.create(Rules);
        errdefer gpa.destroy(self);
        self.arena = .init(gpa);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const allow = try views(a, lists.allow);
        const ask = try views(a, lists.ask);
        const deny = try views(a, lists.deny);
        self.set = std.mem.zeroes(sdk.types.PermissionRuleSetV1);
        self.set.struct_size = @sizeOf(sdk.types.PermissionRuleSetV1);
        if (allow.len > 0) {
            self.set.allow = allow.ptr;
            self.set.allow_count = allow.len;
        }
        if (ask.len > 0) {
            self.set.ask = ask.ptr;
            self.set.ask_count = ask.len;
        }
        if (deny.len > 0) {
            self.set.deny = deny.ptr;
            self.set.deny_count = deny.len;
        }
        return self;
    }

    pub fn fromApp(gpa: std.mem.Allocator, app: *app_mod.App) Error!*Rules {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const s = scratch.allocator();
        var allow: Collector = .{};
        var ask: Collector = .{};
        var deny: Collector = .{};
        if (app.settings) |*settings| for (settings.layers) |layer| {
            for (layer.allow) |rule| try allow.add(s, rule.raw);
            for (layer.ask) |rule| try ask.add(s, rule.raw);
            for (layer.deny) |rule| try deny.add(s, rule.raw);
        };
        if (app.rule_set) |*legacy| for (legacy.rules.items) |rule| {
            const qualified = rule.command_prefix != null or rule.path_glob != null;
            switch (rule.decision) {
                .allow => if (!qualified) try allow.add(s, rule.tool),
                .ask => try ask.add(s, rule.tool),
                .deny => try deny.add(s, rule.tool),
            }
        };
        const remembered = remembered: {
            const session_rules = &app.session_rules;
            _ = session_rules.mutex.lock();
            defer _ = session_rules.mutex.unlock();
            for (session_rules.always_allow[0..session_rules.always_allow_count]) |tool| try allow.add(s, try s.dupe(u8, tool));
            for (session_rules.session_deny[0..session_rules.session_deny_count]) |tool| try deny.add(s, try s.dupe(u8, tool));
            break :remembered session_rules.always_allow_count + session_rules.session_deny_count;
        };
        const lists: Lists = .{ .allow = allow.items.items, .ask = ask.items.items, .deny = deny.items.items };
        var compiled = try permission_settings.buildRuleSet(gpa, .{ .allow = lists.allow, .ask = lists.ask, .deny = lists.deny }, .{});
        compiled.deinit();
        const rules = try create(gpa, lists);
        rules.remembered = remembered;
        return rules;
    }

    pub fn rememberedCount(app: *app_mod.App) usize {
        const session_rules = &app.session_rules;
        _ = session_rules.mutex.lock();
        defer _ = session_rules.mutex.unlock();
        return session_rules.always_allow_count + session_rules.session_deny_count;
    }

    pub fn destroy(self: *Rules, gpa: std.mem.Allocator) void {
        self.arena.deinit();
        gpa.destroy(self);
    }
};

const Collector = struct {
    items: std.ArrayList([]const u8) = .empty,

    fn add(self: *Collector, a: std.mem.Allocator, rule: []const u8) error{OutOfMemory}!void {
        for (self.items.items) |existing| if (std.mem.eql(u8, existing, rule)) return;
        try self.items.append(a, rule);
    }
};

fn views(a: std.mem.Allocator, rules: []const []const u8) error{OutOfMemory}![]sdk.types.BytesViewV1 {
    const out = try a.alloc(sdk.types.BytesViewV1, rules.len);
    for (rules, out) |rule, *slot| slot.* = sdk.bytesView(try a.dupe(u8, rule));
    return out;
}
