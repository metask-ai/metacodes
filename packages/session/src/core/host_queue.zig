//! Bounded session work. The caller holds the session lock throughout
//! admission, including any idempotency ledger check, and when taking work.
const std = @import("std");

pub fn available(queued: usize, limit: usize, reserved: usize) usize {
    return (limit -| queued) -| reserved;
}

/// Ownership of the item transfers only on success.
pub fn push(comptime T: type, queue: *std.ArrayList(T), allocator: std.mem.Allocator, item: T, limit: usize, reserved: usize) error{ QueueFull, OutOfMemory }!void {
    if (available(queue.items.len, limit, reserved) == 0) return error.QueueFull;
    try queue.append(allocator, item);
}

pub fn pop(comptime T: type, queue: *std.ArrayList(T)) ?T {
    if (queue.items.len == 0) return null;
    return queue.orderedRemove(0);
}

/// The CLI drains commands before starting a message. When reading a single
/// lane, keep the arrival order of that lane and every item left behind.
pub fn popMatching(comptime T: type, queue: *std.ArrayList(T), comptime matches: fn (T) bool) ?T {
    for (queue.items, 0..) |item, i| {
        if (matches(item)) return queue.orderedRemove(i);
    }
    return null;
}

test "reserved slots, native FIFO and CLI command priority share the same bounded admissions" {
    const Item = enum { first_message, first_command, second_message, second_command };
    const Commands = struct {
        fn matches(item: Item) bool {
            return item == .first_command or item == .second_command;
        }
    };
    const a = std.testing.allocator;
    var q: std.ArrayList(Item) = .empty;
    defer q.deinit(a);
    for ([_]Item{ .first_message, .first_command, .second_message, .second_command }) |item| try push(Item, &q, a, item, 5, 1);
    try std.testing.expectError(error.QueueFull, push(Item, &q, a, .first_message, 5, 1));
    try std.testing.expectEqual(Item.first_command, popMatching(Item, &q, Commands.matches).?);
    try std.testing.expectEqual(Item.first_message, pop(Item, &q).?);
    try std.testing.expectEqual(Item.second_command, popMatching(Item, &q, Commands.matches).?);
    try std.testing.expectEqual(Item.second_message, pop(Item, &q).?);
    try std.testing.expect(pop(Item, &q) == null);
}
