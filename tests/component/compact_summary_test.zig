//! L2 组件测试:9 段结构化 compact 摘要(补真缺口,对齐 cc compact)。
//!
//! 用 stub summarizer(不调真 API,确定性)验证 compactWithSummary 的编排:
//! 丢老消息 + summary prepend 到队首 + 保留最近 N;summarizer 返 null → 降级纯丢。

const std = @import("std");
const cc = @import("test_core");
const harness = @import("harness");
const psync = @import("platform").sync;
const util_time = cc.util_time;

const Conversation = cc.conversation.Conversation;
const msg = cc.core_message;

// stub:把要丢的消息数编进 summary(确定性,验 prepend 内容)。
fn stubSummarize(a: std.mem.Allocator, drop: []const msg.Message) ?[]u8 {
    return std.fmt.allocPrint(a, "SUMMARY of {d} dropped messages", .{drop.len}) catch null;
}
fn nullSummarize(_: std.mem.Allocator, _: []const msg.Message) ?[]u8 {
    return null;
}

const Ctx = struct { a: std.mem.Allocator };

test "L2 compact摘要: 丢老消息 + summary prepend 队首 + 保留最近 N" {
    const a = std.testing.allocator;
    var conv = Conversation.init(a);
    defer conv.deinit();
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        var buf: [32]u8 = undefined;
        try conv.appendText(.user, try std.fmt.bufPrint(&buf, "message number {d}", .{i}));
    }

    const dropped = try conv.compactWithSummary(3, Ctx{ .a = a }, struct {
        fn f(c: Ctx, d: []const msg.Message) ?[]u8 {
            return stubSummarize(c.a, d);
        }
    }.f);

    // P1.5 投影语义:原始消息**不删**,压缩=推进 boundary + 存 summary。
    // 10 条留 3 → boundary=7(投影掉 7 条),dropped=7。
    try std.testing.expectEqual(@as(usize, 7), dropped);
    try std.testing.expectEqual(@as(usize, 7), conv.compact_boundary);
    // summary 在 compact_summary 字段(不再 insert 进 messages)。
    try std.testing.expect(conv.compact_summary != null);
    try std.testing.expect(std.mem.indexOf(u8, conv.compact_summary.?, "SUMMARY of 7 dropped") != null);
    // 原始 10 条全保留(供 transcript/resume/查看历史)。
    try std.testing.expectEqual(@as(usize, 10), conv.messages.items.len);
    // 活跃窗口(投影后发给模型的)= 最近 3 条:message 7,8,9。
    const active = conv.activeMessages();
    try std.testing.expectEqual(@as(usize, 3), active.len);
    try std.testing.expect(std.mem.indexOf(u8, active[0].blocks[0].text, "message number 7") != null);
    try std.testing.expect(std.mem.indexOf(u8, active[active.len - 1].blocks[0].text, "message number 9") != null);
}

test "L2 compact摘要: summarizer 返 null → 降级纯丢(无 prepend)" {
    const a = std.testing.allocator;
    var conv = Conversation.init(a);
    defer conv.deinit();
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        try conv.appendText(.user, "msg");
    }
    const dropped = try conv.compactWithSummary(2, Ctx{ .a = a }, struct {
        fn f(c: Ctx, d: []const msg.Message) ?[]u8 {
            _ = c;
            return nullSummarize(undefined, d);
        }
    }.f);
    try std.testing.expectEqual(@as(usize, 6), dropped);
    // P1.5 投影降级:boundary 前进但无 summary(summarizer 返 null);原始 8 条全保留,活跃剩 2。
    try std.testing.expectEqual(@as(usize, 6), conv.compact_boundary);
    try std.testing.expect(conv.compact_summary == null);
    try std.testing.expectEqual(@as(usize, 8), conv.messages.items.len);
    try std.testing.expectEqual(@as(usize, 2), conv.activeMessages().len);
}

test "L2 compact摘要: 消息少于 keep_n → 不丢不总结" {
    const a = std.testing.allocator;
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "only one");
    const dropped = try conv.compactWithSummary(5, Ctx{ .a = a }, struct {
        fn f(c: Ctx, d: []const msg.Message) ?[]u8 {
            return stubSummarize(c.a, d);
        }
    }.f);
    try std.testing.expectEqual(@as(usize, 0), dropped);
    try std.testing.expectEqual(@as(usize, 1), conv.messages.items.len);
    try std.testing.expectEqual(@as(usize, 0), conv.compact_boundary); // 未压缩
}

