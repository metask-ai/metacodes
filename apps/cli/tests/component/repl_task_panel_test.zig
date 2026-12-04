const std = @import("std");
const cc = @import("cc");
const sdk = @import("agentcore-sdk");
const abi = @import("agentcore-abi");
const harness = @import("harness");
const state_root = @import("metacodes-base").util.state_root;
const time = @import("metacodes-base").util.time;
const native = @import("test_core").core_task_store;
const panel = cc.repl_loop.task_panel;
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
    during: ?panel.Snapshot = null,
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
        const tools = [_]wire.BytesViewV1{ sdk.bytesView("TaskCreate"), sdk.bytesView("TaskUpdate"), sdk.bytesView("PushNotification") };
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
            .allowed_tools = &.{ "TaskCreate", "TaskUpdate", "PushNotification" },
            .new_session_id = id,
            .reload_hooks = false,
            .callback_flags = wire.CALLBACK_FLAGS_ALL,
        }, .{ .ctx = self, .send = notice });
    }

    fn notice(ctx: *anyopaque, _: []const u8) void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.notices += 1;
        self.during = panel.Snapshot.read(a, self.probe orelse return) catch {
            self.probe_failed = true;
            return;
        };
    }
};

fn run(frontend: *cc.repl_foreground.Frontend) !void {
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 12;
    const result = try frontend.run(.{ .text = &.{"plan the work"} }, options, &queue, .{});
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
}

test "L2 REPL task panel: real task transitions preserve native rows, folding, TTL and UTF-8 bytes" {
    const bodies = [_][]u8{
        try toolSse("c1", "TaskCreate", .{ .subject = "pending中文abcdefghijklmnopqrstuvwxyz", .description = "first" }),
        try toolSse("c2", "TaskCreate", .{ .subject = "active subject", .description = "second", .activeForm = "working中文" }),
        try toolSse("u2", "TaskUpdate", .{ .taskId = "2", .status = "in_progress" }),
        try toolSse("c3", "TaskCreate", .{ .subject = "finished", .description = "third" }),
        try toolSse("u3", "TaskUpdate", .{ .taskId = "3", .status = "completed" }),
        try toolSse("c4", "TaskCreate", .{ .subject = "deleted", .description = "fourth" }),
        try toolSse("u4", "TaskUpdate", .{ .taskId = "4", .status = "deleted" }),
    };
    defer for (bodies) |body| a.free(body);
    var responses: [8][]const u8 = undefined;
    for (bodies, 0..) |body, i| responses[i] = body;
    responses[7] = answer;
    var server = try harness.MockServer.startCassette(&responses, 0);
    defer server.stop();
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var frontend = try fx.open(server, "00112233445566778899aabb");
    defer frontend.close() catch unreachable;
    const session = frontend.session();
    var empty = try panel.Snapshot.read(a, session);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.tasks.len);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    try run(&frontend);
    var snapshot = try panel.Snapshot.read(a, session);
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(usize, 3), snapshot.tasks.len);
    try std.testing.expectEqual(@as(usize, 8), server.requestCount());

    var store = native.TaskStore.init(a);
    defer store.deinit();
    _ = try store.create("pending中文abcdefghijklmnopqrstuvwxyz", "first", null);
    _ = try store.create("active subject", "second", "working中文");
    try store.updateStatus("2", .in_progress);
    _ = try store.create("finished", "third", null);
    try store.updateStatus("3", .completed);
    _ = try store.create("deleted", "fourth", null);
    try store.updateStatus("4", .deleted);
    const now = @max(time.nowMs(), @max(store.get("3").?.completed_ms, snapshot.tasks[2].completed_ms));
    const th = cc.tui_theme.select(.dark, .basic_16);
    for ([_]i64{ now, now + 30_001 }) |at| {
        for ([_]u16{ 0, 1, 2, 3, 12 }) |height| {
            for ([_]usize{ 8, 20, 80 }) |width| {
                for ([_]bool{ false, true }) |unicode| {
                    var expected = std.Io.Writer.Allocating.init(a);
                    defer expected.deinit();
                    var actual = std.Io.Writer.Allocating.init(a);
                    defer actual.deinit();
                    const rows = panel.widget.draw(&expected.writer, store.tasks.items, at, height, width, th, unicode);
                    try std.testing.expectEqual(rows, snapshot.draw(&actual.writer, at, height, width, th, unicode));
                    try std.testing.expectEqualStrings(expected.written(), actual.written());
                }
            }
        }
    }
    var golden = std.Io.Writer.Allocating.init(a);
    defer golden.deinit();
    try std.testing.expectEqual(@as(u16, 1), snapshot.draw(&golden.writer, now, 1, 80, th, true));
    const expected_line = try std.fmt.allocPrint(a, "\x1b[2K  {s}◼{s} working中文\r\n", .{ th.warn, th.reset });
    defer a.free(expected_line);
    try std.testing.expectEqualStrings(expected_line, golden.written());
    var transcript = try cc.repl_transcript.Snapshot.read(a, fx.api, fx.runtime, fx.root, session.session_id, 1);
    defer transcript.deinit();
    try std.testing.expectEqual(@as(usize, 16), transcript.messages.len);
    try std.testing.expectEqual(@as(usize, 8), server.requestCount());
}

test "L2 REPL task panel: notification reads stay scoped and owned snapshots survive Session close" {
    const create = try toolSse("c1", "TaskCreate", .{ .subject = "owned \"quoted\" \\ 中文", .description = "retain", .activeForm = "working" });
    defer a.free(create);
    const notify = try toolSse("n1", "PushNotification", .{ .message = "task ready" });
    defer a.free(notify);
    var server = try harness.MockServer.startCassette(&.{ create, notify, answer }, 0);
    defer server.stop();
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var frontend = try fx.open(server, "00112233445566778899aabc");
    defer frontend.close() catch unreachable;
    const session = frontend.session();
    fx.probe = session;
    defer if (fx.during) |*snapshot| snapshot.deinit();
    try run(&frontend);
    try std.testing.expectEqual(@as(usize, 1), fx.notices);
    try std.testing.expect(!fx.probe_failed);
    try std.testing.expectEqual(@as(usize, 1), fx.during.?.tasks.len);
    try std.testing.expectEqualStrings("owned \"quoted\" \\ 中文", fx.during.?.tasks[0].subject);
    var second = try fx.open(server, "00112233445566778899aabd");
    defer second.close() catch unreachable;
    var isolated = try panel.Snapshot.read(a, second.session());
    defer isolated.deinit();
    try std.testing.expectEqual(@as(usize, 0), isolated.tasks.len);
    var snapshot = try panel.Snapshot.read(a, session);
    defer snapshot.deinit();
    var transcript = try cc.repl_transcript.Snapshot.read(a, fx.api, fx.runtime, fx.root, session.session_id, 1);
    defer transcript.deinit();
    try std.testing.expectEqual(@as(usize, 6), transcript.messages.len);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, panel.Snapshot.read(failing.allocator(), session));
    fx.probe = null;
    try frontend.close();
    try std.testing.expectEqualStrings("owned \"quoted\" \\ 中文", snapshot.tasks[0].subject);
    try std.testing.expectEqualStrings("working", snapshot.tasks[0].active_form.?);
    try std.testing.expectEqualStrings(snapshot.tasks[0].subject, fx.during.?.tasks[0].subject);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
}
