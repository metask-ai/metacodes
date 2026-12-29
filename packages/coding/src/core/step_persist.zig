const std = @import("std");
const Conversation = @import("metacodes-kernel").conversation.Conversation;

pub const Hook = struct {
    ctx: *anyopaque,
    flushFn: *const fn (ctx: *anyopaque, conversation: *const Conversation) void,
};

threadlocal var active: ?Hook = null;

pub const Scope = struct {
    previous: ?Hook,

    pub fn enter(hook: Hook) Scope {
        const previous = active;
        active = hook;
        return .{ .previous = previous };
    }

    pub fn suppress() Scope {
        const previous = active;
        active = null;
        return .{ .previous = previous };
    }

    pub fn exit(self: Scope) void {
        active = self.previous;
    }
};

pub fn flush(conversation: *const Conversation) void {
    if (active) |hook| hook.flushFn(hook.ctx, conversation);
}

test "Scope enters, nests suppression, and restores prior hook" {
    const a = std.testing.allocator;
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "hello");

    const Counter = struct {
        calls: usize = 0,
        last_len: usize = 0,

        fn onFlush(raw: *anyopaque, conversation: *const Conversation) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            self.last_len = conversation.len();
        }
    };

    var counter = Counter{};
    flush(&conv);
    try std.testing.expectEqual(@as(usize, 0), counter.calls);

    {
        const outer = Scope.enter(.{ .ctx = @ptrCast(&counter), .flushFn = Counter.onFlush });
        defer outer.exit();
        flush(&conv);
        try std.testing.expectEqual(@as(usize, 1), counter.calls);
        try std.testing.expectEqual(@as(usize, 1), counter.last_len);

        {
            const suppressed = Scope.suppress();
            defer suppressed.exit();
            flush(&conv);
            try std.testing.expectEqual(@as(usize, 1), counter.calls);
        }

        try conv.appendText(.assistant, "world");
        flush(&conv);
        try std.testing.expectEqual(@as(usize, 2), counter.calls);
        try std.testing.expectEqual(@as(usize, 2), counter.last_len);
    }

    flush(&conv);
    try std.testing.expectEqual(@as(usize, 2), counter.calls);
}
