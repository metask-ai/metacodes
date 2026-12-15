const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const abi = @import("agentcore-abi");
const sdk = @import("agentcore-sdk");
const cc = @import("cc");
const state_root = @import("metacodes-base").util.state_root;
const time = @import("metacodes-base").util.time;
const wire = sdk.types;
const a = std.testing.allocator;

fn reply(comptime text: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

fn tool(comptime id: []const u8, comptime name: []const u8, comptime input_json_delta: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_tool\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"" ++ id ++ "\",\"name\":\"" ++ name ++ "\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"" ++ input_json_delta ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    notices: usize = 0,
    notice: [128]u8 = undefined,
    notice_len: usize = 0,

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
        var path: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try scratch.dupe(u8, path[0..try self.tmp.dir.realPath(std.testing.io, &path)]);
        const state = try std.fs.path.join(scratch, &.{ self.root, "state" });
        self.api = try sdk.Api.discover();
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(state);
        var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
        runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        runtime_config.settings = &settings;
        const tools = [_]wire.BytesViewV1{ sdk.bytesView("Bash"), sdk.bytesView("PushNotification") };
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

    fn config(self: *Fixture, server: *harness.MockServer, id: []const u8) !cc.abi_session.Config {
        return .{
            .provider_kind_code = wire.PROVIDER_ANTHROPIC,
            .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
            .api_key = "test-key",
            .base_url = try server.urlOwned(self.arena.allocator()),
            .workspace_root = self.root,
            .workspace_home = self.root,
            .model = "test-model",
            .allowed_tools = &.{ "Bash", "PushNotification" },
            .new_session_id = id,
            .run_control_flags = wire.RUN_CONTROL_RECORD_ABANDONED,
            .run_journal_mode_code = wire.RUN_JOURNAL_DURABLE_WORKSPACE,
            .run_policy_json = "{\"background_job_notifications\":true}",
            .reload_hooks = false,
            .callback_flags = wire.CALLBACK_FLAGS_ALL,
        };
    }

    fn notifications(self: *Fixture) cc.repl_abi_host.Notifications {
        return .{ .ctx = self, .send = notify };
    }

    fn notify(raw: *anyopaque, message: []const u8) void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        self.notices += 1;
        self.notice_len = @min(message.len, self.notice.len);
        @memcpy(self.notice[0..self.notice_len], message[0..self.notice_len]);
    }

    fn snapshot(self: *Fixture, id: []const u8) !cc.transcript.Snapshot {
        return cc.transcript.Snapshot.read(a, self.api, self.runtime, self.root, id, 1);
    }
};

fn options() wire.RunOptionsV1 {
    var value = std.mem.zeroes(wire.RunOptionsV1);
    value.struct_size = @sizeOf(wire.RunOptionsV1);
    value.max_turns = 5;
    return value;
}

