const std = @import("std");
const ppaths = @import("platform").paths;
const sync = @import("platform").sync;
const platform_thread = @import("platform").thread;
const harness = @import("harness");
const cc = @import("test_core");

const testing = std.testing;
const AutoTitleRunner = cc.session_autotitle_runner.AutoTitleRunner;
const TitleUpdate = cc.session_autotitle_runner.TitleUpdate;
const UpdateSink = cc.session_autotitle_runner.UpdateSink;
const StartOptions = cc.session_autotitle_runner.StartOptions;

const NoopSink = struct {
    fn emit(_: *anyopaque, _: cc.session_id.SessionId, _: u64, _: cc.ui_event.CoreEvent) bool {
        return true;
    }
};

fn anthropicSse(allocator: std.mem.Allocator, text: []const u8, input_tokens: u64, output_tokens: u64) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{{\"input_tokens\":{d},\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"text\",\"text\":\"\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"text_delta\",\"text\":\"{s}\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"end_turn\"}},\"usage\":{{\"output_tokens\":{d}}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{ input_tokens, text, output_tokens },
    );
}

fn anthropicThinkingThenTextSse(allocator: std.mem.Allocator, thinking_text: []const u8, title_text: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_2\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{{\"input_tokens\":120,\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"thinking\",\"thinking\":\"\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"thinking_delta\",\"thinking\":\"{s}\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{{\"type\":\"text\",\"text\":\"\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{{\"type\":\"text_delta\",\"text\":\"{s}\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":1}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"end_turn\"}},\"usage\":{{\"output_tokens\":16}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{ thinking_text, title_text },
    );
}

fn anthropicToolUseSse(allocator: std.mem.Allocator, input_tokens: u64, output_tokens: u64) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_tu\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{{\"input_tokens\":{d},\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"Read\",\"input\":{{}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{{\\\"file_path\\\":\\\"missing.txt\\\"}}\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":{d}}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{ input_tokens, output_tokens },
    );
}

fn subdir(tmp: *testing.TmpDir, name: []const u8, buf: []u8) ![]const u8 {
    try tmp.dir.createDirPath(testing.io, name);
    var sub = try tmp.dir.openDir(testing.io, name, .{});
    defer sub.close(testing.io);
    const len = try sub.realPath(testing.io, buf);
    return buf[0..len];
}

const WorkspaceFixture = struct {
    tmp: testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    home_buf: [std.fs.max_path_bytes]u8 = undefined,
    state_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    home: []const u8 = "",
    state: []const u8 = "",

    fn init(self: *WorkspaceFixture) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.root = try subdir(&self.tmp, "work", &self.root_buf);
        self.home = try subdir(&self.tmp, "home", &self.home_buf);
        self.state = try subdir(&self.tmp, "state", &self.state_buf);
    }

    fn deinit(self: *WorkspaceFixture) void {
        self.tmp.cleanup();
    }

    fn config(self: *const WorkspaceFixture) cc.workspace_policy.Config {
        return .{
            .root = self.root,
            .home = self.home,
            .state_root = self.state,
        };
    }

    fn writeConfigJson(self: *const WorkspaceFixture, contents: []const u8) !void {
        const path = try std.fs.path.join(testing.allocator, &.{ self.state, "config.json" });
        defer testing.allocator.free(path);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = contents });
    }
};

const SavedEnv = struct {
    name: []const u8,
    previous: ?[]u8,

    fn save(allocator: std.mem.Allocator, name: []const u8) !SavedEnv {
        var buf: [256]u8 = undefined;
        const prev: ?[]u8 = switch (ppaths.envRaw(name, &buf)) {
            .value => |v| try allocator.dupe(u8, v),
            .empty => try allocator.dupe(u8, ""),
            .unset, .too_long => null,
        };
        return .{ .name = name, .previous = prev };
    }

    fn restore(self: SavedEnv, allocator: std.mem.Allocator) void {
        defer if (self.previous) |p| allocator.free(p);
        ppaths.setEnvUtf8(self.name, self.previous) catch {};
    }
};

fn isTitleRequestBody(body: []const u8) bool {
    return std.mem.indexOf(u8, body, "Generate a concise session title summarizing the user's task.") != null;
}

fn waitForRequestCount(server: *harness.MockServer, target: usize, timeout_ms: i64) !void {
    const start = cc.util_time.nowMs();
    while (server.requestCount() < target) {
        if (cc.util_time.nowMs() - start > timeout_ms) return error.TestTimedOut;
        std.atomic.spinLoopHint();
    }
}

fn waitForFlag(flag: *const std.atomic.Value(bool), timeout_ms: i64) !void {
    const start = cc.util_time.nowMs();
    while (!flag.load(.acquire)) {
        if (cc.util_time.nowMs() - start > timeout_ms) return error.TestTimedOut;
        std.atomic.spinLoopHint();
    }
}

const CapturedSink = struct {
    mutex: sync.Mutex = .{},
    count: usize = 0,
    last_title: ?[]u8 = null,
    last_source: ?cc.session_query.TitleSource = null,
    last_cost: f64 = 0,
    allocator: std.mem.Allocator,

    fn deinit(self: *CapturedSink) void {
        if (self.last_title) |t| self.allocator.free(t);
    }

    fn notify(raw: *anyopaque, update: *const TitleUpdate) void {
        const self: *CapturedSink = @ptrCast(@alignCast(raw));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.count += 1;
        if (self.last_title) |old| self.allocator.free(old);
        self.last_title = self.allocator.dupe(u8, update.title) catch null;
        self.last_source = update.title_source;
        if (update.usage) |u| self.last_cost = u.cost_usd;
    }

    fn sink(self: *CapturedSink) UpdateSink {
        return .{ .ctx = @ptrCast(self), .notifyFn = notify };
    }
};

test "T3: effectiveTitle priority, empty rename fallback, display_label recomputation, and flush preservation" {
    const a = testing.allocator;

    const e_user = cc.session_query.effectiveTitle("User Name", "AI Name", "Raw guess");
    try testing.expectEqualStrings("User Name", e_user.text);
    try testing.expectEqual(cc.session_query.TitleSource.user, e_user.source);

    const e_auto = cc.session_query.effectiveTitle("", "AI Name", "Raw guess");
    try testing.expectEqualStrings("AI Name", e_auto.text);
    try testing.expectEqual(cc.session_query.TitleSource.auto, e_auto.source);

    const e_guess = cc.session_query.effectiveTitle("", "", "Raw guess");
    try testing.expectEqualStrings("Raw guess", e_guess.text);
    try testing.expectEqual(cc.session_query.TitleSource.guess, e_guess.source);

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    var conv = cc.conversation.Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "Initial verbose user prompt for guess");
    try conv.appendText(.assistant, "Initial assistant answer");

    const sid = cc.transcript.genSessionId();
    var writer = try cc.transcript.Writer.init(a, ws.root, .{ .path = ws.state }, "claude-sonnet-4-6", sid);
    defer writer.deinit();
    const dir = try a.dupe(u8, writer.dir);
    defer a.free(dir);

    writer.flush(&conv);
    try testing.expect(try writer.writeAutoTitle("Fix Zig Test Timeout"));

    try conv.appendText(.user, "Follow-up turn");
    try conv.appendText(.assistant, "Follow-up reply");
    writer.flush(&conv);

    const meta1 = try cc.transcript.readSessionMeta(dir, a);
    defer meta1.deinit(a);
    try testing.expectEqualStrings("Fix Zig Test Timeout", meta1.auto_title);
    try testing.expectEqualStrings("", meta1.custom_title);

    try writer.rename("My Manual Title");
    const meta2 = try cc.transcript.readSessionMeta(dir, a);
    defer meta2.deinit(a);
    try testing.expectEqualStrings("My Manual Title", meta2.custom_title);
    try testing.expectEqualStrings("Fix Zig Test Timeout", meta2.auto_title);

    try writer.rename("");
    const meta3 = try cc.transcript.readSessionMeta(dir, a);
    defer meta3.deinit(a);
    const after_clear = cc.session_query.effectiveTitle(meta3.custom_title, meta3.auto_title, meta3.title_guess);
    try testing.expectEqualStrings("Fix Zig Test Timeout", after_clear.text);
    try testing.expectEqual(cc.session_query.TitleSource.auto, after_clear.source);

    const entries = [_]cc.transcript.SessionListEntry{
        .{
            .id = "000001a287d8000000000001",
            .path = "/a",
            .title = "raw 1",
            .title_guess = "raw 1",
            .auto_title = "Duplicate Auto Title",
            .custom_title = "",
            .model = "claude-sonnet-4-6",
            .message_count = 2,
            .last_modified_ns = 1_700_000_000_000_000_000,
            .created_at_ms = 1_700_000_000_000,
            .writer_product = "metacodes",
            .creator_product = "metacodes",
        },
        .{
            .id = "000001a287d8000000000002",
            .path = "/b",
            .title = "raw 2",
            .title_guess = "raw 2",
            .auto_title = "Duplicate Auto Title",
            .custom_title = "",
            .model = "claude-sonnet-4-6",
            .message_count = 2,
            .last_modified_ns = 1_700_000_060_000_000_000,
            .created_at_ms = 1_700_000_060_000,
            .writer_product = "metacodes",
            .creator_product = "metacodes",
        },
    };
    const labels = try cc.session_query.computeDisplayLabels(a, &entries, false, .{
        .now_unix_seconds = 1_700_000_120,
        .fixed_offset_minutes = 0,
    });
    defer cc.session_query.freeDisplayLabels(a, labels);
    try testing.expectEqual(@as(usize, 2), labels.len);
    try testing.expect(labels[0].has_time_suffix);
    try testing.expect(labels[1].has_time_suffix);
    try testing.expect(std.mem.startsWith(u8, labels[0].display_label, "Duplicate Auto Title"));
    try testing.expect(!std.mem.eql(u8, labels[0].display_label, labels[1].display_label));
    try testing.expectEqual(cc.session_query.TitleSource.auto, labels[0].title_source);
}

