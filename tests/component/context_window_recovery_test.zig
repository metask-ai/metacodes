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

const MidstreamCapture = struct {
    allocator: std.mem.Allocator,
    auto_compacts: u32 = 0,
    last_cause: []const u8 = "",
    retry_notices: u32 = 0,
    retracted_notices: u32 = 0,
    last_retry_reason: cc.ui_event.RetryReason = .connection_failed,
    thinking_discarded_count: u32 = 0,
    thinking_discarded_bytes: u64 = 0,
    dispositions: std.ArrayList(cc.output_semantics.Disposition) = .empty,
    abort_on_stream_done: ?*cc.util_abort.AbortSignal = null,
    abort_on_auto_compact: ?*cc.util_abort.AbortSignal = null,

    fn deinit(self: *MidstreamCapture) void {
        self.dispositions.deinit(self.allocator);
    }

    fn emit(ctx: *anyopaque, _: cc.session_id.SessionId, ev: cc.ui_backend.CoreEvent) void {
        const self: *MidstreamCapture = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .auto_compact => |c| {
                self.auto_compacts += 1;
                self.last_cause = c.cause;
                if (self.abort_on_auto_compact) |sig| sig.abort(.user_interrupt);
            },
            .retry_notice => |r| {
                self.retry_notices += 1;
                if (r.retracted_visible_output) self.retracted_notices += 1;
                self.last_retry_reason = r.reason;
            },
            .thinking_discarded => |d| {
                self.thinking_discarded_count += 1;
                self.thinking_discarded_bytes += d.bytes;
            },
            .output_segment_end => |e| self.dispositions.append(self.allocator, e.disposition) catch {},
            .stream_done => {
                if (self.abort_on_stream_done) |sig| sig.abort(.user_interrupt);
            },
            else => {},
        }
    }

    fn poll(_: *anyopaque, _: cc.session_id.SessionId) ?cc.ui_event.UiEvent {
        return null;
    }

    fn backend(self: *MidstreamCapture) cc.ui_backend.UiBackend {
        return .{ .ctx = @ptrCast(self), .emit = emit, .poll = poll, .supports_async_wait_notice = false };
    }
};

const RunSaveHook = @typeInfo(@FieldType(cc.agent_loop.Options, "run_save")).optional.child;
const RunSaveFn = @typeInfo(@FieldType(RunSaveHook, "saveFn")).pointer.child;
const RunSavePoint = @typeInfo(RunSaveFn).@"fn".params[2].type.?;

const TranscriptRunSave = struct {
    writer: *cc.transcript.Writer,
    saved: usize = 0,

    fn save(raw: *anyopaque, conv: *const Conversation, _: RunSavePoint) void {
        const self: *TranscriptRunSave = @ptrCast(@alignCast(raw));
        self.writer.flush(conv);
        self.saved += 1;
    }

    fn hook(self: *TranscriptRunSave) RunSaveHook {
        return .{ .ctx = @ptrCast(self), .saveFn = save };
    }
};

fn openaiChatTextSse(comptime text: []const u8) []const u8 {
    return "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"" ++ text ++ "\"},\"finish_reason\":null}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":40,\"completion_tokens\":6}}\n\n" ++
        "data: [DONE]\n\n";
}

fn openaiResponsesTextSse(comptime text: []const u8) []const u8 {
    return "data: {\"type\":\"response.output_text.delta\",\"delta\":\"" ++ text ++ "\"}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_ok\",\"usage\":{\"input_tokens\":40,\"output_tokens\":6}}}\n\n";
}

fn seedLongConversationWithSignedReasoning(
    a: std.mem.Allocator,
    conv: *Conversation,
    model: []const u8,
    signed_json: []const u8,
) !void {
    const filler = "f" ** 60_000;
    try conv.appendText(.user, "ORIGINAL_OPENAI_TASK " ++ filler);
    try conv.appendText(.assistant, "OLD_REPLY_ONE " ++ filler);
    try conv.appendText(.user, "FOLLOW_UP_ONE " ++ filler);
    try conv.appendText(.assistant, "OLD_REPLY_TWO " ++ filler);
    try conv.appendText(.user, "recent question");
    const blocks = try a.alloc(cc.message.Block, 2);
    blocks[0] = .{ .reasoning_item = .{
        .model = try a.dupe(u8, model),
        .json = try a.dupe(u8, signed_json),
    } };
    blocks[1] = .{ .text = try a.dupe(u8, "recent assistant reply") };
    try conv.append(.{ .role = .assistant, .blocks = blocks });
    try conv.appendText(.user, "current request");
}

