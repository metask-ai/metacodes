const std = @import("std");
const cc = @import("cc");

const Recorder = struct {
    pending: *cc.repl_run_inputs.Pending,
    received: [8]u64 = undefined,
    len: usize = 0,
    reject: ?u64 = null,
    adopt: ?u64 = null,
    shown: [8]u64 = undefined,
    shown_len: usize = 0,

    fn sink(self: *Recorder) cc.repl_run_inputs.Sink {
        return .{ .ctx = self, .submit = submit };
    }

    fn observe(self: *Recorder) cc.repl_run_inputs.Observer {
        return .{ .ctx = self, .show = show };
    }

    fn show(ctx: *anyopaque, id: u64, text: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        std.debug.assert(text.len > 0);
        self.shown[self.shown_len] = id;
        self.shown_len += 1;
    }

    fn submit(ctx: *anyopaque, id: u64, text: []const u8) !u32 {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.received[self.len] = id;
        self.len += 1;
        if (self.reject == id) return error.Refused;
        if (self.adopt == id) self.pending.adopted(id);
        try self.pending.submitQueued(self.sink());
        try std.testing.expect(text.len > 0);
        return @intCast(self.len);
    }
};

test "L2 abi_session REPL run inputs: a command stays ahead of later text across a cancelled Run" {
    const a = std.testing.allocator;
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    try std.testing.expect(queue.push(" \t\n"));
    try std.testing.expect(queue.push("first"));
    try std.testing.expect(queue.push("/compact"));
    try std.testing.expect(queue.push("last"));
    var pending = cc.repl_run_inputs.Pending.init(a, &queue, 1);
    defer pending.deinit();
    var recorder: Recorder = .{ .pending = &pending };
    try pending.submitQueued(recorder.sink());
    try std.testing.expectEqual(@as(usize, 1), recorder.len);
    try pending.finish(0);
    for ([_][]const u8{ "first", "/compact", "last" }) |expected| {
        const text = queue.popFront() orelse return error.MissingInput;
        defer a.free(text);
        try std.testing.expectEqualStrings(expected, text);
    }
    try std.testing.expectEqual(@as(usize, 0), queue.len());
}

test "L2 abi_session REPL run inputs: an admitted but unadopted input survives a later admission refusal" {
    const a = std.testing.allocator;
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    for ([_][]const u8{ "one", "two", "three", "four" }) |text| try std.testing.expect(queue.push(text));
    var pending = cc.repl_run_inputs.Pending.init(a, &queue, 1);
    defer pending.deinit();
    var recorder: Recorder = .{ .pending = &pending, .adopt = 1, .reject = 3 };
    try std.testing.expectError(error.Refused, pending.submitQueued(recorder.sink()));
    try pending.submitQueued(recorder.sink());
    try std.testing.expectEqual(@as(usize, 3), recorder.len);
    try pending.finish(1);
    for ([_][]const u8{ "two", "three", "four" }) |expected| {
        const text = queue.popFront() orelse return error.MissingInput;
        defer a.free(text);
        try std.testing.expectEqualStrings(expected, text);
    }
    try std.testing.expectEqual(@as(usize, 0), queue.len());
}

test "L2 abi_session REPL run inputs: adoption during the callback preserves its borrowed text and never resubmits it" {
    const a = std.testing.allocator;
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    try std.testing.expect(queue.push("text borrowed by submit"));
    var pending = cc.repl_run_inputs.Pending.init(a, &queue, 17);
    defer pending.deinit();
    var recorder: Recorder = .{ .pending = &pending, .adopt = 17 };
    pending.observer = recorder.observe();
    try pending.submitQueued(recorder.sink());
    try pending.finish(1);
    try pending.submitQueued(recorder.sink());
    try std.testing.expectEqual(@as(usize, 1), recorder.len);
    try std.testing.expectEqual(@as(u64, 17), recorder.received[0]);
    try std.testing.expectEqualSlices(u64, &.{17}, recorder.shown[0..recorder.shown_len]);
    try std.testing.expectEqual(@as(usize, 0), queue.len());
}

test "L2 abi_session REPL run inputs: result counts prevent replay when an adoption event was missed" {
    const a = std.testing.allocator;
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    try std.testing.expect(queue.push("adopted without a delivered event"));
    try std.testing.expect(queue.push("accepted but not adopted"));
    var pending = cc.repl_run_inputs.Pending.init(a, &queue, 1);
    defer pending.deinit();
    var recorder: Recorder = .{ .pending = &pending };
    pending.observer = recorder.observe();
    try pending.submitQueued(recorder.sink());
    try pending.finish(1);
    try pending.finish(1);
    try std.testing.expectEqualSlices(u64, &.{1}, recorder.shown[0..recorder.shown_len]);
    const restored = queue.popFront() orelse return error.MissingInput;
    defer a.free(restored);
    try std.testing.expectEqualStrings("accepted but not adopted", restored);
    try std.testing.expectEqual(@as(usize, 0), queue.len());
}

test "L2 abi_session REPL run inputs: Esc during submission keeps the draft for the next run" {
    const a = std.testing.allocator;
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    try std.testing.expect(queue.push("first"));
    var pending = cc.repl_run_inputs.Pending.init(a, &queue, 1);
    defer pending.deinit();
    const Interrupt = struct {
        queue: *cc.repl_msg_queue.MsgQueue,
        aborted: std.atomic.Value(bool) = .init(false),

        fn submit(ctx: *anyopaque, _: u64, text: []const u8) !u32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try std.testing.expectEqualStrings("first", text);
            self.aborted.store(true, .release);
            try std.testing.expect(self.queue.push("draft"));
            return 1;
        }
    };
    var interrupt: Interrupt = .{ .queue = &queue };
    try pending.submitQueued(.{ .ctx = &interrupt, .submit = Interrupt.submit, .abort_requested = &interrupt.aborted });
    try std.testing.expectEqual(@as(usize, 1), queue.len());
    try pending.finish(1);
    const draft = queue.popFront() orelse return error.MissingInput;
    defer a.free(draft);
    try std.testing.expectEqualStrings("draft", draft);
    try std.testing.expectEqual(@as(usize, 0), queue.len());
}