test "L2 compact abort actively interrupts in-flight provider IO" {
    const slow_sse =
        "data: {\"type\":\"ping\"}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"too late\"}}\n\n";
    var server = try harness.MockServer.start(slow_sse, 2000);
    defer server.stop();
    var url_buf: [256]u8 = undefined;
    const url = try std.fmt.bufPrint(
        &url_buf,
        "http://127.0.0.1:{d}/v1/messages",
        .{server.port},
    );
    var io_runtime = @import("platform").signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(
        std.testing.allocator,
        io_runtime.io(),
        "test-key",
        "test-model",
        url,
    );
    defer client.deinit();
    var input = try msg.textMessage(.user, "history", std.testing.allocator);
    defer input.deinit(std.testing.allocator);
    var abort = cc.abort.AbortSignal.init();
    const Worker = struct {
        provider: cc.api_provider.Provider,
        input: *const msg.Message,
        signal: *cc.abort.AbortSignal,
        ended_aborted: bool = false,
        usage: cc.api_stream.UsageDelta = .{},
        finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            defer self.finished.store(true, .release);
            const result = cc.compact_summary.summarizeAbortable(
                std.testing.allocator,
                self.provider,
                &.{self.input.*},
                null,
                self.signal,
                &self.usage,
            ) catch |err| {
                self.ended_aborted = err == error.Aborted;
                return;
            };
            if (result) |summary| std.testing.allocator.free(summary);
        }
    };
    var worker = Worker{
        .provider = client.provider(),
        .input = &input,
        .signal = &abort,
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    const request_deadline = util_time.nowMs() + 1000;
    while (server.lastRequest() == null and
        !worker.finished.load(.acquire) and
        util_time.nowMs() < request_deadline) psync.sleepMs(5);
    const request_started = server.lastRequest() != null;
    if (!request_started) {
        abort.abort(.user_interrupt);
        worker.provider.cancel(&abort);
        thread.join();
        try std.testing.expect(request_started);
        return;
    }
    // The first ping chunk has been sent; the provider is now blocked waiting
    // for a second chunk that the server will not send for two seconds.
    psync.sleepMs(20);
    const started = util_time.nowMs();
    abort.abort(.user_interrupt);
    worker.provider.cancel(&abort);
    thread.join();
    const elapsed = util_time.nowMs() - started;

    try std.testing.expect(worker.ended_aborted);
    try std.testing.expect(elapsed >= 0 and elapsed < 1000);
}

test "L2 compact summary retries HTTP 429, 500, and dropped connection before succeeding" {
    const ok_sse =
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[],\"model\":\"test-model\"}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Recovered compact summary\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    const FirstReply = union(enum) {
        status: struct { line: []const u8, body: []const u8, extra_headers: []const u8 = "" },
        drop,
    };
    const cases = [_]FirstReply{
        .{ .status = .{ .line = "HTTP/1.1 429 Too Many Requests", .body = "{\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow down\"}}", .extra_headers = "retry-after: 0\r\n" } },
        .{ .status = .{ .line = "HTTP/1.1 500 Internal Server Error", .body = "{\"error\":{\"type\":\"api_error\",\"message\":\"transient\"}}" } },
        .drop,
    };
    for (cases) |first_reply| {
        const Server = struct {
            listener: std.Io.net.Server,
            first: FirstReply,
            ok_body: []const u8,
            requests: std.atomic.Value(usize) = .init(0),
            thread: std.Thread = undefined,

            fn run(self: *@This()) void {
                var threaded = @import("platform").signal.threadedIo(std.heap.c_allocator, .{});
                defer threaded.deinit();
                const io = threaded.io();
                var req_buf: [16384]u8 = undefined;
                var idx: usize = 0;
                while (idx < 2) : (idx += 1) {
                    var stream = self.listener.accept(io) catch return;
                    defer stream.close(io);
                    var r = stream.reader(io, &req_buf);
                    _ = r.interface.peekByte() catch {};
                    _ = r.interface.discardDelimiterExclusive('\n') catch {};
                    _ = self.requests.fetchAdd(1, .release);
                    var wbuf: [4096]u8 = undefined;
                    var w = stream.writer(io, &wbuf);
                    if (idx == 0) switch (self.first) {
                        .drop => continue,
                        .status => |st| {
                            w.interface.print("{s}\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n{s}\r\n{s}", .{ st.line, st.body.len, st.extra_headers, st.body }) catch {};
                            w.interface.flush() catch {};
                        },
                    } else {
                        w.interface.print("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}", .{ self.ok_body.len, self.ok_body }) catch {};
                        w.interface.flush() catch {};
                    }
                }
            }
        };
        var io_runtime = @import("platform").signal.threadedIo(std.testing.allocator, .{});
        defer io_runtime.deinit();
        const loopback: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
        var srv = Server{
            .listener = try loopback.listen(io_runtime.io(), .{}),
            .first = first_reply,
            .ok_body = ok_sse,
        };
        const port = srv.listener.socket.address.getPort();
        srv.thread = try std.Thread.spawn(.{}, Server.run, .{&srv});
        defer {
            srv.thread.join();
            srv.listener.deinit(io_runtime.io());
        }
        var url_buf: [256]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/messages", .{port});
        var client = cc.client_mod.Client.initWithBaseUrl(std.testing.allocator, io_runtime.io(), "test-key", "test-model", url);
        defer client.deinit();
        var input = try msg.textMessage(.user, "earlier history", std.testing.allocator);
        defer input.deinit(std.testing.allocator);
        var abort = cc.abort.AbortSignal.init();
        var usage: cc.api_stream.UsageDelta = .{};
        const summary = (try cc.compact_summary.summarizeAbortable(std.testing.allocator, client.provider(), &.{input}, null, &abort, &usage)) orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(summary);
        try std.testing.expect(std.mem.indexOf(u8, summary, "Recovered compact summary") != null);
        try std.testing.expectEqual(@as(usize, 2), srv.requests.load(.acquire));
    }
}

