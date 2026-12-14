const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const abi = @import("agentcore-abi");
const sdk = @import("agentcore-sdk");
const cc = @import("cc");
const state_root = @import("metacodes-base").util.state_root;
const history = cc.repl_loop.history_commands;
const wire = sdk.types;
const a = std.testing.allocator;

fn reply(comptime text: []const u8) []const u8 {
    return replyAfter("7", text);
}

fn replyAfter(comptime input_tokens: []const u8, comptime text: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":" ++ input_tokens ++ ",\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

fn toolSse(id: []const u8, name: []const u8, args: anytype) ![]u8 {
    const encoded = try std.json.Stringify.valueAlloc(a, args, .{});
    defer a.free(encoded);
    const quoted = try std.json.Stringify.valueAlloc(a, encoded, .{});
    defer a.free(quoted);
    return std.fmt.allocPrint(a, "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"tool\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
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
        self.api = try sdk.Api.discover();
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(try std.fs.path.join(scratch, &.{ self.root, "state" }));
        var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
        runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        runtime_config.settings = &settings;
        const tools = [_]wire.BytesViewV1{sdk.bytesView("TaskCreate")};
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

    fn open(self: *Fixture, server: *harness.MockServer, model: []const u8) !cc.repl_foreground.Frontend {
        return cc.repl_foreground.Frontend.open(a, self.api, self.runtime, .{
            .provider_kind_code = wire.PROVIDER_ANTHROPIC,
            .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
            .api_key = "key-first",
            .base_url = try server.urlOwned(self.arena.allocator()),
            .workspace_root = self.root,
            .workspace_home = self.root,
            .model = model,
            .allowed_tools = &.{"TaskCreate"},
            .new_session_id = "00112233445566778899aabb",
            .reload_hooks = false,
        }, .{ .ctx = self, .send = ignoreNotice });
    }

    fn ignoreNotice(_: *anyopaque, _: []const u8) void {}
};

fn options() wire.RunOptionsV1 {
    var value = std.mem.zeroes(wire.RunOptionsV1);
    value.struct_size = @sizeOf(wire.RunOptionsV1);
    value.max_turns = 2;
    return value;
}

fn runText(frontend: *cc.repl_foreground.Frontend, text: []const u8) !wire.RunResultV1 {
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
    return frontend.run(.{ .text = &.{text} }, options(), &queue, .{ .backend = &backend });
}

test "L2 REPL /edit drops the chosen prompt and everything after it, and the rerun's request carries only the earlier context and the new text" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{ reply("reply one"), reply("reply two"), reply("reply three") }, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    _ = try runText(&frontend, "prompt one");
    _ = try runText(&frontend, "prompt two");
    try std.testing.expectEqual(@as(u64, 4), frontend.session().message_count);

    const edit = try history.Edit.parse("3   prompt two, rewritten ");
    try std.testing.expectEqual(@as(u64, 3), edit.position);
    try std.testing.expectEqualStrings("prompt two, rewritten", edit.text);
    try history.rewind(frontend.session(), edit.position);
    try std.testing.expectEqual(@as(u64, 2), frontend.session().message_count);
    _ = try runText(&frontend, edit.text);

    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    const rerun = (server.requestAt(2) orelse return error.MissingRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, rerun, "prompt one") != null);
    try std.testing.expect(std.mem.indexOf(u8, rerun, "reply one") != null);
    try std.testing.expect(std.mem.indexOf(u8, rerun, "prompt two, rewritten") != null);
    try std.testing.expect(std.mem.indexOf(u8, rerun, "\"prompt two\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, rerun, "reply two") == null);
    try std.testing.expectEqual(@as(u64, 4), frontend.session().message_count);
}

test "L2 REPL /edit refusals change nothing and say why in the CLI's words" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply("only reply")}, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    _ = try runText(&frontend, "only prompt");

    try std.testing.expectError(error.MissingEditText, history.Edit.parse("3"));
    try std.testing.expectError(error.InvalidPosition, history.Edit.parse("zero text"));
    try std.testing.expectError(error.PositionOutOfRange, cc.session_service.EditArgs.parse("0 text"));
    try std.testing.expectError(error.PositionOutOfRange, cc.session_service.EditArgs.parse("18446744073709551616 text"));
    try std.testing.expectError(error.InvalidPosition, cc.session_service.EditArgs.parse("-1 text"));
    try std.testing.expectError(error.InvalidPosition, history.Edit.parse("0 text"));
    try std.testing.expectError(error.NotUserMessage, history.rewind(frontend.session(), 2));
    try std.testing.expectError(error.PositionOutOfRange, history.rewind(frontend.session(), 9));
    try std.testing.expectEqualStrings(cc.session_service.EDIT_USAGE, history.editRefusal(error.MissingEditText));
    inline for (.{ error.InvalidPosition, error.PositionOutOfRange, error.NotUserMessage, error.PositionCompacted }) |err| {
        try std.testing.expectEqualStrings(cc.session_service.editRefusal(err), history.editRefusal(err));
    }
    try std.testing.expectEqual(@as(u64, 2), frontend.session().message_count);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2 REPL /compact on a short history reports no change and sends nothing to the provider" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply("only reply")}, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    _ = try runText(&frontend, "only prompt");
    const outcome = try history.compact(frontend.session(), 1);
    try std.testing.expect(outcome == .no_change);
    try std.testing.expect(outcome.no_change.window_tokens > 0);
    try std.testing.expectEqual(outcome.no_change.window_tokens / 2, outcome.no_change.manual_compact_threshold);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    try std.testing.expectEqual(@as(u64, 2), frontend.session().message_count);
}

