const std = @import("std");
const sdk = @import("agentcore-sdk");
const app_mod = @import("metacodes-runner").app_root;
const permission_settings = @import("metacodes-internal").permission.settings;

pub const Error = permission_settings.RuleSetError;

pub const Lists = struct {
    allow: []const []const u8 = &.{},
    ask: []const []const u8 = &.{},
    deny: []const []const u8 = &.{},
};

pub const Rules = struct {
    arena: std.heap.ArenaAllocator,
    set: sdk.types.PermissionRuleSetV1,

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

    pub fn fromApp(gpa: std.mem.Allocator, app: *const app_mod.App) Error!*Rules {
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
        const lists: Lists = .{ .allow = allow.items.items, .ask = ask.items.items, .deny = deny.items.items };
        var compiled = try permission_settings.buildRuleSet(gpa, .{ .allow = lists.allow, .ask = lists.ask, .deny = lists.deny }, .{});
        compiled.deinit();
        return create(gpa, lists);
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