test "L2 OpenAI mid-stream context recovery: Chat and Responses compact once, discard partial text/thinking/tools/reasoning from transcript, preserve kept signed reasoning, and emit retraction notice once" {
    const a = std.testing.allocator;
    const kept_signed = "{\"type\":\"reasoning\",\"id\":\"rs_kept_1\",\"encrypted_content\":\"KEPT_SIGNED_REASONING_PAYLOAD\"}";

    const Case = struct {
        protocol: cc.types_mod.OpenAIProtocol,
        model: []const u8,
        cut_sse: []const u8,
        summary_sse: []const u8,
        final_sse: []const u8,
        expects_retraction_notice: bool,
        expected_thinking_discarded: u64,
    };

    const chat_cut_finish =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"CUT_THINKING_FRAGMENT\",\"content\":\"CUT_TEXT_FRAGMENT\",\"tool_calls\":[{\"index\":0,\"id\":\"call_cut\",\"function\":{\"name\":\"Read\",\"arguments\":\"{\\\"file_path\\\":\\\"CUT_TOOL_ARG\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"model_length\"}],\"usage\":{\"prompt_tokens\":95000,\"completion_tokens\":400}}\n\n" ++
        "data: [DONE]\n\n";

    const chat_cut_error =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"CUT_THINKING_FRAGMENT\",\"content\":\"CUT_TEXT_FRAGMENT\",\"tool_calls\":[{\"index\":0,\"id\":\"call_cut\",\"function\":{\"name\":\"Read\",\"arguments\":\"{\\\"file_path\\\":\\\"CUT_TOOL_ARG\"}}]}}]}\n\n" ++
        "data: {\"error\":{\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\",\"message\":\"prompt is too long: 95000 tokens > 85000 maximum\"}}\n\n";

    const resp_cut_incomplete =
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"rs_cut_bad\",\"encrypted_content\":\"CUT_REASONING_ENCRYPTED\"}}\n\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"CUT_TEXT_FRAGMENT\"}\n\n" ++
        "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"call_id\":\"call_cut\",\"name\":\"Read\"}}\n\n" ++
        "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":1,\"delta\":\"{\\\"file_path\\\":\\\"CUT_TOOL_ARG\"}\n\n" ++
        "data: {\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"model_length\"},\"usage\":{\"input_tokens\":95000,\"output_tokens\":400}}}\n\n";

    const resp_cut_failed =
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"rs_cut_bad\",\"encrypted_content\":\"CUT_REASONING_ENCRYPTED\"}}\n\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"CUT_TEXT_FRAGMENT\"}\n\n" ++
        "data: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Input exceeds the context limit (85000 tokens).\"}}}\n\n";

    const resp_silent_incomplete =
        "data: {\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"max_input_tokens\"},\"usage\":{\"input_tokens\":95000,\"output_tokens\":0}}}\n\n";

    const cases = [_]Case{
        .{
            .protocol = .chat_completions,
            .model = "deepseek-reasoner",
            .cut_sse = chat_cut_finish,
            .summary_sse = openaiChatTextSse("OPENAI_SUMMARY_CHAT"),
            .final_sse = openaiChatTextSse("recovered answer"),
            .expects_retraction_notice = true,
            .expected_thinking_discarded = "CUT_THINKING_FRAGMENT".len,
        },
        .{
            .protocol = .chat_completions,
            .model = "deepseek-reasoner",
            .cut_sse = chat_cut_error,
            .summary_sse = openaiChatTextSse("OPENAI_SUMMARY_CHAT_ERR"),
            .final_sse = openaiChatTextSse("recovered answer"),
            .expects_retraction_notice = true,
            .expected_thinking_discarded = "CUT_THINKING_FRAGMENT".len,
        },
        .{
            .protocol = .responses,
            .model = "gpt-5",
            .cut_sse = resp_cut_incomplete,
            .summary_sse = openaiResponsesTextSse("OPENAI_SUMMARY_RESP"),
            .final_sse = openaiResponsesTextSse("recovered answer"),
            .expects_retraction_notice = true,
            .expected_thinking_discarded = 0,
        },
        .{
            .protocol = .responses,
            .model = "gpt-5",
            .cut_sse = resp_cut_failed,
            .summary_sse = openaiResponsesTextSse("OPENAI_SUMMARY_RESP_ERR"),
            .final_sse = openaiResponsesTextSse("recovered answer"),
            .expects_retraction_notice = true,
            .expected_thinking_discarded = 0,
        },
        .{
            .protocol = .responses,
            .model = "gpt-5",
            .cut_sse = resp_silent_incomplete,
            .summary_sse = openaiResponsesTextSse("OPENAI_SUMMARY_SILENT"),
            .final_sse = openaiResponsesTextSse("recovered answer"),
            .expects_retraction_notice = false,
            .expected_thinking_discarded = 0,
        },
    };

    for (cases) |case| {
        context_caps.resetForTest();
        defer context_caps.resetForTest();

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const tmp_root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
        const sessions_dir = try std.fmt.allocPrint(a, "{s}/sessions", .{tmp_root});
        defer a.free(sessions_dir);
        const work_dir = try std.fmt.allocPrint(a, "{s}/work", .{tmp_root});
        defer a.free(work_dir);
        try cc.util_fs.mkdirParents(sessions_dir);
        try cc.util_fs.mkdirParents(work_dir);

        const bodies = [_][]const u8{ case.cut_sse, case.summary_sse, case.final_sse };
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);

        _ = context_caps.learnInputCapWith(url, case.model, 90_000, .server_message, .input_limit);

        var io_runtime = @import("platform").signal.threadedIo(a, .{});
        defer io_runtime.deinit();
        var client = cc.api_openai.OpenAIClient.init(a, io_runtime.io(), "test-key", case.model, url);
        defer client.deinit();
        client.protocol = case.protocol;

        var conv = Conversation.init(a);
        defer conv.deinit();
        try seedLongConversationWithSignedReasoning(a, &conv, case.model, kept_signed);

        const sid = cc.session_id.SessionId.fromSlice("0123456789abcdef01234567").?;
        var writer = try cc.transcript.Writer.init(a, work_dir, .{ .path = sessions_dir }, case.model, sid);
        defer writer.deinit();
        var run_saver = TranscriptRunSave{ .writer = &writer };

        var ledger = cc.output_semantics.Ledger.init(a);
        defer ledger.deinit();
        var cap = MidstreamCapture{ .allocator = a };
        defer cap.deinit();
        const backend = cap.backend();
        const perm = cc.permission.createContext(.bypass_permissions, a);

        const result = try cc.agent_loop.run(
            &conv,
            client.provider(),
            &.{},
            &perm,
            .{
                .max_turns = 2,
                .colorize = false,
                .auto_compact_keep_recent = 3,
                .output_ledger = &ledger,
                .run_save = run_saver.hook(),
                .artifact_root = writer.dir,
            },
            &backend,
            a,
        );
        writer.flush(&conv);

        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
        try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
        try std.testing.expectEqualStrings("recovered answer", ledger.finalText().?);
        try std.testing.expectEqual(@as(u32, 1), cap.auto_compacts);
        try std.testing.expectEqualStrings("context_window_exceeded_recovery", cap.last_cause);
        try std.testing.expectEqualSlices(
            cc.output_semantics.Disposition,
            &.{ .discarded, .final },
            cap.dispositions.items,
        );

        const learned_after = context_caps.lookup(url, case.model) orelse return error.TestUnexpectedResult;
        try std.testing.expect(learned_after.input_cap <= 90_000);

        if (case.expects_retraction_notice) {
            try std.testing.expectEqual(@as(u32, 1), cap.retry_notices);
            try std.testing.expectEqual(@as(u32, 1), cap.retracted_notices);
            try std.testing.expectEqual(cc.ui_event.RetryReason.stream_interrupted, cap.last_retry_reason);
        } else {
            try std.testing.expectEqual(@as(u32, 0), cap.retry_notices);
            try std.testing.expectEqual(@as(u32, 0), cap.retracted_notices);
        }
        try std.testing.expectEqual(
            @as(u32, if (case.expected_thinking_discarded > 0) 1 else 0),
            cap.thinking_discarded_count,
        );
        try std.testing.expectEqual(case.expected_thinking_discarded, cap.thinking_discarded_bytes);

        try std.testing.expectEqualStrings(kept_signed, conv.messages.items[5].blocks[0].reasoning_item.json);
        const retry_body = (srv.requestAt(2) orelse return error.NoRequestCaptured).body();
        if (case.protocol == .responses) {
            try std.testing.expect(std.mem.indexOf(u8, retry_body, "KEPT_SIGNED_REASONING_PAYLOAD") != null);
        }
        if (case.expects_retraction_notice) {
            try std.testing.expect(std.mem.indexOf(u8, retry_body, cc.agent_loop.RESTART_AFTER_STREAM_CUT) != null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, retry_body, cc.agent_loop.RESTART_AFTER_STREAM_CUT) == null);
        }

        for ([_][]const u8{
            "CUT_TEXT_FRAGMENT",
            "CUT_THINKING_FRAGMENT",
            "CUT_TOOL_ARG",
            "CUT_REASONING_ENCRYPTED",
        }) |forbidden| {
            try std.testing.expect(std.mem.indexOf(u8, retry_body, forbidden) == null);
            for (conv.messages.items) |m| {
                for (m.blocks) |b| switch (b) {
                    .text => |t| try std.testing.expect(std.mem.indexOf(u8, t, forbidden) == null),
                    .thinking => |t| try std.testing.expect(std.mem.indexOf(u8, t, forbidden) == null),
                    .tool_use => |tu| try std.testing.expect(std.mem.indexOf(u8, tu.input, forbidden) == null),
                    .reasoning_item => |ri| try std.testing.expect(std.mem.indexOf(u8, ri.json, forbidden) == null),
                    else => {},
                };
            }
        }

        const transcript_path = try std.fmt.allocPrint(a, "{s}/transcript.jsonl", .{writer.dir});
        defer a.free(transcript_path);
        const transcript_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, transcript_path, a, .limited(4 * 1024 * 1024));
        defer a.free(transcript_bytes);
        for ([_][]const u8{
            "CUT_TEXT_FRAGMENT",
            "CUT_THINKING_FRAGMENT",
            "CUT_TOOL_ARG",
            "CUT_REASONING_ENCRYPTED",
        }) |forbidden| {
            try std.testing.expect(std.mem.indexOf(u8, transcript_bytes, forbidden) == null);
        }
        try std.testing.expect(std.mem.indexOf(u8, transcript_bytes, "recovered answer") != null);
    }
}

