//! Bounded work waiting for a session driver. Callers hold their session
//! lock across admissions (including ledger updates) and removals.
const std = @import("std");

pub fn HostQueue(comptime Item: type) type {
    return struct {
        const Self = @This();
        entries: std.ArrayList(Item) = .empty,

        pub fn len(self: *const Self) usize {
            return self.entries.items.len;
        }

        /// The driver can hold slots while it drops the lock to poll for work.
        pub fn available(self: *const Self, limit: usize, reserved: usize) usize {
            return (limit -| self.len()) -| reserved;
        }

        pub fn push(self: *Self, allocator: std.mem.Allocator, item: Item, limit: usize, reserved: usize) error{ QueueFull, OutOfMemory }!void {
            if (self.available(limit, reserved) == 0) return error.QueueFull;
            try self.entries.append(allocator, item);
        }

        pub fn pop(self: *Self) ?Item {
            if (self.len() == 0) return null;
            return self.entries.orderedRemove(0);
        }

        /// Preserve arrival order within a CLI command batch or message lane.
        pub fn popMatching(self: *Self, comptime matches: fn (Item) bool) ?Item {
            for (self.entries.items, 0..) |item, i| {
                if (matches(item)) return self.entries.orderedRemove(i);
            }
            return null;
        }

        /// The caller disposes any payloads still waiting first.
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.entries.deinit(allocator);
        }
    };
}

test "shared host queue counts reserved slots and preserves order in both lanes" {
    const Item = enum { msg1, cmd1, msg2, cmd2 };
    const Pred = struct {
        fn command(item: Item) bool {
            return item == .cmd1 or item == .cmd2;
        }
    };
    var q: HostQueue(Item) = .{};
    defer q.deinit(std.testing.allocator);
    for ([_]Item{ .msg1, .cmd1, .msg2, .cmd2 }) |item| try q.push(std.testing.allocator, item, 5, 1);
    try std.testing.expectError(error.QueueFull, q.push(std.testing.allocator, .msg1, 5, 1));
    try std.testing.expectEqual(Item.cmd1, q.popMatching(Pred.command).?);
    try std.testing.expectEqual(Item.cmd2, q.popMatching(Pred.command).?);
    try std.testing.expectEqual(Item.msg1, q.pop().?);
    try std.testing.expectEqual(Item.msg2, q.pop().?);
    try std.testing.expect(q.pop() == null);
}
