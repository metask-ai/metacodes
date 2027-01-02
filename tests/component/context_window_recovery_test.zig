//! L2: the server rejects a request as too large → the loop learns the wall
//! from the body, compacts once with a real summary request, retries the same
//! turn, and the next session's threshold sits inside the wall from turn one.
//!
//! Mirrors the 2026-09-22 incident on the Metask glm-5.3-flash route, where the
//! catalog-derived threshold (917,504) sat above the real wall (≈883K): the old
//! recovery trimmed two messages per rejection and never compacted.

const std = @import("std");
const cc = @import("test_core");
const harness = @import("harness");

const Conversation = cc.conversation.Conversation;
const context_caps = cc.core_context_caps;

// Anthropic wording with the numbers the loop must read. The limit is deliberately
// far below the 200K catalog default so the learned cap is visibly the one in charge.
const REJECT_BODY =
    "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long: 150200 tokens > 150000 maximum\"}}";

fn textSse(comptime text: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":4}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

const SUMMARY_SSE = textSse("SUMMARY_OF_THE_DROPPED_PREFIX");
const FINAL_SSE = textSse("done");

const Capture = struct {
    auto_compacts: u32 = 0,
    last_cause: []const u8 = "",
    text: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,
    fn emit(ctx: *anyopaque, _: cc.session_id.SessionId, ev: cc.ui_backend.CoreEvent) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .auto_compact => |c| {
                self.auto_compacts += 1;
                self.last_cause = c.cause;
            },
            .text_chunk => |t| self.text.appendSlice(self.allocator, t) catch {},
            else => {},
        }
    }
    fn poll(_: *anyopaque, _: cc.session_id.SessionId) ?cc.ui_event.UiEvent {
        return null;
    }
};

test "L2 context recovery: HTTP overflow with numbers → learned cap, one summary request, same-turn retry" {
    context_caps.resetForTest();
    defer context_caps.resetForTest();
    const a = std.testing.allocator;

    const bodies = [_][]const u8{ REJECT_BODY, SUMMARY_SSE, FINAL_SSE };
    const statuses = [_][]const u8{ "HTTP/1.1 400 Bad Request", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK" };
    var srv = try harness.MockServer.startHttpCassette(&bodies, &statuses);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "test-key", "test-model", url);
    defer client.deinit();

    var conv = Conversation.init(a);
    defer conv.deinit();
    // Bulk so the 5% savings gate is comfortably met after the summary is added back.
    const filler = "f" ** 60_000;
    try conv.appendText(.user, "ORIGINAL_TASK: score the workbuddy safety set " ++ filler);
    try conv.appendText(.assistant, "ASSISTANT_FILLER_ONE " ++ filler);
    try conv.appendText(.user, "follow-up " ++ filler);
    try conv.appendText(.assistant, "ASSISTANT_FILLER_TWO " ++ filler);
    try conv.appendText(.user, "current request");

    var cap = Capture{ .allocator = a };
    defer cap.text.deinit(a);
    const backend = cc.ui_backend.UiBackend{ .ctx = @ptrCast(&cap), .emit = Capture.emit, .poll = Capture.poll, .supports_async_wait_notice = false };
    const perm = cc.permission.createContext(.bypass_permissions, a);
    const result = try cc.agent_loop.run(
        &conv,
        client.provider(),
        &.{},
        &perm,
        .{ .max_turns = 2, .colorize = false, .auto_compact_keep_recent = 1 },
        &backend,
        a,
    );
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqualStrings("done", cap.text.items);

    // Exactly three requests: rejected sampling, summary, retried sampling.
    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
    const summary_req = srv.requestAt(1) orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, summary_req.body(), "Summarize this conversation") != null);
    const retry_req = srv.requestAt(2) orelse return error.NoRequestCaptured;
    const retry_body = retry_req.body();
    try std.testing.expect(std.mem.indexOf(u8, retry_body, "SUMMARY_OF_THE_DROPPED_PREFIX") != null);
    try std.testing.expect(std.mem.indexOf(u8, retry_body, "ASSISTANT_FILLER_ONE") == null);
    // The first user request travels verbatim inside the summary.
    try std.testing.expect(std.mem.indexOf(u8, retry_body, "[1] ORIGINAL_TASK: score the workbuddy safety set") != null);
    try std.testing.expect(std.mem.indexOf(u8, retry_body, "current request") != null);
    // User requests travel verbatim within the 20K-token budget (the 60K-byte
    // follow-up fits; the first request is cut to its 4K-token head); the
    // assistant bulk does not.
    try std.testing.expect(std.mem.indexOf(u8, retry_body, "[3] follow-up ") != null);
    try std.testing.expect(std.mem.indexOf(u8, retry_body, "ASSISTANT_FILLER_TWO") == null);
    // Three 60K messages left the request; one user message (60K) and a 12K head came back.
    const first_req = srv.requestAt(0) orelse return error.NoRequestCaptured;
    try std.testing.expect(retry_body.len < 100_000);
    try std.testing.expect(first_req.body().len > 200_000);

    try std.testing.expectEqual(@as(u32, 1), cap.auto_compacts);
    try std.testing.expectEqualStrings("context_window_exceeded_recovery", cap.last_cause);

    // The wall was learned for this endpoint from the server's own number.
    const learned = context_caps.lookup(url, "test-model") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 150_000), learned.input_cap);
    try std.testing.expectEqual(context_caps.Source.server_message, learned.source);
    // ...and the pressure model now triggers below it instead of at the catalog's 155K.
    const p = cc.core_context_pressure.ContextPressure.fromModelWithCap(200_000, 32_000, null, 0, 150_000);
    try std.testing.expect(p.auto_compact_threshold < 150_000);
}