test "T4: end-to-end English and Chinese auto-title with isolated prompt, max_tokens=64, catalog Haiku selection, thinking-exempt 256B stream cap, and live notification" {
    const a = testing.allocator;
    const saved_env = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_env.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    const turn1_en = try anthropicSse(a, "I checked the failing CI logs and found a socket timeout.", 50, 20);
    defer a.free(turn1_en);
    const title_en = try anthropicSse(a, "Title: \\\"Debug CI Socket Timeout.\\\"", 40, 8);
    defer a.free(title_en);
    const bodies_en = [_][]const u8{ turn1_en, title_en };
    var server_en = try harness.MockServer.startCassette(&bodies_en, 0);
    defer server_en.stop();
    const url_en = try server_en.urlOwned(a);
    defer a.free(url_en);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;

    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .provider_id = "metask",
        .api_key = "test-key",
        .model = "claude-sonnet-4-6",
        .base_url = url_en,
        .workspace = ws.config(),
        .allowed_tools = &.{},
    });
    defer session.destroy() catch unreachable;

    var cat = cc.api_catalog.Catalog.init(a);
    try cat.entries.append(a, .{
        .model_id = try a.dupe(u8, cc.session_autotitle.METASK_HAIKU_MODEL_ID),
        .max_tokens = 8192,
        .max_input_tokens = 200_000,
        .messages = true,
    });
    try session.setModelCatalog(cat);

    var sink_state: u8 = 0;
    const run1 = try session.runText(1, "Please help me debug why our CI socket times out on Windows.", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    try testing.expectEqual(cc.agent_loop.StopReason.end_turn, run1.stop_reason);

    var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
    defer writer.deinit();
    {
        var lease = try session.snapshotCommitted();
        defer lease.deinit();
        writer.flush(lease.conversation);
    }

    var runner = AutoTitleRunner.init(a);
    defer runner.deinit();
    var captured = CapturedSink{ .allocator = a };
    defer captured.deinit();

    const started = runner.maybeStartAfterRun(session, &writer, run1.stop_reason, .{
        .tty_skip_model_override = false,
        .update_sink = captured.sink(),
    });
    try testing.expect(started);
    runner.waitIdle();

    try testing.expectEqual(@as(usize, 2), server_en.requestCount());
    const req_title = (server_en.requestAt(1) orelse return error.NoRequestCaptured).body();
    try testing.expect(isTitleRequestBody(req_title));
    try testing.expect(std.mem.indexOf(u8, req_title, "\"model\":\"claude-sonnet-4-6\"") != null);
    try testing.expect(std.mem.indexOf(u8, req_title, cc.session_autotitle.METASK_HAIKU_MODEL_ID) == null);
    try testing.expect(std.mem.indexOf(u8, req_title, "\"max_tokens\":64") != null);
    try testing.expect(std.mem.indexOf(u8, req_title, "\"tools\":") == null);

    const meta = try cc.transcript.readSessionMeta(writer.dir, a);
    defer meta.deinit(a);
    try testing.expectEqualStrings("Debug CI Socket Timeout", meta.auto_title);

    try testing.expectEqual(@as(usize, 1), captured.count);
    try testing.expectEqualStrings("Debug CI Socket Timeout", captured.last_title.?);
    try testing.expectEqual(cc.session_query.TitleSource.auto, captured.last_source.?);
    try testing.expect(captured.last_cost > 0);

    const pending = runner.takePendingUpdate().?;
    defer pending.deinit(a);
    try testing.expectEqualStrings("Debug CI Socket Timeout", pending.title);
    try testing.expectEqual(cc.session_query.TitleSource.auto, pending.title_source);
    try testing.expect(pending.usage != null);

    var thinking_1k: [1024]u8 = undefined;
    @memset(&thinking_1k, 'x');
    const turn1_zh = try anthropicSse(a, "我定位到 Windows 上 Zig 测试偶尔超时的原因了。", 60, 20);
    defer a.free(turn1_zh);
    const title_zh = try anthropicThinkingThenTextSse(a, &thinking_1k, "标题：《排查 Windows Zig 测试超时》。");
    defer a.free(title_zh);
    const bodies_zh = [_][]const u8{ turn1_zh, title_zh };
    var server_zh = try harness.MockServer.startCassette(&bodies_zh, 0);
    defer server_zh.stop();
    const url_zh = try server_zh.urlOwned(a);
    defer a.free(url_zh);

    const session_zh = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .provider_id = "metask",
        .api_key = "test-key",
        .model = "claude-sonnet-4-6",
        .base_url = url_zh,
        .workspace = ws.config(),
        .allowed_tools = &.{},
    });
    defer session_zh.destroy() catch unreachable;

    const run_zh = try session_zh.runText(1, "帮我看看为什么这个 zig 测试在 Windows 上偶尔超时", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    var writer_zh = try cc.transcript.Writer.init(a, session_zh.workspace.root, session_zh.workspace.stateRoot(), session_zh.model, session_zh.session_id);
    defer writer_zh.deinit();
    {
        var lease = try session_zh.snapshotCommitted();
        defer lease.deinit();
        writer_zh.flush(lease.conversation);
    }

    var runner_zh = AutoTitleRunner.init(a);
    defer runner_zh.deinit();
    try testing.expect(runner_zh.maybeStartAfterRun(session_zh, &writer_zh, run_zh.stop_reason, .{
        .tty_skip_model_override = false,
    }));
    runner_zh.waitIdle();

    const meta_zh = try cc.transcript.readSessionMeta(writer_zh.dir, a);
    defer meta_zh.deinit(a);
    try testing.expectEqualStrings("排查 Windows Zig 测试超时", meta_zh.auto_title);
}

test "T5: HTTP 500, 401, and empty stream silently fall back to title_guess without polluting last_model_error or Turn 2" {
    const a = testing.allocator;
    const saved_env = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_env.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    const cases = [_]struct {
        status: []const u8,
        body: []const u8,
    }{
        .{ .status = "HTTP/1.1 500 Internal Server Error", .body = "{\"error\":{\"message\":\"boom\"}}" },
        .{ .status = "HTTP/1.1 401 Unauthorized", .body = "{\"error\":{\"message\":\"denied\"}}" },
        .{
            .status = "HTTP/1.1 200 OK",
            .body = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":0}}}\n\n" ++
                "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":0}}\n\n" ++
                "data: {\"type\":\"message_stop\"}\n\n",
        },
    };

    for (cases) |c| {
        var ws: WorkspaceFixture = undefined;
        try ws.init();
        defer ws.deinit();

        const turn1 = try anthropicSse(a, "Turn 1 answer", 20, 10);
        defer a.free(turn1);
        const turn2 = try anthropicSse(a, "Turn 2 answer", 30, 10);
        defer a.free(turn2);

        const bodies = [_][]const u8{ turn1, c.body, turn2 };
        const statuses = [_][]const u8{ "HTTP/1.1 200 OK", c.status, "HTTP/1.1 200 OK" };
        var server = try harness.MockServer.startHttpCassette(&bodies, &statuses);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
        defer runtime.destroy() catch unreachable;
        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .provider_id = "metask",
            .api_key = "test-key",
            .model = "claude-sonnet-4-6",
            .base_url = url,
            .workspace = ws.config(),
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;

        var sink_state: u8 = 0;
        const r1 = try session.runText(1, "Investigate flaky parser test", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        defer writer.deinit();
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }

        var runner = AutoTitleRunner.init(a);
        defer runner.deinit();
        try testing.expect(runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
            .tty_skip_model_override = false,
        }));
        runner.waitIdle();

        try testing.expect(session.last_model_error == null);
        const meta = try cc.transcript.readSessionMeta(writer.dir, a);
        defer meta.deinit(a);
        try testing.expectEqualStrings("", meta.auto_title);
        try testing.expectEqualStrings("Investigate flaky parser test", meta.title_guess);
        try testing.expect(runner.takePendingUpdate() == null);

        const r2 = try session.runText(2, "Next question", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        try testing.expectEqual(cc.agent_loop.StopReason.end_turn, r2.stop_reason);
    }
}

