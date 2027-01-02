const std = @import("std");
const harness = @import("harness");
const cc = @import("test_core");

const SpanFile = harness.span_file.SpanFile;
const Span = harness.span_file.Span;
const Event = harness.span_file.Event;

const KEY = "span-attempt-key-0001";
const REFRESHED = "span-attempt-refreshed-0002";
const REQUEST_ID = "req-span-attempt-0003";
const MODEL = "span-attempt-model";
const PROMPT = "say hi";

const TOKEN_EXPIRED_BODY = "{\"error\":{\"code\":\"token_expired\",\"message\":\"the access token has expired\"}}";
const REJECTION_MARKER = "REJECTION_TEXT_MUST_NOT_BE_RECORDED";
const REJECTED_BODY = "{\"error\":{\"code\":\"invalid_request_body\",\"message\":\"请求体必须是 JSON 且包含 model " ++ REJECTION_MARKER ++ "\"}}";
const CACHE_CONTROL_REJECTED_BODY = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"cache_control is not supported on this route\"}}";

const Wire = enum { anthropic, openai_chat, openai_responses };

fn complete(comptime wire: Wire) []const u8 {
    return switch (wire) {
        .anthropic => "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}\n\n" ++
            "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
            "data: {\"type\":\"message_stop\"}\n\n",
        .openai_chat => "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"hi\"},\"finish_reason\":null}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
            "data: [DONE]\n\n",
        .openai_responses => "event: response.output_text.delta\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"delta\":\"hi\"}\n\n" ++
            "event: response.completed\n" ++
            "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":2}}}\n\n",
    };
}

const Refresher = struct {
    calls: u32 = 0,

    fn refresh(ctx: *anyopaque, allocator: std.mem.Allocator, stale: []const u8) anyerror![]u8 {
        const self: *Refresher = @ptrCast(@alignCast(ctx));
        try std.testing.expectEqualStrings(KEY, stale);
        self.calls += 1;
        return allocator.dupe(u8, REFRESHED);
    }
};

const NullBackend = struct {
    fn emit(_: *anyopaque, _: cc.session_id.SessionId, _: cc.ui_backend.CoreEvent) void {}
    fn poll(_: *anyopaque, _: cc.session_id.SessionId) ?cc.ui_event.UiEvent {
        return null;
    }
};

const Traced = struct {
    stop_reason: cc.agent_loop.StopReason,
    jsonl: []u8,
    spans: SpanFile,

    fn deinit(self: *Traced) void {
        self.spans.deinit();
        std.testing.allocator.free(self.jsonl);
    }

    fn onlyChat(self: *const Traced) !Span {
        var buf: [4]Span = undefined;
        const chats = self.spans.named("chat ", &buf);
        try std.testing.expectEqual(@as(usize, 1), chats.len);
        return chats[0];
    }
};

fn runTraced(comptime wire: Wire, url: []const u8, refresher: ?*Refresher) !Traced {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    const io = io_rt.io();
    switch (wire) {
        .anthropic => {
            var client = cc.client_mod.Client.initWithBaseUrl(a, io, KEY, MODEL, url);
            defer client.deinit();
            if (refresher) |r| client.setRefreshCallback(@ptrCast(r), Refresher.refresh);
            return runWith(client.provider());
        },
        .openai_chat, .openai_responses => {
            var client = cc.api_openai.OpenAIClient.init(a, io, KEY, MODEL, url);
            defer client.deinit();
            if (wire == .openai_responses) client.protocol = .responses;
            if (refresher) |r| client.setRefreshCallback(@ptrCast(r), Refresher.refresh);
            return runWith(client.provider());
        },
    }
}

fn runWith(provider: cc.api_provider.Provider) !Traced {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];

    var conversation = cc.conversation.Conversation.init(a);
    defer conversation.deinit();
    try conversation.appendText(.user, PROMPT);
    const perm = cc.permission.createContext(.bypass_permissions, a);
    var sink: u8 = 0;
    const backend = cc.ui_backend.UiBackend{ .ctx = @ptrCast(&sink), .emit = NullBackend.emit, .poll = NullBackend.poll, .supports_async_wait_notice = false };
    const result = try cc.agent_loop.run(&conversation, provider, &.{}, &perm, .{
        .max_turns = 1,
        .colorize = false,
        .emit_tool_cards = false,
        .telemetry = .{ .session_dir = dir },
    }, &backend, a);

    const jsonl = try tmp.dir.readFileAlloc(std.testing.io, cc.telemetry.store.FILE_NAME, a, .limited(4 * 1024 * 1024));
    errdefer a.free(jsonl);
    return .{ .stop_reason = result.stop_reason, .jsonl = jsonl, .spans = try SpanFile.parse(a, jsonl) };
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn expectAbsent(jsonl: []const u8, secret: []const u8) !void {
    if (std.mem.indexOf(u8, jsonl, secret) != null) {
        std.debug.print("span store contains {s}\n", .{secret});
        return error.SecretInSpanStore;
    }
}