test "L2 context recovery: SSE overflow frame carries the numbers too" {
    context_caps.resetForTest();
    defer context_caps.resetForTest();
    const a = std.testing.allocator;

    const ERROR_SSE =
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Requested token count exceeds the model's maximum context length of 262144 tokens. You requested a total of 262758 tokens: 198758 tokens from the input messages and 64000 tokens for the completion.\"}}\n\n";
    const bodies = [_][]const u8{ ERROR_SSE, SUMMARY_SSE, FINAL_SSE };
    var srv = try harness.MockServer.startCassette(&bodies, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "test-key", "test-model", url);
    defer client.deinit();

    var conv = Conversation.init(a);
    defer conv.deinit();
    const filler = "f" ** 60_000;
    try conv.appendText(.user, "task " ++ filler);
    try conv.appendText(.assistant, "reply " ++ filler);
    try conv.appendText(.user, "current request");

    var cap = Capture{ .allocator = a };
    defer cap.text.deinit(a);
    const backend = cc.ui_backend.UiBackend{ .ctx = @ptrCast(&cap), .emit = Capture.emit, .poll = Capture.poll, .supports_async_wait_notice = false };
    const perm = cc.permission.createContext(.bypass_permissions, a);
    const result = try cc.agent_loop.run(
        &conv,
        client.provider(),
        &.{},
        &perm,
        .{ .max_turns = 2, .colorize = false, .auto_compact_keep_recent = 1 },
        &backend,
        a,
    );
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
    try std.testing.expectEqualStrings("context_window_exceeded_recovery", cap.last_cause);
    const learned = context_caps.lookup(url, "test-model") orelse return error.TestUnexpectedResult;
    // total 262144 − completion 64000 = the prompt cap.
    try std.testing.expectEqual(@as(u64, 198_144), learned.input_cap);
    try std.testing.expectEqual(context_caps.Source.server_message, learned.source);
}

const SMALL_MODEL = "small-window-model";

fn declareSmallWindow(client: *cc.client_mod.Client, a: std.mem.Allocator) !void {
    client.host_capabilities = try cc.image_capability.Declarations.init(a, &.{.{
        .model = SMALL_MODEL,
        .max_input_tokens = 16_384,
        .max_tokens = 4_096,
    }});
}

test "L2 small window: a model with a 16K window sends its sampling request" {
    context_caps.resetForTest();
    defer context_caps.resetForTest();
    const a = std.testing.allocator;

    const bodies = [_][]const u8{FINAL_SSE};
    var srv = try harness.MockServer.startCassette(&bodies, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "test-key", SMALL_MODEL, url);
    defer client.deinit();
    try declareSmallWindow(&client, a);
    try std.testing.expectEqual(@as(u32, 16_384), client.provider().maxInputTokens());
    try std.testing.expectEqual(@as(u32, 4_096), client.provider().maxTokens());

    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "say done");

    var cap = Capture{ .allocator = a };
    defer cap.text.deinit(a);
    const backend = cc.ui_backend.UiBackend{ .ctx = @ptrCast(&cap), .emit = Capture.emit, .poll = Capture.poll, .supports_async_wait_notice = false };
    const perm = cc.permission.createContext(.bypass_permissions, a);
    const result = try cc.agent_loop.run(
        &conv,
        client.provider(),
        &.{},
        &perm,
        .{ .max_turns = 2, .colorize = false },
        &backend,
        a,
    );
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqualStrings("done", cap.text.items);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    const sampling = srv.requestAt(0) orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, sampling.body(), "\"max_tokens\":4096") != null);
    try std.testing.expectEqual(@as(u32, 0), cap.auto_compacts);
}