fn anthropicTitleStopSse(allocator: std.mem.Allocator, stop_reason: ?[]const u8) ![]u8 {
    const delta = if (stop_reason) |sr|
        try std.fmt.allocPrint(allocator, "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\"}},\"usage\":{{\"output_tokens\":7}}}}\n\n", .{sr})
    else
        try allocator.dupe(u8, "");
    defer allocator.free(delta);
    return std.fmt.allocPrint(
        allocator,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_t\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{{\"input_tokens\":50,\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"text\",\"text\":\"\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"text_delta\",\"text\":\"Flaky Parser Investigation\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "{s}" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{delta},
    );
}

test "T11: a title response that stops on refusal, content filter, truncation, pause, or an incomplete stream falls back to title_guess and still debits its cost" {
    const a = testing.allocator;
    const saved_env = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_env.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    const cases = [_]struct {
        stop_reason: ?[]const u8,
        adopted: bool,
    }{
        .{ .stop_reason = "end_turn", .adopted = true },
        .{ .stop_reason = "stop_sequence", .adopted = true },
        .{ .stop_reason = "refusal", .adopted = false },
        .{ .stop_reason = "content_filter", .adopted = false },
        .{ .stop_reason = "max_tokens", .adopted = false },
        .{ .stop_reason = "model_context_window_exceeded", .adopted = false },
        .{ .stop_reason = "pause_turn", .adopted = false },
        .{ .stop_reason = null, .adopted = false },
    };

    for (cases) |c| {
        var ws: WorkspaceFixture = undefined;
        try ws.init();
        defer ws.deinit();

        const turn1 = try anthropicSse(a, "Turn 1 answer", 20, 10);
        defer a.free(turn1);
        const title_body = try anthropicTitleStopSse(a, c.stop_reason);
        defer a.free(title_body);

        const bodies = [_][]const u8{ turn1, title_body };
        var server = try harness.MockServer.startCassette(&bodies, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
        defer runtime.destroy() catch unreachable;
        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .provider_id = "metask",
            .api_key = "test-key",
            .model = "claude-sonnet-4-6",
            .base_url = url,
            .workspace = ws.config(),
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;

        var sink_state: u8 = 0;
        const r1 = try session.runText(1, "Investigate flaky parser test", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        defer writer.deinit();
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }

        var runner = AutoTitleRunner.init(a);
        defer runner.deinit();
        try testing.expect(runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
            .tty_skip_model_override = false,
        }));
        runner.waitIdle();

        try testing.expectEqual(@as(usize, 2), server.requestCount());
        const meta = try cc.transcript.readSessionMeta(writer.dir, a);
        defer meta.deinit(a);
        try testing.expectEqualStrings("Investigate flaky parser test", meta.title_guess);
        const cost = session.sideChannelCostSnapshot();
        try testing.expectEqual(@as(u64, 1), cost.request_count);
        if (c.stop_reason != null) {
            const expected_cost = cc.session_autotitle.computeActualCostUsd("claude-sonnet-4-6", 50, 7, 0, 0);
            try testing.expectApproxEqAbs(expected_cost, cost.total_usd, 1e-9);
        } else {
            try testing.expect(cost.total_usd > 0);
        }
        if (c.adopted) {
            try testing.expectEqualStrings("Flaky Parser Investigation", meta.auto_title);
            const update = runner.takePendingUpdate() orelse return error.TestExpectedTitleUpdate;
            update.deinit(a);
        } else {
            try testing.expectEqualStrings("", meta.auto_title);
            try testing.expect(runner.takePendingUpdate() == null);
        }
    }
}

fn geminiSse(allocator: std.mem.Allocator, text: []const u8, finish_reason: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "data: {{\"candidates\":[{{\"content\":{{\"role\":\"model\",\"parts\":[{{\"text\":\"{s}\"}}]}},\"finishReason\":\"{s}\"}}],\"usageMetadata\":{{\"promptTokenCount\":40,\"candidatesTokenCount\":6}}}}\n\n",
        .{ text, finish_reason },
    );
}

test "T11: a Gemini title response that stops on a malformed function call or a safety block falls back to title_guess and still debits its cost" {
    const a = testing.allocator;
    const saved_env = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_env.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    const cases = [_]struct {
        finish_reason: []const u8,
        adopted: bool,
    }{
        .{ .finish_reason = "STOP", .adopted = true },
        .{ .finish_reason = "MALFORMED_FUNCTION_CALL", .adopted = false },
        .{ .finish_reason = "SAFETY", .adopted = false },
        .{ .finish_reason = "MAX_TOKENS", .adopted = false },
    };

    for (cases) |c| {
        var ws: WorkspaceFixture = undefined;
        try ws.init();
        defer ws.deinit();

        const turn1 = try geminiSse(a, "Turn 1 answer", "STOP");
        defer a.free(turn1);
        const title_body = try geminiSse(a, "Flaky Parser Investigation", c.finish_reason);
        defer a.free(title_body);

        const bodies = [_][]const u8{ turn1, title_body };
        var server = try harness.MockServer.startCassette(&bodies, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
        defer runtime.destroy() catch unreachable;
        const session = try runtime.createSession(.{
            .provider_kind = .gemini,
            .provider_id = "gemini",
            .api_key = "test-key",
            .model = "gemini-3.8-flash",
            .base_url = url,
            .workspace = ws.config(),
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;

        var sink_state: u8 = 0;
        const r1 = try session.runText(1, "Investigate flaky parser test", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        try testing.expectEqual(cc.agent_loop.StopReason.end_turn, r1.stop_reason);
        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        defer writer.deinit();
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }

        var runner = AutoTitleRunner.init(a);
        defer runner.deinit();
        try testing.expect(runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
            .tty_skip_model_override = false,
        }));
        runner.waitIdle();

        try testing.expectEqual(@as(usize, 2), server.requestCount());
        const meta = try cc.transcript.readSessionMeta(writer.dir, a);
        defer meta.deinit(a);
        try testing.expectEqualStrings("Investigate flaky parser test", meta.title_guess);
        const cost = session.sideChannelCostSnapshot();
        try testing.expectEqual(@as(u64, 1), cost.request_count);
        try testing.expect(cost.input_tokens > 0);
        if (c.adopted) {
            try testing.expectEqualStrings("Flaky Parser Investigation", meta.auto_title);
            const update = runner.takePendingUpdate() orelse return error.TestExpectedTitleUpdate;
            update.deinit(a);
        } else {
            try testing.expectEqualStrings("", meta.auto_title);
            try testing.expect(runner.takePendingUpdate() == null);
        }
    }
}

const ConnectGate = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),

    fn run(ctx: *anyopaque) void {
        const self: *ConnectGate = @ptrCast(@alignCast(ctx));
        self.entered.store(true, .release);
        while (!self.release.load(.acquire)) std.Thread.yield() catch {};
    }
};

test "T12: a vendor switch that lands between the end of the reply and the title request keeps the title request on the old vendor's key and endpoint" {
    const a = testing.allocator;
    const saved_env = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_env.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    const turn1 = try anthropicSse(a, "Turn 1 answer", 40, 15);
    defer a.free(turn1);
    const title_body = try anthropicSse(a, "Vendor Switch Title", 30, 8);
    defer a.free(title_body);
    const old_bodies = [_][]const u8{ turn1, title_body };
    var old_server = try harness.MockServer.startCassette(&old_bodies, 0);
    defer old_server.stop();
    const old_url = try old_server.urlOwned(a);
    defer a.free(old_url);
    const new_bodies = [_][]const u8{title_body};
    var new_server = try harness.MockServer.startCassette(&new_bodies, 0);
    defer new_server.stop();
    const new_url = try new_server.urlOwned(a);
    defer a.free(new_url);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .provider_id = "metask",
        .api_key = "old-vendor-key-1111",
        .model = "claude-sonnet-4-6",
        .base_url = old_url,
        .workspace = ws.config(),
        .allowed_tools = &.{},
    });
    defer session.destroy() catch unreachable;

    var sink_state: u8 = 0;
    const r1 = try session.runText(1, "Investigate flaky parser test", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    try testing.expectEqual(cc.agent_loop.StopReason.end_turn, r1.stop_reason);
    var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
    defer writer.deinit();
    {
        var lease = try session.snapshotCommitted();
        defer lease.deinit();
        writer.flush(lease.conversation);
    }

    var gate = ConnectGate{};
    var runner = AutoTitleRunner.init(a);
    defer runner.deinit();
    try testing.expect(runner.maybeStartAfterRunForTest(session, &writer, r1.stop_reason, .{
        .base = .{ .tty_skip_model_override = false },
        .before_connect_hook = .{ .ctx = &gate, .runFn = ConnectGate.run },
    }));
    {
        defer gate.release.store(true, .release);
        try waitForFlag(&gate.entered, 5_000);
        try session.setRoute(.{
            .provider_kind = .openai,
            .provider_id = "deepseek",
            .api_key = "new-vendor-key-2222",
            .model = "deepseek-chat",
            .base_url = new_url,
        });
    }
    runner.waitIdle();

    try testing.expectEqualStrings("deepseek-chat", session.model);
    try testing.expectEqual(@as(usize, 0), new_server.requestCount());
    try testing.expectEqual(@as(usize, 2), old_server.requestCount());
    var idx: usize = 0;
    while (idx < old_server.requestCount()) : (idx += 1) {
        const raw = (old_server.requestAt(idx) orelse return error.TestMissingRequest).raw;
        try testing.expect(std.mem.indexOf(u8, raw, "new-vendor-key-2222") == null);
        try testing.expect(std.mem.indexOf(u8, raw, "old-vendor-key-1111") != null);
    }
    const title_raw = (old_server.requestAt(1) orelse return error.TestMissingRequest).raw;
    try testing.expect(isTitleRequestBody(title_raw));

    const meta = try cc.transcript.readSessionMeta(writer.dir, a);
    defer meta.deinit(a);
    try testing.expectEqualStrings("Vendor Switch Title", meta.auto_title);
}