test "L2 OpenAI mid-stream context recovery: second context overflow after compaction stops immediately at api_error without a second compaction" {
    const a = std.testing.allocator;
    const kept_signed = "{\"type\":\"reasoning\",\"id\":\"rs_kept_cb\",\"encrypted_content\":\"KEPT_SIGNED_CB\"}";
    const cut_sse =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"CUT_ATTEMPT\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"model_length\"}],\"usage\":{\"prompt_tokens\":90000,\"completion_tokens\":20}}\n\n" ++
        "data: [DONE]\n\n";

    for ([_]bool{ false, true }) |with_control| {
        context_caps.resetForTest();
        defer context_caps.resetForTest();

        const bodies = [_][]const u8{ cut_sse, openaiChatTextSse("SUMMARY_ONCE"), cut_sse };
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);

        var io_runtime = @import("platform").signal.threadedIo(a, .{});
        defer io_runtime.deinit();
        var client = cc.api_openai.OpenAIClient.init(a, io_runtime.io(), "test-key", "gpt-4o", url);
        defer client.deinit();

        var conv = Conversation.init(a);
        defer conv.deinit();
        try seedLongConversationWithSignedReasoning(a, &conv, "gpt-4o", kept_signed);

        var recorder = cc.compaction_control.Recorder{};
        var ledger = cc.output_semantics.Ledger.init(a);
        defer ledger.deinit();
        var cap = MidstreamCapture{ .allocator = a };
        defer cap.deinit();
        const backend = cap.backend();
        const perm = cc.permission.createContext(.bypass_permissions, a);

        const result = try cc.agent_loop.run(
            &conv,
            client.provider(),
            &.{},
            &perm,
            .{
                .max_turns = 2,
                .colorize = false,
                .auto_compact_keep_recent = 3,
                .output_ledger = &ledger,
                .compaction_control = if (with_control) recorder.control() else null,
            },
            &backend,
            a,
        );

        try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, result.stop_reason);
        try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 1), cap.auto_compacts);
        try std.testing.expectEqual(@as(u32, 1), cap.retracted_notices);
        try std.testing.expect(ledger.finalText() == null);
    }
}