test "L2 small window: a request at the blocking limit is compacted, not stopped, below the 32K floor" {
    context_caps.resetForTest();
    defer context_caps.resetForTest();
    const a = std.testing.allocator;

    const bodies = [_][]const u8{ SUMMARY_SSE, FINAL_SSE };
    var srv = try harness.MockServer.startCassette(&bodies, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "test-key", SMALL_MODEL, url);
    defer client.deinit();
    try declareSmallWindow(&client, a);

    var conv = Conversation.init(a);
    defer conv.deinit();
    const filler = "f" ** 16_000;
    try conv.appendText(.user, "ORIGINAL_TASK: list the open defects");
    try conv.appendText(.assistant, "ASSISTANT_FILLER_ONE " ++ filler);
    try conv.appendText(.user, "follow-up");
    try conv.appendText(.assistant, "ASSISTANT_FILLER_TWO " ++ filler);
    try conv.appendText(.user, "current request");

    const pressure = cc.core_context_pressure.ContextPressure.fromModel(16_384, 4_096, null, 0);
    try std.testing.expect(pressure.blocking_limit < cc.agent_loop.MIN_AUTO_COMPACT_THRESHOLD);

    var cap = Capture{ .allocator = a };
    defer cap.text.deinit(a);
    const backend = cc.ui_backend.UiBackend{ .ctx = @ptrCast(&cap), .emit = Capture.emit, .poll = Capture.poll, .supports_async_wait_notice = false };
    const perm = cc.permission.createContext(.bypass_permissions, a);
    const result = try cc.agent_loop.run(
        &conv,
        client.provider(),
        &.{},
        &perm,
        .{ .max_turns = 2, .colorize = false, .auto_compact_keep_recent = 1 },
        &backend,
        a,
    );
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqualStrings("done", cap.text.items);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    const summary_req = srv.requestAt(0) orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, summary_req.body(), "Summarize this conversation") != null);
    const sampling = srv.requestAt(1) orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.indexOf(u8, sampling.body(), "SUMMARY_OF_THE_DROPPED_PREFIX") != null);
    try std.testing.expect(std.mem.indexOf(u8, sampling.body(), "ASSISTANT_FILLER_ONE") == null);
    try std.testing.expect(std.mem.indexOf(u8, sampling.body(), "current request") != null);
    try std.testing.expectEqual(@as(u32, 1), cap.auto_compacts);
    try std.testing.expectEqualStrings("pre_sampling_pending_turn_threshold", cap.last_cause);
}

const RecoveryRun = struct {
    stop_reason: cc.agent_loop.StopReason,
    requests: usize,
    learned: ?context_caps.Snapshot,
    max_tokens: u32,
};

fn runRejectedOnce(comptime model: []const u8, comptime reject_body: []const u8) !RecoveryRun {
    const a = std.testing.allocator;
    const bodies = [_][]const u8{ reject_body, SUMMARY_SSE, FINAL_SSE };
    const statuses = [_][]const u8{ "HTTP/1.1 400 Bad Request", "HTTP/1.1 200 OK", "HTTP/1.1 200 OK" };
    var srv = try harness.MockServer.startHttpCassette(&bodies, &statuses);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "test-key", model, url);
    defer client.deinit();

    var conv = Conversation.init(a);
    defer conv.deinit();
    const filler = "f" ** 60_000;
    try conv.appendText(.user, "task " ++ filler);
    try conv.appendText(.assistant, "reply " ++ filler);
    try conv.appendText(.user, "current request");

    var cap = Capture{ .allocator = a };
    defer cap.text.deinit(a);
    const backend = cc.ui_backend.UiBackend{ .ctx = @ptrCast(&cap), .emit = Capture.emit, .poll = Capture.poll, .supports_async_wait_notice = false };
    const perm = cc.permission.createContext(.bypass_permissions, a);
    const result = try cc.agent_loop.run(
        &conv,
        client.provider(),
        &.{},
        &perm,
        .{ .max_turns = 2, .colorize = false, .auto_compact_keep_recent = 1 },
        &backend,
        a,
    );
    return .{
        .stop_reason = result.stop_reason,
        .requests = srv.requestCount(),
        .learned = context_caps.lookup(url, model),
        .max_tokens = client.provider().maxTokens(),
    };
}