test "L2 compact retry rechecks request gate and preserves usage from failed attempt" {
    const FakeStream = struct {
        step: u8 = 0,

        fn next(ctx: *anyopaque) anyerror!?cc.api_stream.StreamEvent {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.step == 0) {
                self.step = 1;
                return .{ .usage = .{ .input_tokens = 120, .output_tokens = 30 } };
            }
            return error.StreamIncomplete;
        }
        fn deinit(_: *anyopaque) void {}
        fn stopReason(_: *anyopaque) cc.api_stream.StopReason {
            return .unknown;
        }
        fn requestId(_: *anyopaque) cc.util_log.RequestId {
            return cc.util_log.genRequestId();
        }
    };
    const FakeProvider = struct {
        calls: usize = 0,
        last_max_retries: u32 = 0,
        stream: FakeStream = .{},

        fn model(_: *anyopaque) []const u8 {
            return "test-model";
        }
        fn sendStream(
            _: *anyopaque,
            _: []const cc.types_mod.ApiMessage,
            _: ?[]const u8,
            _: ?[]const cc.json_mod.ToolDefinition,
            _: ?*const cc.abort.AbortSignal,
            _: ?[]const u8,
            _: ?cc.json_mod.ToolChoice,
            _: []const u8,
        ) anyerror!cc.api_provider.StreamHandle {
            return error.TestUnexpectedResult;
        }
        fn sendStreamRetry(
            ctx: *anyopaque,
            _: []const cc.types_mod.ApiMessage,
            _: ?[]const u8,
            _: ?[]const cc.json_mod.ToolDefinition,
            _: ?*const cc.abort.AbortSignal,
            _: ?[]const u8,
            _: ?cc.json_mod.ToolChoice,
            max_retries: u32,
            _: u64,
            _: ?cc.api_provider.RetryReporter,
            _: []const u8,
        ) anyerror!cc.api_provider.StreamHandle {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.last_max_retries = max_retries;
            self.stream = .{};
            return .{
                .ctx = &self.stream,
                .nextFn = FakeStream.next,
                .deinitFn = FakeStream.deinit,
                .stopReasonFn = FakeStream.stopReason,
                .requestIdFn = FakeStream.requestId,
            };
        }
        fn send(
            _: *anyopaque,
            _: []const cc.types_mod.ApiMessage,
            _: ?[]const u8,
            _: ?[]const cc.json_mod.ToolDefinition,
            _: ?[]const u8,
        ) anyerror!cc.api_provider.ApiResponse {
            return error.TestUnexpectedResult;
        }
        fn maxTokens(_: *anyopaque) u32 {
            return 1024;
        }
        fn maxInputTokens(_: *anyopaque) u32 {
            return 100_000;
        }
        fn reasoningEffort(_: *anyopaque) ?cc.types_mod.ReasoningEffort {
            return null;
        }
        fn supports(_: *anyopaque, _: cc.api_provider.Capability) bool {
            return false;
        }
        fn provider(self: *@This()) cc.api_provider.Provider {
            return .{
                .ctx = self,
                .modelFn = model,
                .sendStreamFn = sendStream,
                .sendStreamRetryFn = sendStreamRetry,
                .sendFn = send,
                .maxTokensFn = maxTokens,
                .maxInputTokensFn = maxInputTokens,
                .reasoningEffortFn = reasoningEffort,
                .supportsFn = supports,
            };
        }
    };
    const BudgetProbe = struct {
        budget: cc.evaluation_backend.EvaluationBudget = .{},
        abort: *cc.abort.AbortSignal,
        calls: usize = 0,

        fn allows(ctx: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.budget.allowsAnotherRequest();
        }
        fn allowsRequest(ctx: *anyopaque, bound: cc.request_gate.RequestBound) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.budget.allowsRequest(bound);
        }
        fn allowsRequestWithPending(
            ctx: *anyopaque,
            bound: cc.request_gate.RequestBound,
            pending: cc.request_gate.UsageCharge,
        ) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.calls == 1) {
                self.budget.max_metered_tokens = bound.max_input_tokens + bound.max_output_tokens + 50;
            }
            if (self.budget.allowsRequestWithPending(bound, pending)) return true;
            self.abort.abort(.evaluation_budget);
            return false;
        }
    };

    var fake_provider = FakeProvider{};
    var input = try msg.textMessage(.user, "earlier history", std.testing.allocator);
    defer input.deinit(std.testing.allocator);
    var abort = cc.abort.AbortSignal.init();
    var probe = BudgetProbe{ .abort = &abort };
    var usage: cc.api_stream.UsageDelta = .{};
    const result = cc.compact_summary.summarizeAbortableWithGate(
        std.testing.allocator,
        fake_provider.provider(),
        &.{input},
        null,
        &abort,
        &usage,
        .{
            .ctx = &probe,
            .allows_fn = BudgetProbe.allows,
            .allows_request_fn = BudgetProbe.allowsRequest,
            .allows_request_with_pending_fn = BudgetProbe.allowsRequestWithPending,
        },
    );
    try std.testing.expectError(error.RequestBudgetDenied, result);
    try std.testing.expectEqual(@as(usize, 1), fake_provider.calls);
    try std.testing.expectEqual(@as(u32, 1), fake_provider.last_max_retries);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expectEqual(@as(u64, 120), usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 30), usage.output_tokens);
    try std.testing.expectEqual(@as(u64, 0), probe.budget.used_metered_tokens);
}