test "L2 REPL /compact waiting on the model's summary stops when the user interrupts, and says nothing changed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var bodies: [8][]const u8 = undefined;
    for (&bodies) |*body| body.* = replyAfter("150000", "ok");
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "compact-model");
    defer frontend.close() catch unreachable;
    const old_context = [_]u8{'A'} ** 8192;
    _ = try runText(&frontend, &old_context);
    for (0..5) |_| _ = try runText(&frontend, "recent context");
    const before = frontend.session().message_count;

    server.gateNextResponse();
    var job = history.Compaction.begin(frontend.session());
    try std.testing.expectEqual(frontend.session().last_compact_id + 1, job.operation_id);
    const worker = try std.Thread.spawn(.{}, history.Compaction.run, .{&job});
    var joined = false;
    defer if (!joined) {
        server.releaseGatedResponse();
        worker.join();
    };
    try server.waitUntilResponseGated();
    try std.testing.expect(!job.finished());
    job.abort();
    server.releaseGatedResponse();
    worker.join();
    joined = true;
    try std.testing.expect(job.finished());
    try std.testing.expect((try job.outcome) == .aborted);
    try std.testing.expectEqual(before, frontend.session().message_count);
}

test "L2 REPL /compact below its threshold and /status say how full the context is" {
    var buf: [512]u8 = undefined;
    const reading: cc.abi_session.ContextReading = .{ .estimated_tokens = 36_200, .window_tokens = 200_000, .manual_compact_threshold = 100_000 };
    var w: std.Io.Writer = .fixed(&buf);
    try history.writeNoChange(&w, 12, reading);
    try std.testing.expectEqualStrings("Nothing to compact: 12 messages use about 36.2K of 200.0K tokens, and /compact acts past 100.0K. Nearer the limit, metacodes compacts on its own and keeps a summary.\n", w.buffered());
    w = .fixed(&buf);
    try history.writeNoChange(&w, 0, .{});
    try std.testing.expectEqualStrings("Nothing to compact: 0 messages.\n", w.buffered());
    w = .fixed(&buf);
    try history.writeContextLine(&w, reading);
    try std.testing.expectEqualStrings("  Context:     about 36.2K of 200.0K tokens (18%)\n", w.buffered());
}