test "T14: a Metask session whose own gateway catalog says its model serves Messages with reasoning that turns off sends the title to the same origin's /v1/messages with that model, its key, max_tokens 64 and thinking disabled" {
    const a = testing.allocator;
    const saved_env = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_env.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    const openai_turn =
        "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Turn 1 answer\"},\"finish_reason\":null}]}\n\n" ++
        "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":20,\"completion_tokens\":10}}\n\n" ++
        "data: [DONE]\n\n";
    const model = "DeepSeek-V4.1-Flash-1214";

    const Case = struct { kind: cc.types_mod.ProviderKind, path: []const u8 };
    const cases = [_]Case{
        .{ .kind = .openai, .path = "/v1/chat/completions" },
        .{ .kind = .anthropic, .path = "/v1/messages" },
    };

    for (cases) |c| {
        var ws: WorkspaceFixture = undefined;
        try ws.init();
        defer ws.deinit();

        const anthropic_turn = try anthropicSse(a, "Turn 1 answer", 20, 10);
        defer a.free(anthropic_turn);
        const title_body = try anthropicSse(a, "Gateway Title Route", 30, 6);
        defer a.free(title_body);
        const turn1: []const u8 = if (c.kind == .openai) openai_turn else anthropic_turn;
        const bodies = [_][]const u8{ turn1, title_body };
        var server = try harness.MockServer.startCassette(&bodies, 0);
        defer server.stop();
        const base_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}{s}", .{ server.port, c.path });
        defer a.free(base_url);

        const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
        defer runtime.destroy() catch unreachable;
        const session = try runtime.createSession(.{
            .provider_kind = c.kind,
            .provider_id = "metask",
            .dialect = .{ .route = .metask },
            .api_key = "gateway-key-3333",
            .model = model,
            .base_url = base_url,
            .workspace = ws.config(),
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;

        var cat = cc.api_catalog.Catalog.init(a);
        try cat.entries.append(a, .{
            .model_id = try a.dupe(u8, model),
            .max_tokens = 8192,
            .max_input_tokens = 200_000,
            .messages = true,
            .chat_completions = true,
            .thinking_switch = .off_or_levels,
            .reasoning_off = .can_disable,
        });
        try session.setModelCatalog(cat);

        var sink_state: u8 = 0;
        const r1 = try session.runText(1, "Investigate flaky parser test", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        try testing.expectEqual(cc.agent_loop.StopReason.end_turn, r1.stop_reason);
        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        defer writer.deinit();
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }

        var runner = AutoTitleRunner.init(a);
        defer runner.deinit();
        try testing.expect(runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
            .tty_skip_model_override = false,
        }));
        runner.waitIdle();

        try testing.expectEqual(@as(usize, 2), server.requestCount());
        const turn_req = server.requestAt(0) orelse return error.TestMissingRequest;
        const turn_line = try std.fmt.allocPrint(a, "POST {s} ", .{c.path});
        defer a.free(turn_line);
        try testing.expectStringStartsWith(turn_req.raw, turn_line);
        const title_req = server.requestAt(1) orelse return error.TestMissingRequest;
        try testing.expectStringStartsWith(title_req.raw, "POST /v1/messages ");
        try testing.expect(std.mem.indexOf(u8, title_req.raw, "Bearer gateway-key-3333") != null);
        const body = title_req.body();
        try testing.expect(isTitleRequestBody(body));
        try testing.expect(std.mem.indexOf(u8, body, "\"model\":\"" ++ model ++ "\"") != null);
        try testing.expect(std.mem.indexOf(u8, body, "\"max_tokens\":64") != null);
        try testing.expect(std.mem.indexOf(u8, body, "\"thinking\":{\"type\":\"disabled\"}") != null);
        try testing.expect(std.mem.indexOf(u8, body, "\"tools\":") == null);

        const meta = try cc.transcript.readSessionMeta(writer.dir, a);
        defer meta.deinit(a);
        try testing.expectEqualStrings("Gateway Title Route", meta.auto_title);
    }
}

test "T14: a Metask session whose own gateway catalog cannot vouch for turning reasoning off sends no title request" {
    const a = testing.allocator;
    const saved_env = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_env.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    const turn1 = try anthropicSse(a, "Turn 1 answer", 20, 10);
    defer a.free(turn1);
    const bodies = [_][]const u8{ turn1, turn1 };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const base_url = try server.urlOwned(a);
    defer a.free(base_url);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .provider_id = "metask",
        .dialect = .{ .route = .metask },
        .api_key = "gateway-key-3333",
        .model = "glm-5.4",
        .base_url = base_url,
        .workspace = ws.config(),
        .allowed_tools = &.{},
    });
    defer session.destroy() catch unreachable;

    var cat = cc.api_catalog.Catalog.init(a);
    try cat.entries.append(a, .{
        .model_id = try a.dupe(u8, "glm-5.4"),
        .max_tokens = 8192,
        .max_input_tokens = 200_000,
        .messages = true,
    });
    try session.setModelCatalog(cat);

    var sink_state: u8 = 0;
    const r1 = try session.runText(1, "Investigate flaky parser test", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
    defer writer.deinit();
    {
        var lease = try session.snapshotCommitted();
        defer lease.deinit();
        writer.flush(lease.conversation);
    }

    var runner = AutoTitleRunner.init(a);
    defer runner.deinit();
    try testing.expect(!runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
        .tty_skip_model_override = false,
    }));
    try testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "T6: timeout abort, rapid destroy stopAndJoin under 500ms, and pre-aborted zero-connect exit with zero leaks" {
    const a = testing.allocator;
    const saved_env = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_env.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    const turn1 = try anthropicSse(a, "Answer", 20, 10);
    defer a.free(turn1);
    const bodies = [_][]const u8{ turn1, turn1 };

    {
        var server = try harness.MockServer.startCassetteSilent(&bodies, 1, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
        defer runtime.destroy() catch unreachable;
        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .provider_id = "metask",
            .api_key = "test-key",
            .model = "claude-sonnet-4-6",
            .base_url = url,
            .workspace = ws.config(),
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;

        var sink_state: u8 = 0;
        const r1 = try session.runText(1, "Timeout test prompt", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        defer writer.deinit();
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }

        var runner = AutoTitleRunner.init(a);
        defer runner.deinit();
        const t0 = cc.util_time.nowMs();
        try testing.expect(runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
            .tty_skip_model_override = false,
            .timeout_ms = 150,
            .stream_idle_timeout_ms = 5_000,
        }));
        runner.waitIdle();
        const elapsed = cc.util_time.nowMs() - t0;
        try testing.expect(elapsed < 2_000);

        const meta = try cc.transcript.readSessionMeta(writer.dir, a);
        defer meta.deinit(a);
        try testing.expectEqualStrings("", meta.auto_title);
        try testing.expectEqualStrings("Timeout test prompt", meta.title_guess);
    }

    {
        var server = try harness.MockServer.startCassetteSilent(&bodies, 1, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
        defer runtime.destroy() catch unreachable;
        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .provider_id = "metask",
            .api_key = "test-key",
            .model = "claude-sonnet-4-6",
            .base_url = url,
            .workspace = ws.config(),
            .allowed_tools = &.{},
        });

        var sink_state: u8 = 0;
        const r1 = try session.runText(1, "Destroy in-flight prompt", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }

        var runner = AutoTitleRunner.init(a);
        const started = runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
            .tty_skip_model_override = false,
            .timeout_ms = 6_000,
            .stream_idle_timeout_ms = 6_000,
        });
        const in_flight = if (started) waitForRequestCount(server, 2, 5_000) else {};

        const t0 = cc.util_time.nowMs();
        runner.stopAndJoin();
        const elapsed = cc.util_time.nowMs() - t0;
        std.debug.print("T6 auto-title stopAndJoin took {d} ms\n", .{elapsed});
        runner.deinit();
        const destroyed = session.destroy();
        writer.deinit();
        try testing.expect(started);
        try in_flight;
        try destroyed;
        try testing.expect(elapsed < 500);
    }

    {
        var server = try harness.MockServer.startCassette(&bodies, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
        defer runtime.destroy() catch unreachable;
        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .provider_id = "metask",
            .api_key = "test-key",
            .model = "claude-sonnet-4-6",
            .base_url = url,
            .workspace = ws.config(),
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;

        var sink_state: u8 = 0;
        const r1 = try session.runText(1, "Pre-aborted prompt", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        defer writer.deinit();
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }

        var runner = AutoTitleRunner.init(a);
        defer runner.deinit();
        try testing.expect(runner.maybeStartAfterRunForTest(session, &writer, r1.stop_reason, .{
            .base = .{ .tty_skip_model_override = false },
            .pre_aborted_for_test = true,
        }));
        runner.waitIdle();
        try testing.expectEqual(@as(usize, 1), server.requestCount());
    }
}