test "L2 context recovery: a request ID after the context-length wording is not learned as the server's limit" {
    context_caps.resetForTest();
    defer context_caps.resetForTest();
    const run = try runRejectedOnce(
        "test-model",
        "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"context length exceeded. Request ID: 987654\"}}",
    );
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, run.stop_reason);
    try std.testing.expectEqual(@as(usize, 3), run.requests);
    const learned = run.learned orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(context_caps.Source.observed, learned.source);
    try std.testing.expect(learned.input_cap < 200_000);
}

test "L2 context recovery: a context limit stated in tokens is learned, less the output the request reserves" {
    context_caps.resetForTest();
    defer context_caps.resetForTest();
    const run = try runRejectedOnce(
        "test-model",
        "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Input exceeds the context limit (150000 tokens). Request ID: 987654\"}}",
    );
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, run.stop_reason);
    try std.testing.expectEqual(@as(usize, 3), run.requests);
    const learned = run.learned orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(context_caps.Source.server_message, learned.source);
    try std.testing.expect(run.max_tokens > 0);
    try std.testing.expectEqual(@as(u64, 150_000 - @as(u64, run.max_tokens)), learned.input_cap);
}

test "L2 context recovery: a model name of 129 to 256 bytes keeps the limit the server stated" {
    defer context_caps.resetForTest();
    inline for (.{ "m" ** 129, "m" ** 256 }) |model| {
        context_caps.resetForTest();
        const run = try runRejectedOnce(model, REJECT_BODY);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, run.stop_reason);
        try std.testing.expectEqual(@as(usize, 3), run.requests);
        const learned = run.learned orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u64, 150_000), learned.input_cap);
        try std.testing.expectEqual(context_caps.Source.server_message, learned.source);
    }
}