fn expectNoRequestBody(jsonl: []const u8, body: []const u8) !void {
    const a = std.testing.allocator;
    try expectAbsent(jsonl, body);
    const quoted = try std.json.Stringify.valueAlloc(a, body, .{});
    defer a.free(quoted);
    try expectAbsent(jsonl, quoted[1 .. quoted.len - 1]);
}

fn expectSend(event: Event, kind: []const u8, request_body: []const u8, status: i64) !void {
    try std.testing.expectEqualStrings(kind, try event.requireString("metacodes.request.attempt.kind"));
    try std.testing.expectEqual(@as(i64, @intCast(request_body.len)), try event.requireInt("http.request.body.size"));
    try std.testing.expectEqualStrings(&sha256Hex(request_body), try event.requireString("metacodes.request.body.sha256"));
    try std.testing.expectEqual(status, try event.requireInt("http.response.status_code"));
}

fn tokenReplayIsOneSpanWithTwoIdenticalSends(comptime wire: Wire) !void {
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startHttpCassette(
        &[_][]const u8{ TOKEN_EXPIRED_BODY, complete(wire) },
        &[_][]const u8{ "HTTP/1.1 401 Unauthorized", "HTTP/1.1 200 OK" },
    );
    defer srv.stop();
    srv.extra_response_headers = "x-metask-request-id: " ++ REQUEST_ID ++ "\r\n";
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var refresher: Refresher = .{};
    var traced = try runTraced(wire, url, &refresher);
    defer traced.deinit();

    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, traced.stop_reason);
    try std.testing.expectEqual(@as(u32, 1), refresher.calls);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    const first_body = (srv.requestAt(0) orelse return error.NoRequestCaptured).body();
    const replay_body = (srv.requestAt(1) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, (srv.requestAt(1) orelse unreachable).raw, REFRESHED) != null);

    const chat = try traced.onlyChat();
    try std.testing.expectEqualStrings("success", try chat.requireString("metacodes.request.outcome"));
    try std.testing.expectEqual(@as(i64, 2), try chat.requireInt("metacodes.request.attempts"));
    try std.testing.expectEqual(@as(i64, 200), try chat.requireInt("http.response.status_code"));
    try std.testing.expectEqualStrings(REQUEST_ID, try chat.requireString("metacodes.request.server_request_id"));
    var buf: [4]Event = undefined;
    const sends = chat.events("request_attempt", &buf);
    try std.testing.expectEqual(@as(usize, 2), sends.len);
    try expectSend(sends[0], "first", first_body, 401);
    try std.testing.expectEqualStrings("token_expired", try sends[0].requireString("metacodes.request.error_code"));
    try std.testing.expectEqualStrings(REQUEST_ID, try sends[0].requireString("metacodes.request.server_request_id"));
    try expectSend(sends[1], "token_replay", replay_body, 200);
    try std.testing.expect(sends[1].string("metacodes.request.error_code") == null);
    try std.testing.expectEqualStrings(try sends[0].requireString("metacodes.request.body.sha256"), try sends[1].requireString("metacodes.request.body.sha256"));
    try std.testing.expectEqual(@as(i64, 1), try sends[0].requireInt("metacodes.request.attempt"));
    try std.testing.expectEqual(@as(i64, 2), try sends[1].requireInt("metacodes.request.attempt"));

    try expectAbsent(traced.jsonl, KEY);
    try expectAbsent(traced.jsonl, REFRESHED);
    try expectNoRequestBody(traced.jsonl, first_body);
    try expectAbsent(traced.jsonl, "the access token has expired");
}