test "T7 + S1-v2: pre-existing custom_title skips request; concurrent rename wins over in-flight title; cancel during OwnedProvider teardown is UAF-free" {
    const a = testing.allocator;
    const saved_env = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_env.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    const turn1 = try anthropicSse(a, "Done", 20, 10);
    defer a.free(turn1);
    const ai_title = try anthropicSse(a, "Late AI Title", 20, 8);
    defer a.free(ai_title);
    const bodies = [_][]const u8{ turn1, ai_title };

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;

    {
        var server = try harness.MockServer.startCassette(&bodies, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .provider_id = "metask",
            .api_key = "test-key",
            .model = "claude-sonnet-4-6",
            .base_url = url,
            .workspace = ws.config(),
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;

        var sink_state: u8 = 0;
        const r1 = try session.runText(1, "Already renamed prompt", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        defer writer.deinit();
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }
        try writer.rename("Preset User Title");

        var runner = AutoTitleRunner.init(a);
        defer runner.deinit();
        try testing.expect(!runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
            .tty_skip_model_override = false,
        }));
        try testing.expectEqual(@as(usize, 1), server.requestCount());
    }

    {
        var server = try harness.MockServer.startCassette(&bodies, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .provider_id = "metask",
            .api_key = "test-key",
            .model = "claude-sonnet-4-6",
            .base_url = url,
            .workspace = ws.config(),
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;

        var sink_state: u8 = 0;
        const r1 = try session.runText(1, "Concurrent rename race prompt", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        defer writer.deinit();
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }

        const Barrier = struct {
            entered: std.atomic.Value(bool) = .init(false),
            release: std.atomic.Value(bool) = .init(false),

            fn hook(raw: *anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.entered.store(true, .release);
                while (!self.release.load(.acquire)) std.atomic.spinLoopHint();
            }
        };
        var connect_barrier = Barrier{};
        var deinit_barrier = Barrier{};

        var runner = AutoTitleRunner.init(a);
        defer runner.deinit();

        try testing.expect(runner.maybeStartAfterRunForTest(session, &writer, r1.stop_reason, .{
            .base = .{ .tty_skip_model_override = false },
            .before_connect_hook = .{ .ctx = @ptrCast(&connect_barrier), .runFn = Barrier.hook },
            .before_provider_deinit_hook = .{ .ctx = @ptrCast(&deinit_barrier), .runFn = Barrier.hook },
        }));

        try waitForFlag(&connect_barrier.entered, 5_000);

        const renamed = try runner.renameActive(&writer, session.session_id, "My Custom Title");
        defer renamed.deinit(a);
        try testing.expectEqualStrings("My Custom Title", renamed.title);
        try testing.expectEqual(cc.session_query.TitleSource.user, renamed.title_source);

        connect_barrier.release.store(true, .release);
        try waitForFlag(&deinit_barrier.entered, 5_000);

        const CancelArgs = struct { runner: *AutoTitleRunner, release: *std.atomic.Value(bool) };
        const cancel_thread = try platform_thread.spawn(.waiter, struct {
            fn run(args: CancelArgs) void {
                args.release.store(true, .release);
                for (0..100) |_| args.runner.cancel();
            }
        }.run, .{CancelArgs{ .runner = &runner, .release = &deinit_barrier.release }});
        cancel_thread.join();
        runner.waitIdle();

        const meta = try cc.transcript.readSessionMeta(writer.dir, a);
        defer meta.deinit(a);
        try testing.expectEqualStrings("My Custom Title", meta.custom_title);
        try testing.expectEqualStrings("", meta.auto_title);
        const eff = cc.session_query.effectiveTitle(meta.custom_title, meta.auto_title, meta.title_guess);
        try testing.expectEqualStrings("My Custom Title", eff.text);

        const pending = runner.takePendingUpdate().?;
        defer pending.deinit(a);
        try testing.expectEqualStrings("My Custom Title", pending.title);
        try testing.expectEqual(cc.session_query.TitleSource.user, pending.title_source);
    }
}

test "T8: cache contract byte-parity between auto_title ON and OFF across Turn 1 and post-persist Turn 2" {
    const a = testing.allocator;
    const saved_env = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_env.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    const turn1 = try anthropicSse(a, "First turn response text", 100, 25);
    defer a.free(turn1);
    const title_resp = try anthropicSse(a, "Cache Parity Session Title", 40, 8);
    defer a.free(title_resp);
    const turn2 = try anthropicSse(a, "Second turn response text", 150, 30);
    defer a.free(turn2);

    const bodies_on = [_][]const u8{ turn1, title_resp, turn2 };
    var server_on = try harness.MockServer.startCassette(&bodies_on, 0);
    defer server_on.stop();
    const url_on = try server_on.urlOwned(a);
    defer a.free(url_on);

    const bodies_off = [_][]const u8{ turn1, turn2 };
    var server_off = try harness.MockServer.startCassette(&bodies_off, 0);
    defer server_off.stop();
    const url_off = try server_off.urlOwned(a);
    defer a.free(url_off);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;

    const session_on = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .provider_id = "metask",
        .api_key = "test-key",
        .model = "claude-sonnet-4-6",
        .base_url = url_on,
        .workspace = ws.config(),
        .allowed_tools = &.{},
    });
    defer session_on.destroy() catch unreachable;

    const session_off = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .provider_id = "metask",
        .api_key = "test-key",
        .model = "claude-sonnet-4-6",
        .base_url = url_off,
        .workspace = ws.config(),
        .allowed_tools = &.{},
        .auto_title_override = false,
    });
    defer session_off.destroy() catch unreachable;

    var sink_state: u8 = 0;
    const r1_on = try session_on.runText(1, "Analyze cache contract stability", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    const r1_off = try session_off.runText(1, "Analyze cache contract stability", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });

    var writer_on = try cc.transcript.Writer.init(a, session_on.workspace.root, session_on.workspace.stateRoot(), session_on.model, session_on.session_id);
    defer writer_on.deinit();
    var writer_off = try cc.transcript.Writer.init(a, session_off.workspace.root, session_off.workspace.stateRoot(), session_off.model, session_off.session_id);
    defer writer_off.deinit();
    {
        var l_on = try session_on.snapshotCommitted();
        defer l_on.deinit();
        writer_on.flush(l_on.conversation);
        var l_off = try session_off.snapshotCommitted();
        defer l_off.deinit();
        writer_off.flush(l_off.conversation);
    }

    var runner_on = AutoTitleRunner.init(a);
    defer runner_on.deinit();
    var runner_off = AutoTitleRunner.init(a);
    defer runner_off.deinit();

    try testing.expect(runner_on.maybeStartAfterRun(session_on, &writer_on, r1_on.stop_reason, .{ .tty_skip_model_override = false }));
    try testing.expect(!runner_off.maybeStartAfterRun(session_off, &writer_off, r1_off.stop_reason, .{ .tty_skip_model_override = false }));
    runner_on.waitIdle();

    const meta_on = try cc.transcript.readSessionMeta(writer_on.dir, a);
    defer meta_on.deinit(a);
    try testing.expectEqualStrings("Cache Parity Session Title", meta_on.auto_title);

    _ = try session_on.runText(2, "Now verify turn two bytes", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    _ = try session_off.runText(2, "Now verify turn two bytes", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });

    try testing.expectEqual(@as(usize, 3), server_on.requestCount());
    try testing.expectEqual(@as(usize, 2), server_off.requestCount());

    var main_on: [2][]const u8 = undefined;
    var main_on_count: usize = 0;
    var title_req_count: usize = 0;
    for (0..server_on.requestCount()) |idx| {
        const body = (server_on.requestAt(idx) orelse return error.NoRequestCaptured).body();
        if (isTitleRequestBody(body)) {
            title_req_count += 1;
        } else {
            try testing.expect(main_on_count < 2);
            main_on[main_on_count] = body;
            main_on_count += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), title_req_count);
    try testing.expectEqual(@as(usize, 2), main_on_count);

    const main_off_0 = (server_off.requestAt(0) orelse return error.NoRequestCaptured).body();
    const main_off_1 = (server_off.requestAt(1) orelse return error.NoRequestCaptured).body();
    try testing.expectEqualStrings(main_off_0, main_on[0]);
    try testing.expectEqualStrings(main_off_1, main_on[1]);

    var lease_on = try session_on.snapshotCommitted();
    defer lease_on.deinit();
    var lease_off = try session_off.snapshotCommitted();
    defer lease_off.deinit();
    try testing.expectEqual(lease_off.conversation.len(), lease_on.conversation.len());
    try testing.expectEqual(lease_off.conversation.totalTokens(), lease_on.conversation.totalTokens());
    try testing.expectEqual(lease_off.conversation.contextTokens(), lease_on.conversation.contextTokens());
    try testing.expectEqual(lease_off.conversation.usage_anchor, lease_on.conversation.usage_anchor);
}

