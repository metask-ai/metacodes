const std = @import("std");
const cc = @import("cc");
const sdk = @import("agentcore-sdk");
const abi = @import("agentcore-abi");
const harness = @import("harness");
const state_root = @import("metacodes-base").util.state_root;
const native_goal = @import("metacodes-internal").core.goal;
const commands = cc.repl_loop.goal_commands;
const wire = sdk.types;
const a = std.testing.allocator;

const answer = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    probe: ?*commands.Client = null,
    notices: usize = 0,
    mutation_busy: bool = false,
    read_busy: bool = false,

    fn init(self: *Fixture) !void {
        state_root.resetForTest();
        abi.runtime_settings.resetForTest();
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = std.heap.ArenaAllocator.init(a),
            .root = undefined,
            .api = undefined,
            .runtime = undefined,
        };
        errdefer self.tmp.cleanup();
        errdefer self.arena.deinit();
        const scratch = self.arena.allocator();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try scratch.dupe(u8, root_buf[0..try self.tmp.dir.realPath(std.testing.io, &root_buf)]);
        self.api = try sdk.Api.discover();
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(try std.fs.path.join(scratch, &.{ self.root, "state" }));
        var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
        runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        runtime_config.settings = &settings;
        const tools = [_]wire.BytesViewV1{sdk.bytesView("PushNotification")};
        runtime_config.builtin_tools = &tools;
        runtime_config.builtin_tool_count = tools.len;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        var runtime: ?*wire.RuntimeHandle = null;
        try std.testing.expectEqual(wire.STATUS_OK, self.api.runtime().create()(&runtime_config, null, &runtime, &diagnostic));
        self.runtime = runtime.?;
    }

    fn deinit(self: *Fixture) void {
        std.debug.assert(cc.abi_session.retryDeferredCloses());
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        std.debug.assert(self.api.runtime().destroy()(self.runtime, &diagnostic) == wire.STATUS_OK);
        self.api.bufferRelease()(&diagnostic);
        self.arena.deinit();
        self.tmp.cleanup();
        abi.runtime_settings.resetForTest();
        state_root.resetForTest();
    }

    fn config(self: *Fixture, server: *harness.MockServer, saved: bool) !cc.abi_session.Config {
        return .{
            .provider_kind_code = wire.PROVIDER_ANTHROPIC,
            .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
            .api_key = "test-key",
            .base_url = try server.urlOwned(self.arena.allocator()),
            .workspace_root = self.root,
            .workspace_home = self.root,
            .model = "test-model",
            .allowed_tools = &.{"PushNotification"},
            .new_session_id = if (saved) "" else "00112233445566778899aabb",
            .saved_session_id = if (saved) "00112233445566778899aabb" else "",
            .reload_hooks = false,
            .callback_flags = wire.CALLBACK_FLAGS_ALL,
        };
    }

    fn open(self: *Fixture, server: *harness.MockServer, saved: bool) !cc.repl_foreground.Frontend {
        return cc.repl_foreground.Frontend.open(a, self.api, self.runtime, try self.config(server, saved), .{ .ctx = self, .send = notice });
    }

    fn notice(ctx: *anyopaque, _: []const u8) void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.notices += 1;
        const probe = self.probe orelse return;
        probe.apply(.pause) catch |err| {
            self.mutation_busy = err == error.Busy and probe.last_status == wire.STATUS_BUSY;
        };
        if (probe.read(a)) |snapshot| {
            var owned = snapshot;
            owned.deinit();
        } else |err| {
            self.read_busy = err == error.Busy and probe.last_status == wire.STATUS_BUSY;
        }
    }
};

fn runOptions() wire.RunOptionsV1 {
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 4;
    return options;
}

fn nativeApply(state: *native_goal.State, command: commands.Command) !void {
    switch (command) {
        .view => {},
        .set => |text| try state.setNew(text, null),
        .edit => |text| try state.editObjective(text),
        .budget => |value| try state.setBudget(value),
        .pause => try state.apply(.pause),
        .resume_goal => try state.apply(.activate),
        .complete => try state.apply(.complete),
        .blocked => try state.apply(.block),
        .clear => state.clearInMemory(),
        .help, .invalid, .run, .stop => return error.InvalidCommand,
    }
}