test "L2 request attempts: a token refresh replay is one chat span whose two sends carry the same bytes, first then token_replay" {
    inline for ([_]Wire{ .anthropic, .openai_chat, .openai_responses }) |wire| {
        tokenReplayIsOneSpanWithTwoIdenticalSends(wire) catch |err| {
            std.debug.print("wire {s} failed: {s}\n", .{ @tagName(wire), @errorName(err) });
            return err;
        };
    }
}

fn rejectionRecordsStatusAndCodeOnly(comptime wire: Wire) !void {
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startHttpCassette(
        &[_][]const u8{REJECTED_BODY},
        &[_][]const u8{"HTTP/1.1 400 Bad Request"},
    );
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var traced = try runTraced(wire, url, null);
    defer traced.deinit();

    try std.testing.expectEqual(cc.agent_loop.StopReason.api_error, traced.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    const body = (srv.requestAt(0) orelse return error.NoRequestCaptured).body();

    const chat = try traced.onlyChat();
    try std.testing.expectEqualStrings("api_error", try chat.requireString("metacodes.request.outcome"));
    try std.testing.expectEqual(@as(i64, 400), try chat.requireInt("http.response.status_code"));
    try std.testing.expectEqualStrings("invalid_request_body", try chat.requireString("metacodes.request.error_code"));
    try std.testing.expectEqual(@as(i64, 1), try chat.requireInt("metacodes.request.attempts"));
    var buf: [4]Event = undefined;
    const sends = chat.events("request_attempt", &buf);
    try std.testing.expectEqual(@as(usize, 1), sends.len);
    try expectSend(sends[0], "first", body, 400);
    try std.testing.expectEqualStrings("invalid_request_body", try sends[0].requireString("metacodes.request.error_code"));

    try expectAbsent(traced.jsonl, REJECTION_MARKER);
    try expectAbsent(traced.jsonl, "请求体必须是");
    try expectAbsent(traced.jsonl, KEY);
    try expectNoRequestBody(traced.jsonl, body);
}

test "L2 request attempts: a gateway 400 puts its status and code on the chat span, never the request body or the error text" {
    inline for ([_]Wire{ .anthropic, .openai_chat }) |wire| {
        rejectionRecordsStatusAndCodeOnly(wire) catch |err| {
            std.debug.print("wire {s} failed: {s}\n", .{ @tagName(wire), @errorName(err) });
            return err;
        };
    }
}

test "L2 request attempts: a resend without cache_control is recorded as cache_control_retry with the new body's digest" {
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startHttpCassette(
        &[_][]const u8{ CACHE_CONTROL_REJECTED_BODY, complete(.anthropic) },
        &[_][]const u8{ "HTTP/1.1 400 Bad Request", "HTTP/1.1 200 OK" },
    );
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var traced = try runTraced(.anthropic, url, null);
    defer traced.deinit();

    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, traced.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    const with_cache_control = (srv.requestAt(0) orelse return error.NoRequestCaptured).body();
    const without = (srv.requestAt(1) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, with_cache_control, "cache_control") != null);
    try std.testing.expect(std.mem.indexOf(u8, without, "cache_control") == null);

    const chat = try traced.onlyChat();
    var buf: [4]Event = undefined;
    const sends = chat.events("request_attempt", &buf);
    try std.testing.expectEqual(@as(usize, 2), sends.len);
    try expectSend(sends[0], "first", with_cache_control, 400);
    try std.testing.expectEqualStrings("invalid_request_error", try sends[0].requireString("metacodes.request.error_code"));
    try expectSend(sends[1], "cache_control_retry", without, 200);
    try std.testing.expect(!std.mem.eql(u8, try sends[0].requireString("metacodes.request.body.sha256"), try sends[1].requireString("metacodes.request.body.sha256")));
}

test "L2 request attempts: a request that succeeds at once adds no attempt record to its chat span" {
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startHttpCassette(
        &[_][]const u8{complete(.anthropic)},
        &[_][]const u8{"HTTP/1.1 200 OK"},
    );
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var traced = try runTraced(.anthropic, url, null);
    defer traced.deinit();

    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, traced.stop_reason);
    const chat = try traced.onlyChat();
    var buf: [4]Event = undefined;
    try std.testing.expectEqual(@as(usize, 0), chat.events("request_attempt", &buf).len);
    try std.testing.expect(chat.int("metacodes.request.attempts") == null);
    try std.testing.expect(chat.int("http.response.status_code") == null);
}
