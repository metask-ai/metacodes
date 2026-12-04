const std = @import("std");
const cc = @import("cc");
const sdk = @import("agentcore-sdk");
const abi = @import("agentcore-abi");
const harness = @import("harness");
const state_root = @import("metacodes-base").util.state_root;
const time = @import("metacodes-base").util.time;
const native = @import("metacodes-internal").types;
const footer = cc.repl_foreground.footer;
const widget = footer.widget;
const wire = sdk.types;
const a = std.testing.allocator;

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
    probe: ?*cc.abi_session.Session = null,
    during: ?footer.Snapshot = null,
    probe_failed: bool = false,
    notices: usize = 0,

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
        const raw = abi.metask_agentcore_get_api(wire.ABI_VERSION_V1) orelse return error.MissingApi;
        self.api = try sdk.Api.validate(@ptrCast(@alignCast(raw)));
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(try std.fs.path.join(scratch, &.{ self.root, "state" }));
        var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
        runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        runtime_config.settings = &settings;
        const tools = [_]wire.BytesViewV1{ sdk.bytesView("Task"), sdk.bytesView("TaskOutput"), sdk.bytesView("PushNotification") };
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
        return cc.repl_foreground.Frontend.open(a, self.api, self.runtime, .{
            .provider_kind_code = wire.PROVIDER_ANTHROPIC,
            .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
            .api_key = "test-key",
            .base_url = try server.urlOwned(self.arena.allocator()),
            .workspace_root = self.root,
            .workspace_home = self.root,
            .model = "test-model",
            .allowed_tools = &.{ "Task", "TaskOutput", "PushNotification" },
            .new_session_id = id,
            .reload_hooks = false,
            .callback_flags = wire.CALLBACK_FLAGS_ALL,
        }, .{ .ctx = self, .send = notice });
    }

    fn notice(ctx: *anyopaque, _: []const u8) void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.notices += 1;
        self.during = footer.Snapshot.read(a, self.probe orelse return) catch {
            self.probe_failed = true;
            return;
        };
    }
};

fn view(mode: sdk.protocol.PermissionMode, agents: widget.Agents, editor: []const u8, generating: bool) widget.View {
    return .{
        .mode = mode,
        .generating = generating,
        .editor = editor,
        .exit_hint = null,
        .agents = agents,
        .newline_hint = "shift+⏎ to add a new line",
        .notice = null,
    };
}

test "L2 REPL footer: real permission changes and delegated work preserve native footer bytes without requests" {
    const task = try toolSse("t1", "Task", .{ .description = "inspect", .prompt = "CHILD_PROMPT", .run_in_background = true });
    defer a.free(task);
    var server = try harness.MockServer.startCassette(&.{ task, answer, answer }, 0);
    defer server.stop();
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var frontend = try fx.open(server, "00112233445566778899aabe");
    defer frontend.close() catch unreachable;
    const empty = try frontend.footerSnapshot(a);
    try std.testing.expectEqual(@as(usize, 0), empty.agents.total);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 8;
    const result = try frontend.run(.{ .text = &.{"delegate once"} }, options, &queue, .{});
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    const deadline = time.nowMs() + 10_000;
    while ((try footer.readAgents(a, frontend.session())).running != 0) {
        if (time.nowMs() >= deadline) return error.AgentDidNotFinish;
        time.sleepMs(10);
    }
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    const modes = [_]struct { code: u32, mode: native.PermissionMode }{
        .{ .code = wire.PERMISSION_DEFAULT, .mode = .default },
        .{ .code = wire.PERMISSION_ACCEPT_EDITS, .mode = .accept_edits },
        .{ .code = wire.PERMISSION_AUTO, .mode = .auto },
        .{ .code = wire.PERMISSION_DONT_ASK, .mode = .dont_ask },
        .{ .code = wire.PERMISSION_FULL_ACCESS, .mode = .bypass_permissions },
    };
    const th = cc.tui_theme.select(.dark, .basic_16);
    for (modes) |m| {
        try frontend.session().setPermissionMode(m.code);
        const snapshot = try frontend.footerSnapshot(a);
        try std.testing.expectEqual(widget.nativeMode(m.mode), snapshot.mode);
        try std.testing.expectEqual(@as(usize, 1), snapshot.agents.total);
        try std.testing.expectEqual(@as(usize, 0), snapshot.agents.running);
        for ([_][]const u8{ "", "draft中文", "[Pasted text #1 +4 lines]", "one\ntwo" }) |editor| {
            for ([_]bool{ false, true }) |generating| {
                for ([_]usize{ 1, 30, 100 }) |width| {
                    var baseline = std.Io.Writer.Allocating.init(a);
                    defer baseline.deinit();
                    var actual = std.Io.Writer.Allocating.init(a);
                    defer actual.deinit();
                    widget.draw(&baseline.writer, width, th, view(widget.nativeMode(m.mode), .{ .running = 0, .total = 1 }, editor, generating));
                    widget.draw(&actual.writer, width, th, view(snapshot.mode, snapshot.agents, editor, generating));
                    try std.testing.expectEqualStrings(baseline.written(), actual.written());
                }
            }
        }
    }
    var other = try fx.open(server, "00112233445566778899aabf");
    defer other.close() catch unreachable;
    const isolated = try other.footerSnapshot(a);
    try std.testing.expectEqual(@as(usize, 0), isolated.agents.total);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, frontend.footerSnapshot(failing.allocator()));
    const kept = try frontend.footerSnapshot(a);
    var transcript = try cc.repl_transcript.Snapshot.read(a, fx.api, fx.runtime, fx.root, frontend.session().session_id, 1);
    defer transcript.deinit();
    try std.testing.expectEqual(@as(usize, 4), transcript.messages.len);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try frontend.close();
    try std.testing.expectEqual(sdk.protocol.PermissionMode.full_access, kept.mode);
    try std.testing.expectEqual(@as(usize, 1), kept.agents.total);
}