test "L2 REPL foreground control: Ctrl+B preserves the old Session on failed replacement and continues it without a fake input" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{ reply("background only"), reply("foreground only") }, 0);
    defer server.stop();
    var frontend = try cc.repl_foreground.Frontend.open(a, fixture.api, fixture.runtime, try fixture.config(server, "111111111111111111111111"), fixture.notifications());
    defer frontend.close() catch unreachable;
    defer server.releaseGatedResponse();
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var region = cc.tui_render_region.RenderRegion.init(a, -1, cc.tui_theme.monochrome, .none);
    defer region.deinit();
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    region.sink = &output.writer;
    region.cols = 80;
    var backend = cc.tui_backend.TuiBackend.init(&region);
    defer backend.deinit();
    const Control = struct {
        fn unexpected(_: *anyopaque) void {
            unreachable;
        }
        fn picker(_: *anyopaque, _: *cc.tui_render_region.RenderRegion, _: cc.tui_backend.PickerAction) ?[]const u8 {
            unreachable;
        }
        fn remember(_: *anyopaque, _: []const u8, _: cc.tui_backend.PermissionChoice) void {
            unreachable;
        }
        fn waitForKey(_: *anyopaque, control: *cc.repl_abi_host.RunControl) !void {
            const until = time.nowMs() + 5000;
            while (!control.background_requested.load(.acquire)) {
                if (time.nowMs() >= until) return error.MissedEarlyBackgroundRequest;
                time.sleepMs(1);
            }
        }
    };
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    backend.input_host = .{
        .fd = fds[0],
        .allocator = a,
        .cwd = null,
        .ctx = &fixture,
        .picker = Control.picker,
        .persists = false,
        .permission_memory = .{ .ctx = &fixture, .remember = Control.remember },
        .fallback = .{ .ctx = &fixture, .abort = Control.unexpected, .background = Control.unexpected },
    };
    region.enterGenerating(&queue);
    try std.testing.expectEqual(@as(isize, 1), @import("platform").fs.write(fds[1], "\x02"));
    const stopped = try frontend.run(.{ .text = &.{"old prompt"} }, options(), &queue, .{
        .backend = &backend,
        .start_input = .{ .ctx = &fixture, .start = Control.waitForKey },
    });
    try std.testing.expect(backend.input_thread == null);
    backend.input_host = null;
    region.leaveGenerating();
    try std.testing.expectEqual(wire.STOP_BACKGROUNDED, stopped.stop_reason_code);
    const old = frontend.session();
    try std.testing.expectEqual(@as(u64, 1), old.message_count);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    try std.testing.expectError(error.SessionAlreadyOpen, frontend.handoff(try fixture.config(server, old.session_id), options(), ""));
    try std.testing.expectEqual(old, frontend.session());
    try std.testing.expectEqual(@as(usize, 0), frontend.backgroundCount());
    try std.testing.expectEqual(@as(u64, 1), old.message_count);
    server.gateResponseAt(0);
    try frontend.handoff(try fixture.config(server, "222222222222222222222222"), options(), "");
    try server.waitUntilResponseGated();
    try std.testing.expectEqual(@as(usize, 1), frontend.backgroundCount());
    const running_footer = try frontend.footerSnapshot(a);
    try std.testing.expectEqual(@as(usize, 1), running_footer.agents.total);
    try std.testing.expectEqual(@as(usize, 1), running_footer.agents.running);
    var current_agents = try frontend.agentSnapshot(a);
    defer current_agents.deinit();
    var background_agents = try frontend.backgroundAgentSnapshot(a, 0);
    defer background_agents.deinit();
    try std.testing.expectEqualStrings("222222222222222222222222", &current_agents.session_id);
    try std.testing.expectEqualStrings("111111111111111111111111", &background_agents.session_id);
    try std.testing.expectEqual(@as(usize, 0), current_agents.jobs.len);
    try std.testing.expectEqual(@as(usize, 0), background_agents.jobs.len);
    try std.testing.expectEqualStrings("222222222222222222222222", frontend.session().session_id);
    try std.testing.expectEqual(@as(u64, 0), frontend.session().message_count);
    const old_request = server.requestAt(0) orelse return error.MissingRequest;
    try std.testing.expect(std.mem.indexOf(u8, old_request.body(), "old prompt") != null);
    server.releaseGatedResponse();
    const result = try frontend.run(.{ .text = &.{"new prompt"} }, options(), &queue, .{ .backend = &backend });
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    const deadline = time.nowMs() + 10_000;
    while (frontend.background(0) == .running) {
        if (time.nowMs() >= deadline) return error.BackgroundRunDidNotFinish;
        time.sleepMs(10);
    }
    const background = frontend.background(0);
    try std.testing.expect(background == .completed);
    try std.testing.expectEqual(wire.STOP_END_TURN, background.completed.stop_reason_code);
    const idle_footer = try frontend.footerSnapshot(a);
    try std.testing.expectEqual(@as(usize, 1), idle_footer.agents.total);
    try std.testing.expectEqual(@as(usize, 0), idle_footer.agents.running);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "foreground only") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "background only") == null);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    var previous = try fixture.snapshot("111111111111111111111111");
    defer previous.deinit();
    try std.testing.expectEqual(@as(usize, 2), previous.messages.len);
    try std.testing.expectEqual(@as(usize, 2), previous.messages[0].blocks.len);
    try std.testing.expect(std.mem.startsWith(u8, previous.messages[0].blocks[0].text.text, "<system-reminder>"));
    try std.testing.expectEqualStrings("old prompt", previous.messages[0].blocks[1].text.text);
    try std.testing.expectEqualStrings("background only", previous.messages[1].blocks[0].text.text);
    var current = try fixture.snapshot("222222222222222222222222");
    defer current.deinit();
    try std.testing.expectEqual(@as(usize, 2), current.messages.len);
    try std.testing.expectEqual(@as(usize, 2), current.messages[0].blocks.len);
    try std.testing.expect(std.mem.startsWith(u8, current.messages[0].blocks[0].text.text, "<system-reminder>"));
    try std.testing.expectEqualStrings("new prompt", current.messages[0].blocks[1].text.text);
    try std.testing.expectEqualStrings("foreground only", current.messages[1].blocks[0].text.text);
}

