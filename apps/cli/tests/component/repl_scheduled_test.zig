const std = @import("std");
const cc = @import("cc");
const sdk = @import("agentcore-sdk");
const abi = @import("agentcore-abi");
const harness = @import("harness");
const state_root = @import("metacodes-base").util.state_root;
const scheduled = cc.repl_loop.scheduled;
const loop_control = cc.repl_loop.loop_control;
const wire = sdk.types;
const a = std.testing.allocator;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const native = cc.repl_loop.run_policy;
const policy = cc.repl_foreground.run_policy;

const LegacyJobs = struct {
    const payload: []const u8 = "{\"revision\":1,\"changed\":true,\"scheduled\":[{\"kind\":\"scheduled\",\"id\":\"legacy\",\"next_fire_unix\":1,\"recurring\":null}]}";

    fn list(_: ?*wire.SessionHandle, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1, diagnostic: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        out.?.* = .{ .ptr = @constCast(payload.ptr), .len = payload.len };
        if (diagnostic) |value| value.* = std.mem.zeroes(wire.OwnedBytesV1);
        return wire.STATUS_OK;
    }

    fn release(bytes: ?*wire.OwnedBytesV1) callconv(.c) void {
        const value = bytes orelse return;
        if (value.ptr == payload.ptr) {
            value.* = std.mem.zeroes(wire.OwnedBytesV1);
        } else {
            const api = sdk.Api.discover() catch unreachable;
            api.bufferRelease()(bytes);
        }
    }
};

const answer = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn toolSse(id: []const u8, name: []const u8, args: anytype) ![]u8 {
    const encoded = try std.json.Stringify.valueAlloc(a, args, .{});
    defer a.free(encoded);
    const quoted = try std.json.Stringify.valueAlloc(a, encoded, .{});
    defer a.free(quoted);
    return std.fmt.allocPrint(a, "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"tool\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
        "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
        "data: {{\"type\":\"message_stop\"}}\n\n", .{ id, name, quoted });
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    probe: ?*scheduled.Client = null,
    notices: usize = 0,
    due_busy: bool = false,
    catalog_unavailable: bool = false,
    loop_probe: ?loop_control.Client = null,
    loop_refused: bool = false,
    cancel_id: ?[]const u8 = null,
    cancel_busy: bool = false,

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
        const tools = [_]wire.BytesViewV1{ sdk.bytesView("CronCreate"), sdk.bytesView("PushNotification"), sdk.bytesView("ScheduleWakeup") };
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

    fn open(self: *Fixture, server: *harness.MockServer, id: []const u8) !cc.repl_foreground.Frontend {
        return self.openWithFlags(server, id, wire.CALLBACK_FLAGS_ALL);
    }

    fn openWithFlags(self: *Fixture, server: *harness.MockServer, id: []const u8, flags: u32) !cc.repl_foreground.Frontend {
        return cc.repl_foreground.Frontend.open(a, self.api, self.runtime, .{
            .provider_kind_code = wire.PROVIDER_ANTHROPIC,
            .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
            .api_key = "test-key",
            .base_url = try server.urlOwned(self.arena.allocator()),
            .workspace_root = self.root,
            .workspace_home = self.root,
            .model = "test-model",
            .allowed_tools = &.{ "CronCreate", "PushNotification", "ScheduleWakeup" },
            .new_session_id = id,
            .reload_hooks = false,
            .callback_flags = flags,
        }, .{ .ctx = self, .send = notice });
    }

    fn notice(ctx: *anyopaque, _: []const u8) void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.notices += 1;
        if (self.loop_probe) |controller| {
            const before = controller.remaining.*;
            controller.apply(a, .off) catch |err| {
                self.loop_refused = (err == error.Busy or err == error.WakeupIdentityUnavailable) and controller.remaining.* == before;
            };
        }
        const probe = self.probe orelse return;
        if (self.cancel_id) |id| {
            if (probe.cancel(a, id)) |response| {
                var owned = response;
                owned.deinit();
            } else |err| self.cancel_busy = err == error.Busy and probe.last_status == wire.STATUS_BUSY;
        }
        if (probe.takeDue(a, 1)) |response| {
            var owned = response;
            owned.deinit();
        } else |err| {
            self.due_busy = err == error.Busy and probe.last_status == wire.STATUS_BUSY;
        }
        if (probe.list(a)) |response| {
            var owned = response;
            defer owned.deinit();
            self.catalog_unavailable = response.value.scheduled == null;
        } else |err| {
            self.catalog_unavailable = err == error.Busy;
        }
    }
};