test "L2 REPL footer: notification reads observe an empty registry without consuming input or issuing requests" {
    const notify = try toolSse("n1", "PushNotification", .{ .message = "ready" });
    defer a.free(notify);
    var server = try harness.MockServer.startCassette(&.{ notify, answer }, 0);
    defer server.stop();
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var frontend = try fx.open(server, "00112233445566778899aac0");
    defer frontend.close() catch unreachable;
    fx.probe = frontend.session();
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 3;
    const result = try frontend.run(.{ .text = &.{"notify once"} }, options, &queue, .{});
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    try std.testing.expectEqual(@as(usize, 1), fx.notices);
    try std.testing.expect(!fx.probe_failed);
    try std.testing.expectEqual(@as(usize, 0), fx.during.?.agents.total);
    try std.testing.expectEqual(@as(usize, 0), fx.during.?.agents.running);
    try std.testing.expectEqual(sdk.protocol.PermissionMode.full_access, fx.during.?.mode);
    var transcript = try cc.repl_transcript.Snapshot.read(a, fx.api, fx.runtime, fx.root, frontend.session().session_id, 1);
    defer transcript.deinit();
    try std.testing.expectEqual(@as(usize, 4), transcript.messages.len);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
}

test "L2 REPL footer: hints keep precedence, native mode aliases, notice colors and the final column" {
    const th = cc.tui_theme.monochrome;
    var state = view(.default, .{ .running = 1, .total = 2 }, "", false);
    const vectors = [_]struct { editor: []const u8, generating: bool, expected: []const u8 }{
        .{ .editor = "", .generating = false, .expected = " ? for shortcuts · ← for agents" },
        .{ .editor = "", .generating = true, .expected = " esc to interrupt · ↓ to manage" },
        .{ .editor = "draft中文", .generating = false, .expected = "" },
        .{ .editor = "[Pasted text #1 +4 lines]", .generating = false, .expected = " paste again to expand" },
        .{ .editor = "one\ntwo", .generating = false, .expected = "  shift+⏎ to add a new line" },
    };
    for (vectors) |v| {
        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        state.editor = v.editor;
        state.generating = v.generating;
        widget.draw(&out.writer, 100, th, state);
        try std.testing.expectEqualStrings(v.expected, out.written());
    }
    try std.testing.expectEqual(widget.nativeMode(native.PermissionMode.default), widget.nativeMode(native.PermissionMode.prompt));
    try std.testing.expectEqual(widget.nativeMode(native.PermissionMode.bypass_permissions), widget.nativeMode(native.PermissionMode.bypass));
    state.exit_hint = "Press Ctrl+D again to exit 中文";
    state.mode = .full_access;
    state.notice = .{ .tone = .failure, .text = "MCP failed" };
    var exit = std.Io.Writer.Allocating.init(a);
    defer exit.deinit();
    widget.draw(&exit.writer, 100, th, state);
    try std.testing.expectEqualStrings(" Press Ctrl+D again to exit 中文", exit.written());
    state.exit_hint = null;
    state.editor = "draft";
    state.generating = false;
    state.mode = .default;
    const color = cc.tui_theme.select(.dark, .basic_16);
    var notice = std.Io.Writer.Allocating.init(a);
    defer notice.deinit();
    widget.draw(&notice.writer, 100, color, state);
    try std.testing.expect(std.mem.indexOf(u8, notice.written(), color.danger) != null);
    const expected_notice = try std.fmt.allocPrint(a, "{s}{s}{s} {s}MCP failed{s}", .{ color.dim, color.reset, color.dim, color.danger, color.reset });
    defer a.free(expected_notice);
    try std.testing.expectEqualStrings(expected_notice, notice.written());
    state.notice = null;
    state.editor = "";
    state.mode = .full_access;
    state.generating = true;
    for ([_]usize{ 0, 1, 2, 10, 30, 80 }) |width| {
        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        widget.draw(&out.writer, width, th, state);
        try std.testing.expect(cc.tui_term.displayWidth(out.written()) < @max(width, 1));
        try std.testing.expect(std.unicode.utf8ValidateSlice(out.written()));
    }
}
