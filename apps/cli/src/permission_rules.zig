const std = @import("std");
const sdk = @import("agentcore-sdk");
pub const response = @import("permission_choice.zig").response;

pub const Snapshot = struct {
    allow: []const []const u8 = &.{},
    ask: []const []const u8 = &.{},
    deny: []const []const u8 = &.{},
    remembered: usize = 0,
};

pub const Rules = struct {
    arena: std.heap.ArenaAllocator,
    set: sdk.types.PermissionRuleSetV1,
    remembered: usize,

    pub fn create(gpa: std.mem.Allocator, snapshot: Snapshot) error{OutOfMemory}!*Rules {
        const self = try gpa.create(Rules);
        errdefer gpa.destroy(self);
        self.remembered = snapshot.remembered;
        self.arena = .init(gpa);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const allow = try views(a, snapshot.allow);
        const ask = try views(a, snapshot.ask);
        const deny = try views(a, snapshot.deny);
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