test "L2 OpenAI mid-stream context recovery: user abort before compaction or right after compaction stops immediately with zero extra requests" {
    const a = std.testing.allocator;
    const kept_signed = "{\"type\":\"reasoning\",\"id\":\"rs_kept_abort\",\"encrypted_content\":\"KEPT_SIGNED_ABORT\"}";
    const cut_sse =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"PARTIAL_VISIBLE\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"model_length\"}],\"usage\":{\"prompt_tokens\":90000,\"completion_tokens\":20}}\n\n" ++
        "data: [DONE]\n\n";

    const BoundaryCounter = struct {
        provider_before: u32 = 0,
        fn emit(raw: *anyopaque, event: cc.execution_effect.BoundaryEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .before => |op| if (op == .provider_request) {
                    self.provider_before += 1;
                },
                .after => {},
            }
            return true;
        }
        fn boundary(self: *@This()) cc.execution_effect.Boundary {
            return .{ .ctx = @ptrCast(self), .emitFn = emit };
        }
    };

    {
        context_caps.resetForTest();
        defer context_caps.resetForTest();

        const bodies = [_][]const u8{ cut_sse, openaiChatTextSse("UNEXPECTED_SUMMARY") };
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);

        var io_runtime = @import("platform").signal.threadedIo(a, .{});
        defer io_runtime.deinit();
        var client = cc.api_openai.OpenAIClient.init(a, io_runtime.io(), "test-key", "gpt-4o", url);
        defer client.deinit();

        var conv = Conversation.init(a);
        defer conv.deinit();
        try seedLongConversationWithSignedReasoning(a, &conv, "gpt-4o", kept_signed);

        var abort = cc.util_abort.AbortSignal.init();
        var counter = BoundaryCounter{};
        var cap = MidstreamCapture{ .allocator = a, .abort_on_stream_done = &abort };
        defer cap.deinit();
        const backend = cap.backend();
        const perm = cc.permission.createContext(.bypass_permissions, a);

        const result = try cc.agent_loop.run(
            &conv,
            client.provider(),
            &.{},
            &perm,
            .{
                .max_turns = 2,
                .colorize = false,
                .auto_compact_keep_recent = 3,
                .abort = &abort,
                .execution_boundary = counter.boundary(),
            },
            &backend,
            a,
        );

        try std.testing.expectEqual(cc.agent_loop.StopReason.aborted, result.stop_reason);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 0), cap.auto_compacts);
        try std.testing.expectEqual(@as(u32, 1), counter.provider_before);
        try std.testing.expectEqualSlices(cc.output_semantics.Disposition, &.{.partial}, cap.dispositions.items);
    }

    {
        context_caps.resetForTest();
        defer context_caps.resetForTest();

        const bodies = [_][]const u8{ cut_sse, openaiChatTextSse("SUMMARY_DONE"), openaiChatTextSse("UNEXPECTED_RETRY") };
        var srv = try harness.MockServer.startCassette(&bodies, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);

        var io_runtime = @import("platform").signal.threadedIo(a, .{});
        defer io_runtime.deinit();
        var client = cc.api_openai.OpenAIClient.init(a, io_runtime.io(), "test-key", "gpt-4o", url);
        defer client.deinit();

        var conv = Conversation.init(a);
        defer conv.deinit();
        try seedLongConversationWithSignedReasoning(a, &conv, "gpt-4o", kept_signed);

        var abort = cc.util_abort.AbortSignal.init();
        var counter = BoundaryCounter{};
        var cap = MidstreamCapture{ .allocator = a, .abort_on_auto_compact = &abort };
        defer cap.deinit();
        const backend = cap.backend();
        const perm = cc.permission.createContext(.bypass_permissions, a);

        const result = try cc.agent_loop.run(
            &conv,
            client.provider(),
            &.{},
            &perm,
            .{
                .max_turns = 2,
                .colorize = false,
                .auto_compact_keep_recent = 3,
                .abort = &abort,
                .execution_boundary = counter.boundary(),
            },
            &backend,
            a,
        );

        try std.testing.expectEqual(cc.agent_loop.StopReason.aborted, result.stop_reason);
        try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
        try std.testing.expectEqual(@as(u32, 1), cap.auto_compacts);
        try std.testing.expectEqual(@as(u32, 0), cap.retry_notices);
        try std.testing.expectEqual(@as(u32, 1), counter.provider_before);
        for (conv.messages.items) |m| {
            for (m.blocks) |b| if (b == .text) {
                try std.testing.expect(std.mem.indexOf(u8, b.text, cc.agent_loop.RESTART_AFTER_STREAM_CUT) == null);
            };
        }
    }
}