test "L2 REPL foreground control: idle append is saved before continuing and an early abort is retained" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply("continued answer")}, 0);
    defer server.stop();
    var frontend = try cc.repl_foreground.Frontend.open(a, fixture.api, fixture.runtime, try fixture.config(server, "333333333333333333333333"), fixture.notifications());
    defer frontend.close() catch unreachable;
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    try std.testing.expectError(error.Refused, frontend.run(.current_history, options(), &queue, .{}));
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    try frontend.session().appendText("idle input");
    var saved = try fixture.snapshot(frontend.session().session_id);
    defer saved.deinit();
    try std.testing.expectEqual(@as(usize, 1), saved.messages.len);
    try std.testing.expectEqualStrings("idle input", saved.messages[0].blocks[0].text.text);
    const result = try frontend.run(.current_history, options(), &queue, .{});
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    try std.testing.expectEqual(@as(u64, 2), frontend.session().message_count);
    const Control = struct {
        fn abort(_: *anyopaque, control: *cc.repl_abi_host.RunControl) !void {
            const input = control.input();
            input.abort(input.ctx);
        }
    };
    const stopped = try frontend.run(.{ .text = &.{"interrupted"} }, options(), &queue, .{ .start_input = .{ .ctx = &fixture, .start = Control.abort } });
    try std.testing.expectEqual(wire.STOP_ABORTED, stopped.stop_reason_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2 REPL foreground control: refused destruction retains the callback context for a later close" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Gate = @import("../helpers/abi_destroy_gate.zig").Gate;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply("unused")}, 0);
    defer server.stop();
    var gate: Gate = undefined;
    gate.install(fixture.api, wire.STATUS_BUSY);
    defer {
        gate.status = wire.STATUS_OK;
        std.debug.assert(cc.abi_session.retryDeferredCloses());
        gate.deinit();
    }
    var frontend = try cc.repl_foreground.Frontend.open(a, try gate.api(), fixture.runtime, try fixture.config(server, "555555555555555555555555"), fixture.notifications());
    defer frontend.close() catch unreachable;
    defer gate.status = wire.STATUS_OK;
    const original = frontend.session();
    const handle = original.handle;
    try std.testing.expectError(error.Busy, frontend.close());
    try std.testing.expect(!frontend.closed);
    try std.testing.expectEqual(original, frontend.session());
    try std.testing.expectEqual(handle, original.handle);
    const callbacks = gate.callbacks.?;
    const event = try std.json.Stringify.valueAlloc(a, sdk.CoreEvent{ .notification = .{ .message = "callback after refusal" } }, .{});
    defer a.free(event);
    try std.testing.expectEqual(wire.EVENT_CONTINUE, callbacks.on_event.?(callbacks.ctx, null, sdk.bytesView(event)));
    try std.testing.expectEqual(@as(usize, 1), fixture.notices);
    try std.testing.expectEqualStrings("callback after refusal", fixture.notice[0..fixture.notice_len]);
    gate.status = wire.STATUS_INVALID_STATE;
    try std.testing.expectError(error.Refused, frontend.close());
    try std.testing.expectEqual(handle, frontend.session().handle);
    gate.status = wire.STATUS_OK;
    try frontend.close();
    try frontend.close();
    try std.testing.expect(frontend.closed);
}

test "L2 REPL foreground control: failed creation retains an owned context and retires borrowed UI callbacks" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Gate = @import("../helpers/abi_destroy_gate.zig").Gate;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply("unused")}, 0);
    defer server.stop();
    var gate: Gate = undefined;
    gate.install(fixture.api, wire.STATUS_BUSY);
    defer {
        gate.status = wire.STATUS_OK;
        std.debug.assert(cc.abi_session.retryDeferredCloses());
        gate.deinit();
    }
    defer gate.status = wire.STATUS_OK;
    var config = try fixture.config(server, "666666666666666666666666");
    config.run_policy_json = "[]";
    try std.testing.expectError(error.Refused, cc.repl_foreground.Frontend.open(a, try gate.api(), fixture.runtime, config, fixture.notifications()));
    try std.testing.expect(cc.abi_session.hasDeferredSessionId(fixture.runtime, config.new_session_id));
    const callbacks = gate.callbacks.?;
    const event = try std.json.Stringify.valueAlloc(a, sdk.CoreEvent{ .notification = .{ .message = "retired UI" } }, .{});
    defer a.free(event);
    try std.testing.expectEqual(wire.EVENT_CONTINUE, callbacks.on_event.?(callbacks.ctx, null, sdk.bytesView(event)));
    try std.testing.expectEqual(@as(usize, 0), fixture.notices);
    gate.status = wire.STATUS_INVALID_STATE;
    try std.testing.expect(!cc.abi_session.retryDeferredCloses());
    gate.status = wire.STATUS_OK;
    try std.testing.expect(cc.abi_session.retryDeferredCloses());
    try std.testing.expect(!cc.abi_session.hasDeferredSessionId(fixture.runtime, config.new_session_id));
}