fn run(frontend: *cc.repl_foreground.Frontend, text: []const u8) !void {
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 8;
    const result = try frontend.run(.{ .text = &.{text} }, options, &queue, .{});
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
}

fn expectInput(message: cc.repl_transcript.Message, expected: []const u8) !void {
    try std.testing.expect(message.role == .user and message.origin == .participant);
    var count: usize = 0;
    for (message.blocks) |block| {
        if (block == .text and std.mem.eql(u8, block.text.text, expected)) count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

fn expectLastRequest(server: *harness.MockServer, index: usize, expected: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, server.requestAt(index).?.body(), .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    const last = messages[messages.len - 1].object;
    try std.testing.expectEqualStrings("user", last.get("role").?.string);
    const content = last.get("content").?;
    if (content == .string) return std.testing.expectEqualStrings(expected, content.string);
    var count: usize = 0;
    for (content.array.items) |block| {
        const text = block.object.get("text") orelse continue;
        if (text == .string and std.mem.eql(u8, text.string, expected)) count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "L2 REPL loop driver: blockers preserve the count, failed starts consume an attempt, and a real goal budget stops it" {
    const wakeup = try toolSse("loop-wakeup", "ScheduleWakeup", .{ .prompt = "wait for a signal", .reason = "keep checking", .delaySeconds = 3600, .noop = false });
    defer a.free(wakeup);
    var server = try harness.MockServer.startCassette(&.{ wakeup, answer, answer }, 0);
    defer server.stop();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var frontend = try fixture.openWithFlags(server, "00112233445566778899bb01", 0);
    defer frontend.close() catch unreachable;
    var remaining: u32 = 7;
    const driver: cc.repl_loop.loop_driver.Driver = .{ .gpa = a, .remaining = &remaining };
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var abort = AbortSignal.init();
    var integrity = native.IntegrityReport.init(a);
    defer integrity.deinit();
    const config = cc.parseArgsForTest(&.{"metacodes"}, fixture.arena.allocator());
    const bindings: policy.Bindings = .{
        .journal_available = true,
        .evaluation = null,
        .abort = &abort,
        .integrity_report = &integrity,
        .limits = .{ .max_turns = 8, .cost_budget_usd = null },
        .model = .{ .provider = "anthropic", .model = "test-model", .permission_mode = "bypassPermissions", .max_input_tokens = 200_000, .max_output_tokens = 32_000 },
    };
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 8;
    options.time_context_code = wire.TIME_CONTEXT_OFF;
    try std.testing.expect(try driver.step(&frontend, &queue, config, bindings, options, .{}) == null);
    try std.testing.expectEqual(@as(u32, 7), remaining);
    var goal: cc.repl_loop.goal_commands.Client = .{ .session = frontend.session() };
    try goal.apply(.{ .set = "finish the loop" });
    try std.testing.expect(queue.push("queued input"));
    try std.testing.expect(try driver.step(&frontend, &queue, config, bindings, options, .{}) == null);
    try std.testing.expectEqual(@as(usize, 1), queue.len());
    const held = queue.popAllJoined("\n\n").?;
    defer a.free(held);
    try std.testing.expectEqualStrings("queued input", held);
    abort.abort(.user_interrupt);
    try std.testing.expect(try driver.step(&frontend, &queue, config, bindings, options, .{}) == null);
    abort.reset();
    try goal.apply(.pause);
    try std.testing.expect(try driver.step(&frontend, &queue, config, bindings, options, .{}) == null);
    try std.testing.expectEqual(@as(u32, 7), remaining);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    try goal.apply(.resume_goal);
    try run(&frontend, "schedule a wakeup");
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expect(try driver.step(&frontend, &queue, config, bindings, options, .{}) == null);
    try std.testing.expectEqual(@as(u32, 7), remaining);
    const commands: loop_control.Client = .{ .session = frontend.session(), .remaining = &remaining };
    try commands.apply(a, .off);
    try commands.apply(a, .{ .on = 7 });
    {
        const original = frontend.session().api;
        var api = original.raw.*;
        var jobs = api.jobs.?.*;
        jobs.list = LegacyJobs.list;
        api.jobs = &jobs;
        api.buffer_release = LegacyJobs.release;
        frontend.session().api = .{ .raw = &api };
        defer frontend.session().api = original;
        try std.testing.expectError(error.WakeupIdentityUnavailable, driver.step(&frontend, &queue, config, bindings, options, .{}));
        try std.testing.expectEqual(@as(u32, 7), remaining);
    }
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const unavailable: cc.repl_loop.loop_driver.Driver = .{ .gpa = failing.allocator(), .remaining = &remaining };
    try std.testing.expectError(error.OutOfMemory, unavailable.step(&frontend, &queue, config, bindings, options, .{}));
    try std.testing.expectEqual(@as(u32, 7), remaining);
    const Start = struct {
        fn reject(ctx: *anyopaque, _: *cc.repl_abi_host.RunControl) !void {
            const count: *u32 = @ptrCast(@alignCast(ctx));
            try std.testing.expectEqual(@as(u32, 6), count.*);
            return error.StartRejected;
        }
    };
    try std.testing.expectError(error.StartRejected, driver.step(&frontend, &queue, config, bindings, options, .{
        .start_input = .{ .ctx = &remaining, .start = Start.reject },
    }));
    try std.testing.expectEqual(@as(u32, 6), remaining);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try goal.apply(.{ .budget = 22 });
    const result = (try driver.step(&frontend, &queue, config, bindings, options, .{})).?;
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try std.testing.expectEqual(@as(u32, 0), remaining);
    try std.testing.expect(try driver.step(&frontend, &queue, config, bindings, options, .{}) == null);
    var charged = try goal.read(a);
    defer charged.deinit();
    try std.testing.expectEqual(@as(u64, 22), charged.goal.?.tokens_used);
    try std.testing.expectEqual(sdk.protocol.GoalStatus.budget_limited, charged.goal.?.status);
    var history = try cc.repl_transcript.Snapshot.read(a, fixture.api, fixture.runtime, fixture.root, frontend.session().session_id, 1);
    defer history.deinit();
    try std.testing.expectEqual(@as(usize, 6), history.messages.len);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
}

test "L2 REPL scheduled: bounded due prompts run once, cancellation is scoped, and snapshots own the payload" {
    const first_text = "first: \"quoted\" \\ path 中文";
    const second_text = "second scheduled request";
    const first = try toolSse("c1", "CronCreate", .{ .prompt = first_text, .delaySeconds = 0, .recurring = false });
    defer a.free(first);
    const second = try toolSse("c2", "CronCreate", .{ .prompt = second_text, .delaySeconds = 0, .recurring = false });
    defer a.free(second);
    const later = try toolSse("c3", "CronCreate", .{ .prompt = "later", .delaySeconds = 3600, .recurring = false });
    defer a.free(later);
    var server = try harness.MockServer.startCassette(&.{ first, second, later, answer, answer, answer }, 0);
    defer server.stop();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var frontend = try fixture.open(server, "112233445566778899aabbcc");
    defer frontend.close() catch unreachable;
    var other = try fixture.open(server, "2233445566778899aabbccdd");
    defer other.close() catch unreachable;
    var client: scheduled.Client = .{ .session = frontend.session() };
    var other_client: scheduled.Client = .{ .session = other.session() };
    try run(&frontend, "schedule these reminders");
    try std.testing.expectEqual(@as(usize, 4), server.requestCount());
    var before = try client.list(a);
    defer before.deinit();
    try std.testing.expect(before.value.changed);
    try std.testing.expectEqual(@as(usize, 3), before.value.scheduled.?.len);
    const cancelled_id = before.value.scheduled.?[2].id;
    try std.testing.expectError(error.Refused, other_client.cancel(a, cancelled_id));
    try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, other_client.last_status);
    try std.testing.expect(other_client.lastRefusal().len > 0);
    var other_due = try other_client.takeDue(a, 1);
    defer other_due.deinit();
    try std.testing.expectEqual(@as(usize, 0), other_due.value.prompts.len);
    for ([_]usize{ 0, 257 }) |limit| {
        try std.testing.expectError(error.Refused, client.takeDue(a, limit));
        try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, client.last_status);
    }
    var after_refusal = try client.list(a);
    defer after_refusal.deinit();
    try std.testing.expectEqual(before.value.revision, after_refusal.value.revision);
    var one = try client.takeDue(a, 1);
    defer one.deinit();
    try std.testing.expectEqual(@as(usize, 1), one.value.prompts.len);
    try std.testing.expectEqualStrings(first_text, one.value.prompts[0]);
    var cancelled = try client.cancel(a, cancelled_id);
    defer cancelled.deinit();
    try std.testing.expectEqualStrings(cancelled_id, cancelled.value.job.id);
    var two = try client.takeDue(a, 1);
    defer two.deinit();
    try std.testing.expectEqual(@as(usize, 1), two.value.prompts.len);
    try std.testing.expectEqualStrings(second_text, two.value.prompts[0]);
    var exhausted = try client.takeDue(a, 256);
    defer exhausted.deinit();
    try std.testing.expectEqual(@as(usize, 0), exhausted.value.prompts.len);
    try std.testing.expectEqual(@as(usize, 4), server.requestCount());
    try std.testing.expectEqual(@as(u64, 8), frontend.session().message_count);
    try run(&frontend, one.value.prompts[0]);
    try run(&frontend, two.value.prompts[0]);
    try std.testing.expectEqual(@as(usize, 6), server.requestCount());
    try expectLastRequest(server, 4, first_text);
    try expectLastRequest(server, 5, second_text);
    var history = try cc.repl_transcript.Snapshot.read(a, fixture.api, fixture.runtime, fixture.root, frontend.session().session_id, 1);
    defer history.deinit();
    try std.testing.expectEqual(@as(usize, 12), history.messages.len);
    try expectInput(history.messages[8], first_text);
    try expectInput(history.messages[10], second_text);
    try frontend.close();
    try std.testing.expectEqualStrings(first_text, one.value.prompts[0]);
    try std.testing.expectEqualStrings(second_text, two.value.prompts[0]);
    try std.testing.expectEqualStrings(cancelled_id, cancelled.value.job.id);
}

test "L2 REPL scheduled: a BUSY take leaves the prompt pending and the notification intact" {
    const create = try toolSse("create", "CronCreate", .{ .prompt = "after the run", .delaySeconds = 0, .recurring = false });
    defer a.free(create);
    const notify = try toolSse("notify", "PushNotification", .{ .message = "check due" });
    defer a.free(notify);
    var server = try harness.MockServer.startCassette(&.{ create, notify, answer }, 0);
    defer server.stop();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var frontend = try fixture.open(server, "33445566778899aabbccddee");
    defer frontend.close() catch unreachable;
    var client: scheduled.Client = .{ .session = frontend.session() };
    fixture.probe = &client;
    defer fixture.probe = null;
    try run(&frontend, "schedule and notify");
    try std.testing.expectEqual(@as(usize, 1), fixture.notices);
    try std.testing.expect(fixture.due_busy);
    try std.testing.expect(fixture.catalog_unavailable);
    var due = try client.takeDue(a, 1);
    defer due.deinit();
    try std.testing.expectEqual(@as(usize, 1), due.value.prompts.len);
    try std.testing.expectEqualStrings("after the run", due.value.prompts[0]);
    var again = try client.takeDue(a, 1);
    defer again.deinit();
    try std.testing.expectEqual(@as(usize, 0), again.value.prompts.len);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
}

test "L2 REPL scheduled: loop off cancels only the actual dynamic wakeup and retains ordinary schedules" {
    const once = try toolSse("once", "CronCreate", .{ .prompt = "ordinary once", .delaySeconds = 0, .recurring = false });
    defer a.free(once);
    const recurring = try toolSse("recurring", "CronCreate", .{ .prompt = "ordinary recurring", .cron = "* * * * *", .delaySeconds = 3600, .recurring = true });
    defer a.free(recurring);
    const wakeup = try toolSse("wakeup", "ScheduleWakeup", .{ .prompt = "dynamic check", .reason = "keep checking", .delaySeconds = 3600, .noop = false });
    defer a.free(wakeup);
    const replace = try toolSse("replace", "ScheduleWakeup", .{ .prompt = "new dynamic check", .reason = "replace pending", .delaySeconds = 3600, .noop = true });
    defer a.free(replace);
    const notify = try toolSse("notify", "PushNotification", .{ .message = "check loop" });
    defer a.free(notify);
    var server = try harness.MockServer.startCassette(&.{ once, recurring, wakeup, answer, replace, notify, answer }, 0);
    defer server.stop();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var frontend = try fixture.open(server, "445566778899aabbccddeeff");
    defer frontend.close() catch unreachable;
    var other = try fixture.open(server, "5566778899aabbccddeeff00");
    defer other.close() catch unreachable;
    var remaining: u32 = 0;
    const controller: loop_control.Client = .{ .session = frontend.session(), .remaining = &remaining };
    try std.testing.expectError(error.MissingGoal, controller.apply(a, .{ .on = 7 }));
    try std.testing.expectEqual(@as(u32, 0), remaining);
    var goal: cc.repl_loop.goal_commands.Client = .{ .session = frontend.session() };
    try goal.apply(.{ .set = "keep checking the workspace" });
    try controller.apply(a, loop_control.parse("on 7"));
    try std.testing.expectEqual(@as(u32, 7), remaining);
    try run(&frontend, "create all three schedules");
    try std.testing.expectEqual(@as(usize, 4), server.requestCount());
    var client: scheduled.Client = .{ .session = frontend.session() };
    var initial = try client.list(a);
    defer initial.deinit();
    try std.testing.expectEqual(@as(usize, 3), initial.value.scheduled.?.len);
    const first_wakeup = (try initial.value.dynamicWakeup()).?;
    try std.testing.expectEqual(@as(?bool, true), first_wakeup.dynamic_wakeup);
    try std.testing.expect(!(try controller.gate(a, 0, false)).ready());
    var unchanged = try client.listSince(a, initial.value.revision);
    defer unchanged.deinit();
    try std.testing.expect(!unchanged.value.changed and unchanged.value.scheduled == null);
    try std.testing.expectError(error.WakeupIdentityUnavailable, unchanged.value.dynamicWakeup());
    var other_client: scheduled.Client = .{ .session = other.session() };
    try std.testing.expectError(error.Refused, other_client.cancel(a, first_wakeup.id));
    fixture.probe = &client;
    fixture.loop_probe = controller;
    fixture.cancel_id = first_wakeup.id;
    try run(&frontend, "replace the dynamic wakeup and notify");
    fixture.probe = null;
    fixture.loop_probe = null;
    fixture.cancel_id = null;
    try std.testing.expect(fixture.loop_refused and fixture.cancel_busy and fixture.due_busy);
    try std.testing.expectEqual(@as(usize, 1), fixture.notices);
    try std.testing.expectEqual(@as(u32, 7), remaining);
    var replaced = try client.listSince(a, initial.value.revision);
    defer replaced.deinit();
    try std.testing.expect(replaced.value.changed);
    const replacement = (try replaced.value.dynamicWakeup()).?;
    try std.testing.expect(!std.mem.eql(u8, first_wakeup.id, replacement.id));
    try std.testing.expectEqual(@as(usize, 3), replaced.value.scheduled.?.len);
    try controller.apply(a, loop_control.parse("off"));
    try std.testing.expectEqual(@as(u32, 0), remaining);
    var stopped = try client.listSince(a, replaced.value.revision);
    defer stopped.deinit();
    try std.testing.expect(stopped.value.changed);
    try std.testing.expect((try stopped.value.dynamicWakeup()) == null);
    try std.testing.expectEqual(@as(usize, 2), stopped.value.scheduled.?.len);
    for (stopped.value.scheduled.?) |job| {
        try std.testing.expectEqual(@as(?bool, false), job.dynamic_wakeup);
        var matched: usize = 0;
        for (initial.value.scheduled.?) |before| {
            if (std.mem.eql(u8, before.id, job.id)) {
                try std.testing.expectEqual(before.next_fire_unix, job.next_fire_unix);
                try std.testing.expectEqual(before.recurring != null, job.recurring != null);
                matched += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), matched);
    }
    try controller.apply(a, .{ .on = 2 });
    try std.testing.expect((try controller.gate(a, 0, false)).ready());
    try std.testing.expect(!(try controller.gate(a, 1, false)).ready());
    try std.testing.expect(!(try controller.gate(a, 0, true)).ready());
    try goal.apply(.pause);
    try std.testing.expect(!(try controller.gate(a, 0, false)).ready());
    try std.testing.expectError(error.GoalNotActive, controller.apply(a, .{ .on = 5 }));
    try std.testing.expectEqual(@as(u32, 2), remaining);
    try std.testing.expectEqual(@as(usize, 7), server.requestCount());
    var history = try cc.repl_transcript.Snapshot.read(a, fixture.api, fixture.runtime, fixture.root, frontend.session().session_id, 1);
    defer history.deinit();
    try std.testing.expectEqual(@as(usize, 14), history.messages.len);
    try std.testing.expectEqual(@as(u64, 14), frontend.session().message_count);
    try frontend.close();
    try std.testing.expectEqual(@as(?bool, true), first_wakeup.dynamic_wakeup);
    try std.testing.expectEqual(@as(usize, 2), stopped.value.scheduled.?.len);
}

test "L2 REPL scheduled: missing wakeup identity stays unknown and duplicate identities are rejected" {
    const old = try std.json.parseFromSlice(scheduled.Listing, a, "{\"revision\":1,\"changed\":true,\"scheduled\":[{\"kind\":\"scheduled\",\"id\":\"old\",\"next_fire_unix\":0,\"recurring\":null}]}", .{});
    defer old.deinit();
    try std.testing.expectEqual(@as(?bool, null), old.value.scheduled.?[0].dynamic_wakeup);
    try std.testing.expectError(error.WakeupIdentityUnavailable, old.value.dynamicWakeup());
    var known = [_]scheduled.Job{
        .{ .kind = .scheduled, .id = "one", .next_fire_unix = 0, .recurring = null, .dynamic_wakeup = true },
        .{ .kind = .scheduled, .id = "two", .next_fire_unix = 0, .recurring = null, .dynamic_wakeup = true },
    };
    var listing: scheduled.Listing = .{ .revision = 2, .changed = true, .scheduled = &known };
    try std.testing.expectError(error.InvalidResponse, listing.dynamicWakeup());
    known[1].dynamic_wakeup = null;
    try std.testing.expectError(error.WakeupIdentityUnavailable, listing.dynamicWakeup());
    listing.scheduled = null;
    try std.testing.expectError(error.WakeupIdentityUnavailable, listing.dynamicWakeup());
}