test "T9: mode suppression, config.json root vs nested, METACODES_AUTO_TITLE bidirectional override, empty/invalid env, and TTY_SKIP_MODEL" {
    const a = testing.allocator;
    const saved_auto = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_auto.restore(a);
    const saved_skip = try SavedEnv.save(a, "TTY_SKIP_MODEL");
    defer saved_skip.restore(a);

    const turn1 = try anthropicSse(a, "Done", 20, 10);
    defer a.free(turn1);
    const title_resp = try anthropicSse(a, "Config Enabled Title", 20, 8);
    defer a.free(title_resp);
    const bodies = [_][]const u8{ turn1, title_resp };

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{}, .enable_teams = true });
    defer runtime.destroy() catch unreachable;

    const Case = struct {
        name: []const u8,
        config_json: ?[]const u8 = null,
        env_auto_title: ?[]const u8 = null,
        env_tty_skip: ?[]const u8 = null,
        is_headless: bool = false,
        agent_depth: u8 = 0,
        is_teammate: bool = false,
        explicit_override: ?bool = null,
        expected_requests: usize,
    };

    const cases = [_]Case{
        .{ .name = "headless_off", .is_headless = true, .expected_requests = 1 },
        .{ .name = "subagent_off", .agent_depth = 1, .expected_requests = 1 },
        .{ .name = "teammate_off", .is_teammate = true, .expected_requests = 1 },
        .{ .name = "tty_skip_model_off", .env_tty_skip = "1", .expected_requests = 1 },
        .{ .name = "config_root_false", .config_json = "{\"auto_title\":false}", .expected_requests = 1 },
        .{ .name = "config_nested_ignored", .config_json = "{\"nested\":{\"auto_title\":false}}", .expected_requests = 2 },
        .{ .name = "env_zero_overrides_config_true", .config_json = "{\"auto_title\":true}", .env_auto_title = "0", .expected_requests = 1 },
        .{ .name = "env_one_overrides_config_false", .config_json = "{\"auto_title\":false}", .env_auto_title = "1", .expected_requests = 2 },
        .{ .name = "env_empty_falls_back_to_config_false", .config_json = "{\"auto_title\":false}", .env_auto_title = "", .expected_requests = 1 },
        .{ .name = "env_invalid_falls_back_to_default_true", .config_json = "{}", .env_auto_title = "not-a-bool", .expected_requests = 2 },
        .{ .name = "explicit_override_false", .config_json = "{\"auto_title\":true}", .explicit_override = false, .expected_requests = 1 },
    };

    for (cases) |c| {
        try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", c.env_auto_title);
        try ppaths.setEnvUtf8("TTY_SKIP_MODEL", c.env_tty_skip);

        var ws: WorkspaceFixture = undefined;
        try ws.init();
        defer ws.deinit();
        if (c.config_json) |json| try ws.writeConfigJson(json);

        var server = try harness.MockServer.startCassette(&bodies, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        if (c.is_teammate) {
            var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
            const team_dir = cc.swarm_team.teamDirPath(ws.state, "team-a", &dir_buf);
            try cc.util_fs.mkdirParents(team_dir);
            var cfg_buf: [std.fs.max_path_bytes]u8 = undefined;
            const cfg_path = cc.swarm_team.configPath(ws.state, "team-a", &cfg_buf);
            var tf = cc.swarm_team.TeamFile{
                .allocator = a,
                .name = try a.dupe(u8, "team-a"),
                .lead_agent_id = try a.dupe(u8, "team-lead@team-a"),
                .lead_session_id = try a.dupe(u8, "000001a287d8000000000001"),
            };
            defer tf.deinit();
            try cc.swarm_team.save(a, &tf, cfg_path);
        }

        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .provider_id = "metask",
            .api_key = "test-key",
            .model = "claude-sonnet-4-6",
            .base_url = url,
            .workspace = ws.config(),
            .allowed_tools = &.{},
            .agent_depth = c.agent_depth,
            .auto_title_override = c.explicit_override,
            .team = if (c.is_teammate) .{
                .role = .member,
                .team_name = "team-a",
                .member_name = "worker-1",
                .lead_session_id = "000001a287d8000000000001",
                .member_lease = "000001a287d8000000000002",
            } else null,
        });
        defer session.destroy() catch unreachable;

        var sink_state: u8 = 0;
        const r1 = try session.runText(1, "Mode suppression test prompt", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        defer writer.deinit();
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }

        var runner = AutoTitleRunner.init(a);
        defer runner.deinit();
        _ = runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
            .is_headless = c.is_headless,
        });
        runner.waitIdle();

        try testing.expectEqual(c.expected_requests, server.requestCount());
        const meta = try cc.transcript.readSessionMeta(writer.dir, a);
        defer meta.deinit(a);
        if (c.expected_requests == 2) {
            try testing.expectEqualStrings("Config Enabled Title", meta.auto_title);
        } else {
            try testing.expectEqualStrings("", meta.auto_title);
        }
    }
}

test "T10 + S3-v2: budget gate skips when tight, side-channel cost debits ONCE across two subsequent runs, and Skill JSON expands cleanly" {
    const a = testing.allocator;
    const saved_auto = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_auto.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{"Read"} });
    defer runtime.destroy() catch unreachable;

    {
        const t1 = try anthropicSse(a, "Done", 100, 20);
        defer a.free(t1);
        const bodies = [_][]const u8{ t1, t1 };
        var server = try harness.MockServer.startCassette(&bodies, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .provider_id = "metask",
            .api_key = "test-key",
            .model = "claude-sonnet-4-6",
            .base_url = url,
            .workspace = ws.config(),
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;
        try session.setRunPolicy(.{ .cost_budget_usd = 0.0005 });

        var sink_state: u8 = 0;
        const r1 = try session.runText(1, "Tight budget prompt", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        defer writer.deinit();
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }

        var runner = AutoTitleRunner.init(a);
        defer runner.deinit();
        try testing.expect(!runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
            .tty_skip_model_override = false,
        }));
        try testing.expectEqual(@as(usize, 1), server.requestCount());
    }

    {
        const DenyGate = struct {
            fn allows(_: *anyopaque) bool {
                return false;
            }
        };
        var dummy: u8 = 0;
        const deny_gate = cc.request_gate.Gate{ .ctx = @ptrCast(&dummy), .allows_fn = DenyGate.allows };

        const t1 = try anthropicSse(a, "Done", 100, 20);
        defer a.free(t1);
        const bodies = [_][]const u8{ t1, t1 };
        var server = try harness.MockServer.startCassette(&bodies, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .provider_id = "metask",
            .api_key = "test-key",
            .model = "claude-sonnet-4-6",
            .base_url = url,
            .workspace = ws.config(),
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;

        var sink_state: u8 = 0;
        const r1 = try session.runText(1, "Gate denied prompt", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        defer writer.deinit();
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }

        var runner = AutoTitleRunner.init(a);
        defer runner.deinit();
        try testing.expect(!runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
            .tty_skip_model_override = false,
            .request_gate = deny_gate,
        }));
        try testing.expectEqual(@as(usize, 1), server.requestCount());
    }

    {
        const turn1 = try anthropicSse(a, "Skill ran", 100, 20);
        defer a.free(turn1);
        const title_resp = try anthropicSse(a, "Review PR 1728 Changes", 1_000, 200);
        defer a.free(title_resp);
        const run2_tool = try anthropicToolUseSse(a, 1_500, 100);
        defer a.free(run2_tool);
        const run3_tool = try anthropicToolUseSse(a, 1_500, 100);
        defer a.free(run3_tool);
        const run3_final = try anthropicSse(a, "Run 3 finished under budget", 200, 50);
        defer a.free(run3_final);

        const bodies = [_][]const u8{ turn1, title_resp, run2_tool, run3_tool, run3_final };
        var server = try harness.MockServer.startCassette(&bodies, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .provider_id = "metask",
            .api_key = "test-key",
            .model = "claude-sonnet-4-6",
            .base_url = url,
            .workspace = ws.config(),
            .allowed_tools = &.{"Read"},
            .permission_mode = .bypass_permissions,
        });
        defer session.destroy() catch unreachable;
        try session.setRunPolicy(.{ .cost_budget_usd = 0.02 });

        var sink_state: u8 = 0;
        const skill_msg = "{\"type\":\"metask.skill-invocation/v1\",\"invocation_name\":\"review\",\"arguments\":{\"values\":[\"pr\",\"1728\"]}}";
        const r1 = try session.runText(1, skill_msg, 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        try testing.expectEqual(cc.agent_loop.StopReason.end_turn, r1.stop_reason);

        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        defer writer.deinit();
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }

        const anchor_before = blk: {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            break :blk lease.conversation.usage_anchor;
        };

        var runner = AutoTitleRunner.init(a);
        defer runner.deinit();
        try testing.expect(runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
            .tty_skip_model_override = false,
        }));
        runner.waitIdle();

        const title_req = (server.requestAt(1) orelse return error.NoRequestCaptured).body();
        try testing.expect(std.mem.indexOf(u8, title_req, "/review pr 1728") != null);
        try testing.expect(std.mem.indexOf(u8, title_req, "metask.skill-invocation") == null);

        const anchor_after = blk: {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            break :blk lease.conversation.usage_anchor;
        };
        try testing.expectEqual(anchor_before, anchor_after);

        const expected_title_cost = cc.session_autotitle.computeActualCostUsd("claude-sonnet-4-6", 1_000, 200, 0, 0);
        const snap_before_r2 = session.sideChannelCostSnapshot();
        try testing.expectApproxEqAbs(expected_title_cost, snap_before_r2.total_usd, 1e-9);
        try testing.expectApproxEqAbs(@as(f64, 0), snap_before_r2.charged_usd, 1e-9);
        try testing.expectApproxEqAbs(expected_title_cost, snap_before_r2.pendingUsd(), 1e-9);

        try session.setRunPolicy(.{ .cost_budget_usd = 0.01 });

        const r2 = try session.runText(2, "Run two triggers tool and hits deducted budget", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        try testing.expectEqual(cc.agent_loop.StopReason.budget, r2.stop_reason);

        const snap_after_r2 = session.sideChannelCostSnapshot();
        try testing.expectApproxEqAbs(expected_title_cost, snap_after_r2.charged_usd, 1e-9);
        try testing.expectApproxEqAbs(@as(f64, 0), snap_after_r2.pendingUsd(), 1e-9);

        const r3 = try session.runText(3, "Run three has full budget without re-charging title cost", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        try testing.expectEqual(cc.agent_loop.StopReason.end_turn, r3.stop_reason);

        const snap_after_r3 = session.sideChannelCostSnapshot();
        try testing.expectApproxEqAbs(expected_title_cost, snap_after_r3.charged_usd, 1e-9);
        try testing.expectEqual(@as(u64, 1), snap_after_r3.request_count);
    }
}