fn expectEquivalent(state: *native_goal.State, client: *commands.Client) !void {
    var snapshot = try client.read(a);
    defer snapshot.deinit();
    const expected = state.current orelse {
        try std.testing.expect(snapshot.goal == null);
        return;
    };
    const actual = snapshot.goal orelse return error.MissingGoal;
    try std.testing.expectEqualStrings(expected.objective, actual.objective);
    try std.testing.expectEqualStrings(@tagName(expected.status), @tagName(actual.status));
    try std.testing.expectEqual(expected.token_budget, actual.token_budget);
    try std.testing.expectEqual(expected.tokens_used, actual.tokens_used);
}

fn expectUserInput(message: cc.repl_transcript.Message, expected: []const u8) !void {
    try std.testing.expect(message.role == .user and message.origin == .participant);
    var inputs: usize = 0;
    for (message.blocks) |block| {
        if (block == .text and std.mem.eql(u8, expected, block.text.text)) inputs += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), inputs);
}

test "L2 REPL goal commands: mutations and refusals preserve the native goal state without model input" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var frontend = try fixture.open(server, false);
    defer frontend.close() catch unreachable;
    var client: commands.Client = .{ .session = frontend.session() };
    var state = native_goal.State.init(a);
    defer state.deinit();
    try expectEquivalent(&state, &client);
    const steps = [_]struct { text: []const u8, expected_error: ?anyerror = null }{
        .{ .text = "pause", .expected_error = error.NoGoal },
        .{ .text = " set ship <it> & say so " },
        .{ .text = "budget 25" },
        .{ .text = "edit 完成这个目标" },
        .{ .text = "pause" },
        .{ .text = "resume" },
        .{ .text = "complete" },
        .{ .text = "blocked", .expected_error = error.GoalComplete },
        .{ .text = "budget 0", .expected_error = error.InvalidBudget },
        .{ .text = "resume" },
        .{ .text = "budget none" },
        .{ .text = "clear" },
        .{ .text = "edit absent", .expected_error = error.NoGoal },
        .{ .text = "budget invalid", .expected_error = error.InvalidCommand },
    };
    for (steps) |step| {
        const command = commands.parse(step.text);
        if (step.expected_error) |expected| {
            try std.testing.expectError(expected, nativeApply(&state, command));
            const abi_error: commands.Error = switch (expected) {
                error.InvalidBudget => error.InvalidBudget,
                error.InvalidCommand => error.InvalidCommand,
                else => error.Refused,
            };
            try std.testing.expectError(abi_error, client.apply(command));
            if (abi_error == error.Refused) {
                try std.testing.expectEqual(wire.STATUS_GOAL_CONFLICT, client.last_status);
                try std.testing.expect(client.lastRefusal().len > 0);
            }
        } else {
            try nativeApply(&state, command);
            try client.apply(command);
        }
        try expectEquivalent(&state, &client);
        try std.testing.expectEqual(@as(usize, 0), server.requestCount());
        try std.testing.expectEqual(@as(u64, 0), frontend.session().message_count);
    }
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    const result = try frontend.run(.{ .text = &.{"start now"} }, runOptions(), &queue, .{});
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    var transcript = try cc.repl_transcript.Snapshot.read(a, fixture.api, fixture.runtime, fixture.root, frontend.session().session_id, 1);
    defer transcript.deinit();
    try std.testing.expectEqual(@as(usize, 2), transcript.messages.len);
    try expectUserInput(transcript.messages[0], "start now");
    try std.testing.expect(transcript.messages[1].role == .assistant);
}