test "L2 compact retry keeps host RequestBound unchanged on mid-stream retry and skips gate on connect retry" {
    const ScriptedStream = struct {
        mode: enum { fail_with_usage, succeed },
        step: u8 = 0,
        allocator: std.mem.Allocator,

        fn next(ctx: *anyopaque) anyerror!?cc.api_stream.StreamEvent {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            defer self.step += 1;
            return switch (self.mode) {
                .fail_with_usage => switch (self.step) {
                    0 => .{ .usage = .{ .input_tokens = 120, .output_tokens = 30 } },
                    else => error.StreamIncomplete,
                },
                .succeed => switch (self.step) {
                    0 => .{ .text = try self.allocator.dupe(u8, "ok summary") },
                    1 => .{ .usage = .{ .input_tokens = 10, .output_tokens = 5 } },
                    2 => .{ .done = {} },
                    else => null,
                },
            };
        }
        fn deinit(_: *anyopaque) void {}
        fn stopReason(ctx: *anyopaque) cc.api_stream.StopReason {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return switch (self.mode) {
                .fail_with_usage => .unknown,
                .succeed => .end_turn,
            };
        }
        fn requestId(_: *anyopaque) cc.util_log.RequestId {
            return cc.util_log.genRequestId();
        }
    };
    const ScriptedProvider = struct {
        allocator: std.mem.Allocator,
        connect_fail_first: bool,
        calls: usize = 0,
        stream: ScriptedStream = undefined,

        fn model(_: *anyopaque) []const u8 {
            return "test-model";
        }
        fn sendStream(_: *anyopaque, _: []const cc.types_mod.ApiMessage, _: ?[]const u8, _: ?[]const cc.json_mod.ToolDefinition, _: ?*const cc.abort.AbortSignal, _: ?[]const u8, _: ?cc.json_mod.ToolChoice, _: []const u8) anyerror!cc.api_provider.StreamHandle {
            return error.TestUnexpectedResult;
        }
        fn sendStreamRetry(ctx: *anyopaque, _: []const cc.types_mod.ApiMessage, _: ?[]const u8, _: ?[]const cc.json_mod.ToolDefinition, _: ?*const cc.abort.AbortSignal, _: ?[]const u8, _: ?cc.json_mod.ToolChoice, _: u32, _: u64, _: ?cc.api_provider.RetryReporter, _: []const u8) anyerror!cc.api_provider.StreamHandle {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.connect_fail_first and self.calls == 1) return error.ServerError;
            self.stream = .{
                .mode = if (!self.connect_fail_first and self.calls == 1) .fail_with_usage else .succeed,
                .allocator = self.allocator,
            };
            return .{
                .ctx = &self.stream,
                .nextFn = ScriptedStream.next,
                .deinitFn = ScriptedStream.deinit,
                .stopReasonFn = ScriptedStream.stopReason,
                .requestIdFn = ScriptedStream.requestId,
            };
        }
        fn send(_: *anyopaque, _: []const cc.types_mod.ApiMessage, _: ?[]const u8, _: ?[]const cc.json_mod.ToolDefinition, _: ?[]const u8) anyerror!cc.api_provider.ApiResponse {
            return error.TestUnexpectedResult;
        }
        fn maxTokens(_: *anyopaque) u32 {
            return 1024;
        }
        fn maxInputTokens(_: *anyopaque) u32 {
            return 100_000;
        }
        fn reasoningEffort(_: *anyopaque) ?cc.types_mod.ReasoningEffort {
            return null;
        }
        fn supports(_: *anyopaque, _: cc.api_provider.Capability) bool {
            return false;
        }
        fn provider(self: *@This()) cc.api_provider.Provider {
            return .{
                .ctx = self,
                .modelFn = model,
                .sendStreamFn = sendStream,
                .sendStreamRetryFn = sendStreamRetry,
                .sendFn = send,
                .maxTokensFn = maxTokens,
                .maxInputTokensFn = maxInputTokens,
                .reasoningEffortFn = reasoningEffort,
                .supportsFn = supports,
            };
        }
    };
    const HostGate = struct {
        bounds: [4]cc.request_gate.RequestBound = undefined,
        calls: usize = 0,

        fn allows(_: *anyopaque) bool {
            return false;
        }
        fn allowsRequest(ctx: *anyopaque, bound: cc.request_gate.RequestBound) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.calls < self.bounds.len) self.bounds[self.calls] = bound;
            self.calls += 1;
            return true;
        }
    };

    const a = std.testing.allocator;
    var input = try msg.textMessage(.user, "earlier history", a);
    defer input.deinit(a);
    var abort = cc.abort.AbortSignal.init();

    var mid_provider = ScriptedProvider{ .allocator = a, .connect_fail_first = false };
    var mid_gate = HostGate{};
    var mid_usage: cc.api_stream.UsageDelta = .{};
    const mid_res = cc.compact_summary.attemptSummary(
        a,
        mid_provider.provider(),
        &.{input},
        null,
        &abort,
        &mid_usage,
        .{ .ctx = &mid_gate, .allows_fn = HostGate.allows, .allows_request_fn = HostGate.allowsRequest },
    );
    switch (mid_res) {
        .summary => |s| a.free(s),
        .failed => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 2), mid_provider.calls);
    try std.testing.expectEqual(@as(usize, 2), mid_gate.calls);
    try std.testing.expectEqual(mid_gate.bounds[0].max_input_tokens, mid_gate.bounds[1].max_input_tokens);
    try std.testing.expectEqual(@as(u64, 1024), mid_gate.bounds[0].max_output_tokens);
    try std.testing.expectEqual(@as(u64, 1024), mid_gate.bounds[1].max_output_tokens);
    try std.testing.expectEqual(@as(u64, 130), mid_usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 35), mid_usage.output_tokens);

    var conn_provider = ScriptedProvider{ .allocator = a, .connect_fail_first = true };
    var conn_gate = HostGate{};
    var conn_usage: cc.api_stream.UsageDelta = .{};
    const conn_res = cc.compact_summary.attemptSummary(
        a,
        conn_provider.provider(),
        &.{input},
        null,
        &abort,
        &conn_usage,
        .{ .ctx = &conn_gate, .allows_fn = HostGate.allows, .allows_request_fn = HostGate.allowsRequest },
    );
    switch (conn_res) {
        .summary => |s| a.free(s),
        .failed => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, 2), conn_provider.calls);
    try std.testing.expectEqual(@as(usize, 1), conn_gate.calls);
    try std.testing.expectEqual(@as(u64, 10), conn_usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 5), conn_usage.output_tokens);
}