test "L2 oversized assistant reply: spills full UTF-8 reply to CAS under compaction control and recovers omitted middle via Read and ReadArtifact" {
    context_caps.resetForTest();
    defer context_caps.resetForTest();
    const a = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const session_dir = try std.fmt.allocPrint(a, "{s}/session", .{tmp_root});
    defer a.free(session_dir);
    const work_dir = try std.fmt.allocPrint(a, "{s}/work", .{tmp_root});
    defer a.free(work_dir);
    try cc.util_fs.mkdirParents(session_dir);
    try cc.util_fs.mkdirParents(work_dir);

    var reply_buf: std.ArrayList(u8) = .empty;
    defer reply_buf.deinit(a);
    var line_no: usize = 1;
    var middle_line: usize = 0;
    var middle_byte_offset: usize = 0;
    while (reply_buf.items.len < 2 * 1024 * 1024 + 8192) : (line_no += 1) {
        if (middle_line == 0 and reply_buf.items.len >= 1024 * 1024) {
            middle_line = line_no;
            middle_byte_offset = reply_buf.items.len;
        }
        var lbuf: [160]u8 = undefined;
        const line = try std.fmt.bufPrint(
            &lbuf,
            "Line {d:0>6} — αβγ — 中文校验 — 🛰️ MIDDLE_MARKER_{d:0>6}\n",
            .{ line_no, line_no },
        );
        try reply_buf.appendSlice(a, line);
    }
    const huge = reply_buf.items;
    const expected_sha = cc.tool_result_artifact.sha256Hex(huge);
    const blob_path = try std.fmt.allocPrint(a, "{s}/tool-results/sha256/{s}.blob", .{ session_dir, &expected_sha });
    defer a.free(blob_path);
    const artifact_id = try std.fmt.allocPrint(a, "sha256:{s}", .{&expected_sha});
    defer a.free(artifact_id);
    const middle_marker = try std.fmt.allocPrint(a, "MIDDLE_MARKER_{d:0>6}", .{middle_line});
    defer a.free(middle_marker);

    var escaped_path_writer: std.Io.Writer.Allocating = .init(a);
    defer escaped_path_writer.deinit();
    try cc.util_json.writeJsonString(&escaped_path_writer.writer, blob_path);
    const json_blob_path = escaped_path_writer.written();

    const read_args_json = try std.fmt.allocPrint(
        a,
        "{{\"file_path\":{s},\"offset\":{d},\"limit\":3}}",
        .{ json_blob_path, middle_line },
    );
    defer a.free(read_args_json);
    var escaped_read_args: std.Io.Writer.Allocating = .init(a);
    defer escaped_read_args.deinit();
    try cc.util_json.writeJsonString(&escaped_read_args.writer, read_args_json);

    const artifact_line_end = (std.mem.indexOfScalarPos(u8, huge, middle_byte_offset, '\n') orelse huge.len - 1) + 1;
    const artifact_args_json = try std.fmt.allocPrint(
        a,
        "{{\"artifact_id\":\"{s}\",\"offset\":{d},\"limit\":{d}}}",
        .{ artifact_id, middle_byte_offset, artifact_line_end - middle_byte_offset },
    );
    defer a.free(artifact_args_json);
    var escaped_artifact_args: std.Io.Writer.Allocating = .init(a);
    defer escaped_artifact_args.deinit();
    try cc.util_json.writeJsonString(&escaped_artifact_args.writer, artifact_args_json);

    const tool_calls_sse = try std.fmt.allocPrint(
        a,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"m1\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{{\"input_tokens\":100,\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"toolu_read_file\",\"name\":\"Read\",\"input\":{{}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"toolu_read_cas\",\"name\":\"ReadArtifact\",\"input\":{{}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":1}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":20}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{ escaped_read_args.written(), escaped_artifact_args.written() },
    );
    defer a.free(tool_calls_sse);

    const bodies = [_][]const u8{ tool_calls_sse, textSse("recovered middle lines") };
    var srv = try harness.MockServer.startCassette(&bodies, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "test-key", "test-model", url);
    defer client.deinit();

    const signed_reasoning = "{\"type\":\"reasoning\",\"id\":\"rs_l2_keep\",\"encrypted_content\":\"SIGNED_REASONING_PAYLOAD\"}";
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "write the full report");
    const assistant_blocks = try a.alloc(cc.message.Block, 2);
    assistant_blocks[0] = .{ .reasoning_item = .{
        .model = try a.dupe(u8, "test-model"),
        .json = try a.dupe(u8, signed_reasoning),
    } };
    assistant_blocks[1] = .{ .text = try a.dupe(u8, huge) };
    try conv.append(.{ .role = .assistant, .blocks = assistant_blocks });
    try conv.appendText(.user, "inspect the middle of your report");

    const defs = try cc.tools.toToolDefinitions(a);
    defer a.free(defs);
    var perm = cc.permission.createContext(.default, a);
    perm.no_interactive_prompt = true;
    var recorder = cc.compaction_control.Recorder{};
    var cap = Capture{ .allocator = a };
    defer cap.text.deinit(a);
    const backend = cc.ui_backend.UiBackend{
        .ctx = @ptrCast(&cap),
        .emit = Capture.emit,
        .poll = Capture.poll,
        .supports_async_wait_notice = false,
    };

    const result = try cc.agent_loop.run(&conv, client.provider(), defs, &perm, .{
        .max_turns = 3,
        .colorize = false,
        .cwd_abs = work_dir,
        .home_dir = work_dir,
        .artifact_root = session_dir,
        .compaction_control = recorder.control(),
    }, &backend, a);

    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqualStrings("recovered middle lines", cap.text.items);
    try std.testing.expectEqual(@as(u32, 1), recorder.committed);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());

    const first_body = (srv.requestAt(0) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(first_body.len < 200_000);
    try std.testing.expect(std.mem.indexOf(u8, first_body, middle_marker) == null);
    try std.testing.expect(std.mem.indexOf(u8, first_body, artifact_id) != null);

    const second_body = (srv.requestAt(1) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.count(u8, second_body, middle_marker) >= 2);
    for (conv.messages.items[4].blocks) |b| {
        try std.testing.expect(!b.tool_result.is_error);
        try std.testing.expect(std.mem.indexOf(u8, b.tool_result.content, middle_marker) != null);
    }

    try std.testing.expectEqualStrings(signed_reasoning, conv.messages.items[1].blocks[0].reasoning_item.json);
    const stored_blob = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, blob_path, a, .limited(4 * 1024 * 1024));
    defer a.free(stored_blob);
    try std.testing.expectEqualStrings(huge, stored_blob);
}
