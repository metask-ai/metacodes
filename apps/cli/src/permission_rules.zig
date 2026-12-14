const std = @import("std");
const sdk = @import("agentcore-sdk");
const app_mod = @import("metacodes-runner").app_root;
const policy = app_mod.PermissionPolicy;
pub const response = @import("permission_choice.zig").response;
pub const rememberAllow = policy.rememberAllow;
pub const rememberDeny = policy.rememberDeny;
pub const Error = policy.Error;

pub const Lists = struct {
    allow: []const []const u8 = &.{},
    ask: []const []const u8 = &.{},
    deny: []const []const u8 = &.{},
};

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
        const snapshot = try policy.snapshot(app, scratch.allocator());
        const rules = try create(gpa, .{ .allow = snapshot.allow, .ask = snapshot.ask, .deny = snapshot.deny });
        rules.remembered = snapshot.remembered;
        return rules;
    }

    pub const rememberedCount = policy.rememberedCount;

    pub fn destroy(self: *Rules, gpa: std.mem.Allocator) void {
        self.arena.deinit();
        gpa.destroy(self);
    }
};

fn views(a: std.mem.Allocator, rules: []const []const u8) error{OutOfMemory}![]sdk.types.BytesViewV1 {
    const out = try a.alloc(sdk.types.BytesViewV1, rules.len);
    for (rules, out) |rule, *slot| slot.* = sdk.bytesView(try a.dupe(u8, rule));
    return out;
}