test "B1: concurrent setRoute, setModel, and setModelCatalog immediately after maybeStartAfterRun have zero UAF and zero leaks" {
    const a = testing.allocator;
    const saved_auto = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_auto.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    const turn1 = try anthropicSse(a, "Completed initial analysis.", 40, 15);
    defer a.free(turn1);
    const title_resp = try anthropicSse(a, "Concurrent Route Switch Title", 30, 8);
    defer a.free(title_resp);
    const bodies = [_][]const u8{ turn1, title_resp };

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;

    for (0..12) |iter| {
        var server = try harness.MockServer.startCassette(&bodies, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);

        var other_server = try harness.MockServer.startCassette(&bodies, 0);
        defer other_server.stop();
        const other_url = try other_server.urlOwned(a);
        defer a.free(other_url);

        const session = try runtime.createSession(.{
            .provider_kind = .anthropic,
            .provider_id = "metask",
            .api_key = "initial-key",
            .model = "claude-sonnet-4-6",
            .base_url = url,
            .workspace = ws.config(),
            .allowed_tools = &.{},
        });
        defer session.destroy() catch unreachable;

        var cat0 = cc.api_catalog.Catalog.init(a);
        try cat0.entries.append(a, .{
            .model_id = try a.dupe(u8, "claude-sonnet-4-6"),
            .max_tokens = 8192,
            .max_input_tokens = 200_000,
            .messages = true,
        });
        try session.setModelCatalog(cat0);

        var sink_state: u8 = 0;
        const r1 = try session.runText(1, "Stress concurrent route mutations while auto-title runs", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
        try testing.expectEqual(cc.agent_loop.StopReason.end_turn, r1.stop_reason);

        var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
        defer writer.deinit();
        {
            var lease = try session.snapshotCommitted();
            defer lease.deinit();
            writer.flush(lease.conversation);
        }

        var runner = AutoTitleRunner.init(a);
        defer runner.deinit();

        try testing.expect(runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
            .tty_skip_model_override = false,
        }));

        for (0..4) |round| {
            const next_model = if ((iter + round) % 2 == 0) "claude-opus-4-6" else "claude-sonnet-4-5-20250929";
            try session.setModel(next_model);

            var cat_next = cc.api_catalog.Catalog.init(a);
            try cat_next.entries.append(a, .{
                .model_id = try a.dupe(u8, next_model),
                .max_tokens = 8192,
                .max_input_tokens = 200_000,
                .messages = true,
            });
            try session.setModelCatalog(cat_next);

            try session.setRoute(.{
                .provider_kind = .anthropic,
                .provider_id = "metask",
                .api_key = if (round % 2 == 0) "rotated-key-a" else "rotated-key-b",
                .model = next_model,
                .base_url = if (round % 2 == 0) other_url else url,
                .auth_scheme = .{ .custom_header = .{ .name = "x-alt-auth", .value_prefix = "Token " } },
            });
            try session.setModelCatalog(null);
        }

        runner.waitIdle();

        const meta = try cc.transcript.readSessionMeta(writer.dir, a);
        defer meta.deinit(a);
        try testing.expectEqualStrings("Concurrent Route Switch Title", meta.auto_title);
    }
}

test "S2: OOM during maybeStartAfterRun cleans up all partial allocations without leaking" {
    const a = testing.allocator;
    const saved_auto = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_auto.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    const turn1 = try anthropicSse(a, "Assistant text", 20, 10);
    defer a.free(turn1);
    const title_resp = try anthropicSse(a, "Recovered Title", 20, 6);
    defer a.free(title_resp);
    const bodies = [_][]const u8{ turn1, title_resp };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .provider_id = "metask",
        .api_key = "test-key",
        .model = "claude-sonnet-4-6",
        .base_url = url,
        .workspace = ws.config(),
        .allowed_tools = &.{},
    });
    defer session.destroy() catch unreachable;

    var sink_state: u8 = 0;
    const r1 = try session.runText(1, "Check OOM cleanup on partial start", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
    defer writer.deinit();
    {
        var lease = try session.snapshotCommitted();
        defer lease.deinit();
        writer.flush(lease.conversation);
    }

    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        var runner = AutoTitleRunner.init(failing.allocator());
        defer runner.deinit();
        const started = runner.maybeStartAfterRunForTest(session, &writer, r1.stop_reason, .{
            .base = .{ .tty_skip_model_override = false },
            .pre_aborted_for_test = true,
        });
        runner.waitIdle();
        if (started) break;
    }
}

test "S3: update_sink notification and concurrent renameActive never arrive out of revision order" {
    const a = testing.allocator;
    const saved_auto = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_auto.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    const turn1 = try anthropicSse(a, "Done", 20, 10);
    defer a.free(turn1);
    const title_resp = try anthropicSse(a, "Ordered Auto Title", 20, 8);
    defer a.free(title_resp);
    const bodies = [_][]const u8{ turn1, title_resp };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .provider_id = "metask",
        .api_key = "test-key",
        .model = "claude-sonnet-4-6",
        .base_url = url,
        .workspace = ws.config(),
        .allowed_tools = &.{},
    });
    defer session.destroy() catch unreachable;

    var sink_state: u8 = 0;
    const r1 = try session.runText(1, "Verify sink ordering against renameActive", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
    defer writer.deinit();
    {
        var lease = try session.snapshotCommitted();
        defer lease.deinit();
        writer.flush(lease.conversation);
    }

    const OrderedSink = struct {
        entered: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        log_mutex: sync.Mutex = .{},
        revs: [4]u64 = .{ 0, 0, 0, 0 },
        len: usize = 0,

        fn record(self: *@This(), rev: u64) void {
            self.log_mutex.lock();
            defer self.log_mutex.unlock();
            if (self.len < self.revs.len) {
                self.revs[self.len] = rev;
                self.len += 1;
            }
        }

        fn notify(raw: *anyopaque, update: *const TitleUpdate) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.entered.store(true, .release);
            const start = cc.util_time.nowMs();
            while (!self.release.load(.acquire)) {
                if (cc.util_time.nowMs() - start > 5_000) break;
                std.atomic.spinLoopHint();
            }
            self.record(update.revision);
        }
    };

    var ordered = OrderedSink{};
    var runner = AutoTitleRunner.init(a);
    defer runner.deinit();

    try testing.expect(runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
        .tty_skip_model_override = false,
        .update_sink = .{ .ctx = @ptrCast(&ordered), .notifyFn = OrderedSink.notify },
    }));
    try waitForFlag(&ordered.entered, 5_000);

    const RenameArgs = struct {
        runner: *AutoTitleRunner,
        writer: *cc.transcript.Writer,
        sid: cc.session_id.SessionId,
        ordered: *OrderedSink,
        started: std.atomic.Value(bool) = .init(false),
        done_rev: u64 = 0,
        err: ?anyerror = null,
    };
    var rename_args = RenameArgs{
        .runner = &runner,
        .writer = &writer,
        .sid = session.session_id,
        .ordered = &ordered,
    };
    const rename_thread = try platform_thread.spawn(.waiter, struct {
        fn run(args: *RenameArgs) void {
            args.started.store(true, .release);
            const outcome = args.runner.renameActive(args.writer, args.sid, "Manual Winner") catch |e| {
                args.err = e;
                return;
            };
            defer outcome.deinit(testing.allocator);
            args.done_rev = outcome.revision;
            args.ordered.record(outcome.revision);
        }
    }.run, .{&rename_args});

    try waitForFlag(&rename_args.started, 5_000);
    ordered.release.store(true, .release);
    rename_thread.join();
    runner.waitIdle();

    try testing.expect(rename_args.err == null);
    try testing.expectEqual(@as(usize, 2), ordered.len);
    try testing.expectEqual(@as(u64, 1), ordered.revs[0]);
    try testing.expectEqual(@as(u64, 2), ordered.revs[1]);
}