test "L2 REPL goal commands: usage and goal identity survive commands and snapshots own their text" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var frontend = try fixture.open(server, false);
    defer frontend.close() catch unreachable;
    var client: commands.Client = .{ .session = frontend.session() };
    try client.apply(commands.parse("set ship it"));
    try client.apply(commands.parse("budget 10"));
    var before = try client.read(a);
    defer before.deinit();
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    const result = try frontend.run(.{ .text = &.{"do the work"} }, runOptions(), &queue, .{});
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    var charged = try client.read(a);
    defer charged.deinit();
    try std.testing.expectEqualStrings(before.goal.?.id, charged.goal.?.id);
    try std.testing.expectEqual(@as(u64, 10), charged.goal.?.tokens_used);
    try std.testing.expectEqual(sdk.protocol.GoalStatus.budget_limited, charged.goal.?.status);
    try std.testing.expectError(error.InvalidBudget, client.apply(commands.parse("budget 0")));
    try std.testing.expectError(error.Refused, client.apply(commands.parse("resume")));
    try std.testing.expectEqual(wire.STATUS_GOAL_CONFLICT, client.last_status);
    try std.testing.expect(client.lastRefusal().len > 0);
    try client.apply(commands.parse("budget none"));
    try client.apply(commands.parse("resume"));
    try client.apply(commands.parse("edit final objective"));
    var saved = try client.read(a);
    defer saved.deinit();
    try std.testing.expectEqualStrings(before.goal.?.id, saved.goal.?.id);
    try std.testing.expectEqualStrings("ship it", before.goal.?.objective);
    try std.testing.expectEqualStrings("final objective", saved.goal.?.objective);
    try std.testing.expectEqual(@as(u64, 10), saved.goal.?.tokens_used);
    try std.testing.expect(saved.goal.?.token_budget == null);
    try std.testing.expectEqual(sdk.protocol.GoalStatus.active, saved.goal.?.status);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    var transcript = try cc.repl_transcript.Snapshot.read(a, fixture.api, fixture.runtime, fixture.root, frontend.session().session_id, 1);
    defer transcript.deinit();
    try std.testing.expectEqual(@as(usize, 2), transcript.messages.len);
    try expectUserInput(transcript.messages[0], "do the work");
    try std.testing.expect(transcript.messages[1].role == .assistant);
    try client.apply(.clear);
    try frontend.close();
    try std.testing.expectEqualStrings("final objective", saved.goal.?.objective);
}

test "L2 REPL goal commands: callback mutations and reads stay BUSY without consuming the notification" {
    const notification = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"tool1\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{\"input_tokens\":2,\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"notify\",\"name\":\"PushNotification\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"message\\\":\\\"goal probe\\\"}\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{ notification, answer }, 0);
    defer server.stop();
    var frontend = try fixture.open(server, false);
    defer frontend.close() catch unreachable;
    var client: commands.Client = .{ .session = frontend.session() };
    try client.apply(commands.parse("set preserve my goal"));
    fixture.probe = &client;
    defer fixture.probe = null;
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    const result = try frontend.run(.{ .text = &.{"notify me"} }, runOptions(), &queue, .{});
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    try std.testing.expectEqual(@as(usize, 1), fixture.notices);
    try std.testing.expect(fixture.mutation_busy);
    try std.testing.expect(fixture.read_busy);
    var snapshot = try client.read(a);
    defer snapshot.deinit();
    try std.testing.expectEqual(sdk.protocol.GoalStatus.active, snapshot.goal.?.status);
    try std.testing.expectEqualStrings("preserve my goal", snapshot.goal.?.objective);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
}