test "L2 REPL foreground pending: a queued command ends background waiting without consuming text or notifications" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const launch = tool("b1", "Bash", "{\\\"command\\\":\\\"sleep 30\\\",\\\"run_in_background\\\":true}");
    const notify = tool("n1", "PushNotification", "{\\\"message\\\":\\\"ready notice\\\"}");
    var server = try harness.MockServer.startCassette(&.{ launch, notify, reply("ready"), reply("continued") }, 0);
    defer server.stop();
    var frontend = try cc.repl_foreground.Frontend.open(a, fixture.api, fixture.runtime, try fixture.config(server, "444444444444444444444444"), fixture.notifications());
    defer frontend.close() catch unreachable;
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    try std.testing.expect(queue.push("/compact"));
    try std.testing.expect(queue.push("later text"));
    const started = time.nowMs();
    const result = frontend.run(.{ .text = &.{"launch work and notify"} }, options(), &queue, .{}) catch |err| {
        std.debug.print("foreground refused: {s}\n", .{frontend.session().lastRefusal()});
        return err;
    };
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    try std.testing.expect(time.nowMs() - started < 10_000);
    try std.testing.expectEqual(@as(u32, 0), result.input_accepted_count);
    try std.testing.expectEqual(@as(u32, 0), result.input_adopted_count);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try std.testing.expectEqual(@as(usize, 1), fixture.notices);
    try std.testing.expectEqualStrings("ready notice", fixture.notice[0..fixture.notice_len]);
    try std.testing.expectEqual(@as(usize, 2), queue.len());
    const command = queue.popFront().?;
    defer a.free(command);
    try std.testing.expectEqualStrings("/compact", command);
    for (0..server.requestCount()) |index| {
        const request = server.requestAt(index).?;
        try std.testing.expect(std.mem.indexOf(u8, request.body(), "/compact") == null);
        try std.testing.expect(std.mem.indexOf(u8, request.body(), "later text") == null);
    }
    var output = std.mem.zeroes(wire.OwnedBytesV1);
    defer fixture.api.bufferRelease()(&output);
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer fixture.api.bufferRelease()(&diagnostic);
    try std.testing.expectEqual(wire.STATUS_OK, fixture.api.jobs().list()(frontend.session().handle, sdk.bytesView("{}"), &output, &diagnostic));
    var jobs = try std.json.parseFromSlice(std.json.Value, a, output.ptr.?[0..@intCast(output.len)], .{});
    defer jobs.deinit();
    try std.testing.expectEqualStrings("running", jobs.value.object.get("shell").?.array.items[0].object.get("status").?.string);
    try frontend.session().stopBackgroundWork();
    const shell = try frontend.session().runShell(a, "printf host-shell-result");
    defer a.free(shell);
    try frontend.session().appendText("after shell");
    const resumed = try frontend.run(.current_history, options(), &queue, .{});
    try std.testing.expectEqual(wire.STOP_END_TURN, resumed.stop_reason_code);
    try std.testing.expectEqual(@as(u32, 1), resumed.input_accepted_count);
    try std.testing.expectEqual(@as(u32, 1), resumed.input_adopted_count);
    try std.testing.expectEqual(@as(usize, 0), queue.len());
    try std.testing.expectEqual(@as(usize, 4), server.requestCount());
    try std.testing.expectEqual(@as(usize, 1), fixture.notices);
    const continued = server.requestAt(3).?.body();
    try std.testing.expect(std.mem.indexOf(u8, continued, "host-shell-result").? < std.mem.indexOf(u8, continued, "after shell").?);
    try std.testing.expect(std.mem.indexOf(u8, continued, "after shell").? < std.mem.indexOf(u8, continued, "later text").?);
    try std.testing.expect(std.mem.indexOf(u8, continued, "task-notification") != null);
    try std.testing.expect(std.mem.indexOf(u8, continued, "/compact") == null);
}