test "S4 L2: custom Anthropic endpoint without explicit provider_id skips auto-title" {
    const a = testing.allocator;
    const saved_auto = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_auto.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    const turn1 = try anthropicSse(a, "Done", 20, 10);
    defer a.free(turn1);
    const bodies = [_][]const u8{ turn1, turn1 };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .provider_id = null,
        .api_key = "test-key",
        .model = "claude-sonnet-4-6",
        .base_url = url,
        .workspace = ws.config(),
        .allowed_tools = &.{},
    });
    defer session.destroy() catch unreachable;

    var sink_state: u8 = 0;
    const r1 = try session.runText(1, "Custom Anthropic endpoint should skip auto-title", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
    defer writer.deinit();
    {
        var lease = try session.snapshotCommitted();
        defer lease.deinit();
        writer.flush(lease.conversation);
    }

    var runner = AutoTitleRunner.init(a);
    defer runner.deinit();
    try testing.expect(!runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
        .tty_skip_model_override = false,
    }));
    try testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "S6: side-channel cost debit is preserved when a subsequent Run is denied before network or fails with HTTP 400 before completing a turn, then debited once" {
    const a = testing.allocator;
    const saved_auto = try SavedEnv.save(a, "METACODES_AUTO_TITLE");
    defer saved_auto.restore(a);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    const turn1 = try anthropicSse(a, "Initial reply", 100, 20);
    defer a.free(turn1);
    const title_resp = try anthropicSse(a, "Preserve Debit On Early Fail", 1_000, 200);
    defer a.free(title_resp);
    const run4_tool = try anthropicToolUseSse(a, 1_500, 100);
    defer a.free(run4_tool);
    const run5_tool = try anthropicToolUseSse(a, 1_500, 100);
    defer a.free(run5_tool);
    const run5_final = try anthropicSse(a, "Run 5 finished", 200, 50);
    defer a.free(run5_final);

    const bodies = [_][]const u8{ turn1, title_resp, "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"bad request\"}}", run4_tool, run5_tool, run5_final };
    const statuses = [_][]const u8{
        "HTTP/1.1 200 OK",
        "HTTP/1.1 200 OK",
        "HTTP/1.1 400 Bad Request",
        "HTTP/1.1 200 OK",
        "HTTP/1.1 200 OK",
        "HTTP/1.1 200 OK",
    };
    var server = try harness.MockServer.startHttpCassette(&bodies, &statuses);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    const runtime = try cc.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{"Read"} });
    defer runtime.destroy() catch unreachable;
    const session = try runtime.createSession(.{
        .provider_kind = .anthropic,
        .provider_id = "metask",
        .api_key = "test-key",
        .model = "claude-sonnet-4-6",
        .base_url = url,
        .workspace = ws.config(),
        .allowed_tools = &.{"Read"},
        .permission_mode = .bypass_permissions,
    });
    defer session.destroy() catch unreachable;
    try session.setRunPolicy(.{ .cost_budget_usd = 0.02 });

    var sink_state: u8 = 0;
    const r1 = try session.runText(1, "Start session for early failure debit test", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    try testing.expectEqual(cc.agent_loop.StopReason.end_turn, r1.stop_reason);

    var writer = try cc.transcript.Writer.init(a, session.workspace.root, session.workspace.stateRoot(), session.model, session.session_id);
    defer writer.deinit();
    {
        var lease = try session.snapshotCommitted();
        defer lease.deinit();
        writer.flush(lease.conversation);
    }

    var runner = AutoTitleRunner.init(a);
    defer runner.deinit();
    try testing.expect(runner.maybeStartAfterRun(session, &writer, r1.stop_reason, .{
        .tty_skip_model_override = false,
    }));
    runner.waitIdle();

    const expected_title_cost = cc.session_autotitle.computeActualCostUsd("claude-sonnet-4-6", 1_000, 200, 0, 0);
    try session.setRunPolicy(.{ .cost_budget_usd = 0.01 });

    const DenyGate = struct {
        fn allows(_: *anyopaque) bool {
            return false;
        }
    };
    var dummy: u8 = 0;
    const deny_gate = cc.request_gate.Gate{ .ctx = @ptrCast(&dummy), .allows_fn = DenyGate.allows };
    var admitted_r2 = try session.admitRun(2, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    admitted_r2.constraints.request_gate = deny_gate;
    const r2 = try admitted_r2.runText("Denied before network", 4);
    try testing.expectEqual(cc.agent_loop.StopReason.budget, r2.stop_reason);
    try testing.expectEqual(@as(u32, 0), r2.turns);
    try testing.expectApproxEqAbs(expected_title_cost, session.sideChannelCostSnapshot().pendingUsd(), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0), session.sideChannelCostSnapshot().charged_usd, 1e-9);

    const r3 = try session.runText(3, "HTTP 400 fails before any turn completes", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    try testing.expectEqual(cc.agent_loop.StopReason.api_error, r3.stop_reason);
    try testing.expectEqual(@as(u32, 0), r3.turns);
    try testing.expectApproxEqAbs(expected_title_cost, session.sideChannelCostSnapshot().pendingUsd(), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0), session.sideChannelCostSnapshot().charged_usd, 1e-9);

    const r4 = try session.runText(4, "Run four hits deducted budget", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    try testing.expectEqual(cc.agent_loop.StopReason.budget, r4.stop_reason);
    try testing.expectApproxEqAbs(expected_title_cost, session.sideChannelCostSnapshot().charged_usd, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0), session.sideChannelCostSnapshot().pendingUsd(), 1e-9);

    const r5 = try session.runText(5, "Run five finishes without double debit", 4, .{ .ctx = &sink_state, .emit = NoopSink.emit });
    try testing.expectEqual(cc.agent_loop.StopReason.end_turn, r5.stop_reason);
    try testing.expectApproxEqAbs(expected_title_cost, session.sideChannelCostSnapshot().charged_usd, 1e-9);
}

test "S11: renameActive atomically mutates and computes disambiguated display_label via session_query.computeDisplayLabels" {
    const a = testing.allocator;

    var ws: WorkspaceFixture = undefined;
    try ws.init();
    defer ws.deinit();

    var conv_a = cc.conversation.Conversation.init(a);
    defer conv_a.deinit();
    try conv_a.appendText(.user, "Sibling prompt");
    try conv_a.appendText(.assistant, "Sibling reply");

    const sid_a = cc.transcript.genSessionId();
    var writer_a = try cc.transcript.Writer.init(a, ws.root, .{ .path = ws.state }, "claude-sonnet-4-6", sid_a);
    defer writer_a.deinit();
    writer_a.flush(&conv_a);
    try writer_a.rename("Shared Session Title");

    var conv_b = cc.conversation.Conversation.init(a);
    defer conv_b.deinit();
    try conv_b.appendText(.user, "Active prompt");
    try conv_b.appendText(.assistant, "Active reply");

    const sid_b = cc.transcript.genSessionId();
    var writer_b = try cc.transcript.Writer.init(a, ws.root, .{ .path = ws.state }, "claude-sonnet-4-6", sid_b);
    defer writer_b.deinit();
    writer_b.flush(&conv_b);
    try testing.expect(try writer_b.writeAutoTitle("Auto Fallback Title"));

    var runner = AutoTitleRunner.init(a);
    defer runner.deinit();

    const dup_outcome = try runner.renameActive(&writer_b, sid_b, "Shared Session Title");
    defer dup_outcome.deinit(a);
    try testing.expectEqualStrings("Shared Session Title", dup_outcome.title);
    try testing.expectEqualStrings("Shared Session Title", dup_outcome.custom_title);
    try testing.expectEqualStrings("Auto Fallback Title", dup_outcome.auto_title);
    try testing.expectEqual(cc.session_query.TitleSource.user, dup_outcome.title_source);
    try testing.expect(std.mem.startsWith(u8, dup_outcome.display_label, "Shared Session Title" ++ cc.session_query.DISPLAY_SEPARATOR));
    try testing.expect(dup_outcome.display_label.len > dup_outcome.title.len);

    const pending_dup = runner.takePendingUpdate().?;
    defer pending_dup.deinit(a);
    try testing.expectEqualStrings(dup_outcome.display_label, pending_dup.display_label);

    const uniq_outcome = try runner.renameActive(&writer_b, sid_b, "Unique Session Title");
    defer uniq_outcome.deinit(a);
    try testing.expectEqualStrings("Unique Session Title", uniq_outcome.display_label);

    const clear_outcome = try runner.renameActive(&writer_b, sid_b, "");
    defer clear_outcome.deinit(a);
    try testing.expectEqualStrings("Auto Fallback Title", clear_outcome.title);
    try testing.expectEqualStrings("Auto Fallback Title", clear_outcome.display_label);
    try testing.expectEqual(cc.session_query.TitleSource.auto, clear_outcome.title_source);
}