test "L2 REPL goal resume regression: saved Session continuation retains the goal and its billed usage" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{ answer, answer }, 0);
    defer server.stop();
    var frontend = try fixture.open(server, false);
    defer frontend.close() catch unreachable;
    var client: commands.Client = .{ .session = frontend.session() };
    try client.apply(commands.parse("set ship it"));
    try client.apply(commands.parse("budget 10"));
    var before = try client.read(a);
    defer before.deinit();
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    const result = try frontend.run(.{ .text = &.{"do the work"} }, runOptions(), &queue, .{});
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    var charged = try client.read(a);
    defer charged.deinit();
    try std.testing.expectEqual(@as(u64, 10), charged.goal.?.tokens_used);
    try std.testing.expectEqual(sdk.protocol.GoalStatus.budget_limited, charged.goal.?.status);
    try client.apply(commands.parse("budget none"));
    try client.apply(commands.parse("resume"));
    try client.apply(commands.parse("edit final objective"));
    try frontend.close();
    var restored = try fixture.open(server, true);
    defer restored.close() catch unreachable;
    client = .{ .session = restored.session() };
    var saved = try client.read(a);
    defer saved.deinit();
    const goal = saved.goal orelse return error.MissingGoal;
    try std.testing.expectEqualStrings(before.goal.?.id, goal.id);
    try std.testing.expectEqualStrings("final objective", goal.objective);
    try std.testing.expectEqual(@as(u64, 10), goal.tokens_used);
    try std.testing.expect(goal.token_budget == null);
    try std.testing.expectEqual(sdk.protocol.GoalStatus.active, goal.status);
    try std.testing.expectEqual(@as(u64, 1), restored.session().last_run_id);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    var transcript = try cc.repl_transcript.Snapshot.read(a, fixture.api, fixture.runtime, fixture.root, restored.session().session_id, 1);
    defer transcript.deinit();
    try std.testing.expectEqual(@as(usize, 2), transcript.messages.len);
    try expectUserInput(transcript.messages[0], "do the work");

    var native = native_goal.State.init(a);
    defer native.deinit();
    try native.setNew("final objective", null);
    const expected_input = try native_goal.continuationPrompt(a, &native.current.?);
    defer a.free(expected_input);
    const continued = try restored.run(.goal_continuation, runOptions(), &queue, .{});
    try std.testing.expectEqual(wire.STOP_END_TURN, continued.stop_reason_code);
    var after = try client.read(a);
    defer after.deinit();
    try std.testing.expectEqualStrings(before.goal.?.id, after.goal.?.id);
    try std.testing.expectEqualStrings("final objective", after.goal.?.objective);
    try std.testing.expectEqual(@as(u64, 20), after.goal.?.tokens_used);
    try std.testing.expect(after.goal.?.token_budget == null);
    try std.testing.expectEqual(sdk.protocol.GoalStatus.active, after.goal.?.status);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expectEqual(@as(u64, 4), restored.session().message_count);
    try std.testing.expectEqual(@as(u64, 2), restored.session().last_run_id);
    var history = try cc.repl_transcript.Snapshot.read(a, fixture.api, fixture.runtime, fixture.root, restored.session().session_id, 1);
    defer history.deinit();
    try std.testing.expectEqual(@as(usize, 4), history.messages.len);
    try expectUserInput(history.messages[0], "do the work");
    try expectUserInput(history.messages[2], expected_input);
    try restored.close();
    var again = try fixture.open(server, true);
    defer again.close() catch unreachable;
    client = .{ .session = again.session() };
    var persisted = try client.read(a);
    defer persisted.deinit();
    try std.testing.expectEqualStrings(before.goal.?.id, persisted.goal.?.id);
    try std.testing.expectEqual(@as(u64, 20), persisted.goal.?.tokens_used);
    try std.testing.expectEqual(@as(u64, 4), again.session().message_count);
    try std.testing.expectEqual(@as(u64, 2), again.session().last_run_id);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
}

test "L2 REPL goal continuation: core owns the prompt and refuses missing paused or exhausted goals without requests" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var frontend = try fixture.open(server, false);
    defer frontend.close() catch unreachable;
    var client: commands.Client = .{ .session = frontend.session() };
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    try std.testing.expectError(error.Refused, frontend.run(.goal_continuation, runOptions(), &queue, .{}));
    try client.apply(commands.parse("set ship <it> & finish"));
    try client.apply(commands.parse("budget 10"));
    try client.apply(.pause);
    try std.testing.expectError(error.Refused, frontend.run(.goal_continuation, runOptions(), &queue, .{}));
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    try std.testing.expectEqual(@as(u64, 0), frontend.session().message_count);
    var empty = try cc.repl_transcript.Snapshot.read(a, fixture.api, fixture.runtime, fixture.root, frontend.session().session_id, 1);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.messages.len);
    try client.apply(.resume_goal);
    var native = native_goal.State.init(a);
    defer native.deinit();
    try native.setNew("ship <it> & finish", 10);
    const expected_input = try native_goal.continuationPrompt(a, &native.current.?);
    defer a.free(expected_input);
    const result = try frontend.run(.goal_continuation, runOptions(), &queue, .{});
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    try std.testing.expectEqual(@as(u64, 2), frontend.session().message_count);
    try std.testing.expectError(error.Refused, frontend.run(.goal_continuation, runOptions(), &queue, .{}));
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    var charged = try client.read(a);
    defer charged.deinit();
    try std.testing.expectEqual(@as(u64, 10), charged.goal.?.tokens_used);
    try std.testing.expectEqual(sdk.protocol.GoalStatus.budget_limited, charged.goal.?.status);
    var history = try cc.repl_transcript.Snapshot.read(a, fixture.api, fixture.runtime, fixture.root, frontend.session().session_id, 1);
    defer history.deinit();
    try std.testing.expectEqual(@as(usize, 2), history.messages.len);
    try expectUserInput(history.messages[0], expected_input);
}
