const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const cc = @import("test_core");
const platform = @import("platform");

const TARGET_URL = "http://api.example.test/v1/messages";
const TLS_TARGET_URL = "https://api.example.test/v1/messages";
const MESSAGE_BODY = "{\"id\":\"msg_proxy\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[],\"model\":\"claude-sonnet-4-20250514\",\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}";

const MESSAGES = [_]cc.types_mod.ApiMessage{
    .{ .role = .user, .content = &[_]cc.types_mod.ApiContent{.{ .text = "hi" }} },
};

const NOT_TLS = "x" ** 20_000;

const PROXY_ENV_NAMES = [_][*:0]const u8{
    "http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY",
    "all_proxy",  "ALL_PROXY",  "no_proxy",    "NO_PROXY",
};

fn clearProxyEnv() void {
    for (PROXY_ENV_NAMES) |name| platform.paths.unsetEnv(name);
}

fn setProxyEnv(arena: std.mem.Allocator, name: [*:0]const u8, value: []const u8) !void {
    const z = try std.fmt.allocPrintSentinel(arena, "{s}", .{value}, 0);
    platform.paths.setEnv(name, z.ptr);
}

fn deadPort() !u16 {
    const server = try harness.MockServer.start("", 0);
    const port = server.port;
    server.stop();
    return port;
}

fn sendOnce(arena: std.mem.Allocator, io: std.Io, url: []const u8) !bool {
    var client = cc.client_mod.Client.initWithBaseUrl(arena, io, "proxy-test-key", "claude-sonnet-4-20250514", url);
    defer client.deinit();
    if (client.sendMessageStream(&MESSAGES, null, null)) |response| {
        var opened = response;
        opened.deinit();
        return true;
    } else |_| return false;
}

fn lastFailureSummary(buffer: *[cc.api_last_error.SUMMARY_BUF_LEN]u8) []const u8 {
    return cc.api_last_error.take(buffer) orelse "";
}

fn namesVariable(said: []const u8, name: []const u8) bool {
    if (builtin.os.tag == .windows) return std.ascii.indexOfIgnoreCase(said, name) != null;
    return std.mem.indexOf(u8, said, name) != null;
}

test "L2 proxy: a plain http request goes to HTTP_PROXY in absolute form" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_runtime = platform.signal.threadedIo(arena, .{});
    defer io_runtime.deinit();

    var proxy = try harness.MockServer.start(MESSAGE_BODY, 0);
    defer proxy.stop();
    clearProxyEnv();
    defer clearProxyEnv();
    try setProxyEnv(arena, "HTTP_PROXY", try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{proxy.port}));

    _ = try sendOnce(arena, io_runtime.io(), TARGET_URL);
    try std.testing.expectEqual(@as(usize, 1), proxy.requestCount());
    const raw = proxy.lastRequest().?.raw;
    try std.testing.expect(std.mem.startsWith(u8, raw, "POST http://api.example.test/v1/messages HTTP/1.1\r\n"));
}

test "L2 proxy: a loopback target ignores a dead HTTP_PROXY and reaches the server directly" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_runtime = platform.signal.threadedIo(arena, .{});
    defer io_runtime.deinit();

    var target = try harness.MockServer.start(MESSAGE_BODY, 0);
    defer target.stop();
    clearProxyEnv();
    defer clearProxyEnv();
    try setProxyEnv(arena, "HTTP_PROXY", try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{try deadPort()}));

    const url = try target.urlOwned(arena);
    _ = try sendOnce(arena, io_runtime.io(), url);
    try std.testing.expectEqual(@as(usize, 1), target.requestCount());
    const raw = target.lastRequest().?.raw;
    try std.testing.expect(std.mem.startsWith(u8, raw, "POST /v1/messages HTTP/1.1\r\n"));
}

test "L2 proxy: a proxy that is not running fails the call and names HTTP_PROXY" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_runtime = platform.signal.threadedIo(arena, .{});
    defer io_runtime.deinit();

    clearProxyEnv();
    defer clearProxyEnv();
    try setProxyEnv(arena, "HTTP_PROXY", try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{try deadPort()}));

    try std.testing.expect(!(try sendOnce(arena, io_runtime.io(), TARGET_URL)));
    var summary: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    const said = lastFailureSummary(&summary);
    try std.testing.expect(namesVariable(said, "HTTP_PROXY"));
    try std.testing.expect(std.mem.indexOf(u8, said, "proxy") != null or std.mem.indexOf(u8, said, "Proxy") != null);
}

test "L2 proxy: an invalid HTTP_PROXY address fails before any byte is sent and names the variable without its credentials" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_runtime = platform.signal.threadedIo(arena, .{});
    defer io_runtime.deinit();

    var proxy = try harness.MockServer.start(MESSAGE_BODY, 0);
    defer proxy.stop();
    clearProxyEnv();
    defer clearProxyEnv();
    try setProxyEnv(arena, "HTTP_PROXY", try std.fmt.allocPrint(arena, "http://alice:hunter2%ZZ@127.0.0.1:{d}", .{proxy.port}));

    try std.testing.expect(!(try sendOnce(arena, io_runtime.io(), TARGET_URL)));
    try std.testing.expectEqual(@as(usize, 0), proxy.requestCount());
    var summary: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    const said = lastFailureSummary(&summary);
    try std.testing.expect(namesVariable(said, "HTTP_PROXY"));
    try std.testing.expect(std.mem.indexOf(u8, said, "hunter2") == null);
    try std.testing.expect(std.mem.indexOf(u8, said, "alice") == null);
}

test "L2 proxy: https through HTTPS_PROXY opens a CONNECT tunnel while ALL_PROXY=socks5 is never contacted" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_runtime = platform.signal.threadedIo(arena, .{});
    defer io_runtime.deinit();

    var proxy = try harness.MockServer.start(MESSAGE_BODY, 0);
    defer proxy.stop();
    clearProxyEnv();
    defer clearProxyEnv();
    try setProxyEnv(arena, "HTTPS_PROXY", try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{proxy.port}));
    try setProxyEnv(arena, "ALL_PROXY", "socks5://127.0.0.1:1");

    _ = try sendOnce(arena, io_runtime.io(), TLS_TARGET_URL);
    try std.testing.expect(proxy.requestCount() >= 1);
    const raw = proxy.requestAt(0).?.raw;
    try std.testing.expect(std.mem.startsWith(u8, raw, "CONNECT api.example.test:443 HTTP/1.1\r\n"));
}

const Provider = enum { anthropic, openai, gemini, bedrock };

const PROVIDERS = [_]Provider{ .anthropic, .openai, .gemini, .bedrock };

fn retryOnce(arena: std.mem.Allocator, io: std.Io, provider: Provider, base_url: []const u8) !bool {
    const handle: anyerror!cc.api_provider.StreamHandle = switch (provider) {
        .anthropic => blk: {
            var client = cc.client_mod.Client.initWithBaseUrl(arena, io, "proxy-test-key", "claude-sonnet-4-20250514", base_url);
            defer client.deinit();
            break :blk client.provider().sendStreamRetry(&MESSAGES, null, null, null, null, null, 2, 1, null, "");
        },
        .openai => blk: {
            var client = cc.api_openai.OpenAIClient.init(arena, io, "proxy-test-key", "gpt-test", base_url);
            defer client.deinit();
            break :blk client.provider().sendStreamRetry(&MESSAGES, null, null, null, null, null, 2, 1, null, "");
        },
        .gemini => blk: {
            var client = cc.api_gemini.GeminiClient.init(arena, io, "proxy-test-key", "gemini-2.5-flash", base_url);
            defer client.deinit();
            break :blk client.provider().sendStreamRetry(&MESSAGES, null, null, null, null, null, 2, 1, null, "");
        },
        .bedrock => blk: {
            var client = cc.api_bedrock.BedrockClient.init(arena, io, "proxy-test-key", "anthropic.claude-test", base_url);
            defer client.deinit();
            break :blk client.provider().sendStreamRetry(&MESSAGES, null, null, null, null, null, 2, 1, null, "");
        },
    };
    if (handle) |response| {
        var opened = response;
        opened.deinit();
        return true;
    } else |_| return false;
}

fn baseUrlFor(provider: Provider) []const u8 {
    return switch (provider) {
        .anthropic => TARGET_URL,
        .openai => "http://api.example.test/v1",
        .gemini => "http://api.example.test/v1beta",
        .bedrock => "http://api.example.test",
    };
}

test "L2 proxy retry: an invalid HTTP_PROXY ends the retry loop naming the variable, for all four providers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_runtime = platform.signal.threadedIo(arena, .{});
    defer io_runtime.deinit();

    var proxy = try harness.MockServer.start(MESSAGE_BODY, 0);
    defer proxy.stop();
    clearProxyEnv();
    defer clearProxyEnv();
    try setProxyEnv(arena, "HTTP_PROXY", try std.fmt.allocPrint(arena, "http://alice:hunter2%ZZ@127.0.0.1:{d}", .{proxy.port}));

    for (PROVIDERS) |provider| {
        var summary: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        _ = lastFailureSummary(&summary);
        try std.testing.expect(!(try retryOnce(arena, io_runtime.io(), provider, baseUrlFor(provider))));
        const said = lastFailureSummary(&summary);
        try std.testing.expect(namesVariable(said, "HTTP_PROXY"));
        try std.testing.expect(std.mem.indexOf(u8, said, "hunter2") == null);
    }
    try std.testing.expectEqual(@as(usize, 0), proxy.requestCount());
}

test "L2 proxy retry: a proxy that is not running ends the retry loop as Proxy unreachable, for all four providers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_runtime = platform.signal.threadedIo(arena, .{});
    defer io_runtime.deinit();

    clearProxyEnv();
    defer clearProxyEnv();
    try setProxyEnv(arena, "HTTP_PROXY", try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{try deadPort()}));

    for (PROVIDERS) |provider| {
        var summary: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        _ = lastFailureSummary(&summary);
        try std.testing.expect(!(try retryOnce(arena, io_runtime.io(), provider, baseUrlFor(provider))));
        const said = lastFailureSummary(&summary);
        try std.testing.expect(std.mem.indexOf(u8, said, "Proxy unreachable") != null);
        try std.testing.expect(namesVariable(said, "HTTP_PROXY"));
    }
}

test "L2 proxy: a model-list fetch through a proxy that is down leaves the session error alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_runtime = platform.signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    var http_client = std.http.Client{ .allocator = arena, .io = io_runtime.io() };
    defer http_client.deinit();

    clearProxyEnv();
    defer clearProxyEnv();
    try setProxyEnv(arena, "HTTP_PROXY", try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{try deadPort()}));

    var summary: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
    _ = lastFailureSummary(&summary);
    var status: u16 = 0;
    const listed = cc.client_mod.getModelsList(arena, &http_client, TARGET_URL, .{ .header = .{ .name = "x-api-key", .value = "proxy-test-key" } }, &status, 2_000);
    try std.testing.expect(std.meta.isError(listed));
    try std.testing.expectEqualStrings("", lastFailureSummary(&summary));
}

test "L2 proxy: a TLS handshake that fails through the proxy keeps the TLS attempt cap" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_runtime = platform.signal.threadedIo(arena, .{});
    defer io_runtime.deinit();

    var proxy = try harness.MockServer.startCassetteSilentFrom(&.{NOT_TLS}, 0);
    proxy.silent_prefix_bytes = NOT_TLS.len;
    defer proxy.stop();
    clearProxyEnv();
    defer clearProxyEnv();
    try setProxyEnv(arena, "HTTPS_PROXY", try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{proxy.port}));

    var client = cc.client_mod.Client.initWithBaseUrl(arena, io_runtime.io(), "proxy-test-key", "claude-sonnet-4-20250514", TLS_TARGET_URL);
    defer client.deinit();
    const handle = client.provider().sendStreamRetry(&MESSAGES, null, null, null, null, null, 10, 1, null, "");
    if (handle) |response| {
        var opened = response;
        opened.deinit();
        return error.TestExpectedFailure;
    } else |_| {}
    try std.testing.expectEqual(@as(usize, cc.client_mod.TLS_SETUP_MAX_ATTEMPTS), proxy.requestCount());
}

test "L2 proxy: a SOCKS5 HTTP_PROXY falls through to a usable ALL_PROXY" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_runtime = platform.signal.threadedIo(arena, .{});
    defer io_runtime.deinit();

    var proxy = try harness.MockServer.start(MESSAGE_BODY, 0);
    defer proxy.stop();
    clearProxyEnv();
    defer clearProxyEnv();
    try setProxyEnv(arena, "HTTP_PROXY", "socks5://127.0.0.1:1");
    try setProxyEnv(arena, "ALL_PROXY", try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{proxy.port}));

    _ = try sendOnce(arena, io_runtime.io(), TARGET_URL);
    try std.testing.expectEqual(@as(usize, 1), proxy.requestCount());
    const raw = proxy.lastRequest().?.raw;
    try std.testing.expect(std.mem.startsWith(u8, raw, "POST http://api.example.test/v1/messages HTTP/1.1\r\n"));
}

const CancelRun = struct {
    client: *cc.client_mod.Client,
    url: []const u8,
    abort: *cc.util_abort.AbortSignal,
    finished: std.atomic.Value(bool) = .init(false),
    succeeded: std.atomic.Value(bool) = .init(false),
};

fn cancelRunMain(run: *CancelRun) void {
    const handle = run.client.provider().sendStreamRetry(&MESSAGES, null, null, run.abort, null, null, 3, 1, null, "");
    if (handle) |response| {
        var opened = response;
        opened.deinit();
        run.succeeded.store(true, .release);
    } else |_| run.succeeded.store(false, .release);
    run.finished.store(true, .release);
}

test "L2 proxy: a user cancel reaches a proxy that accepts and never answers CONNECT, and the same client sends again" {
    var io_runtime = platform.signal.threadedIo(std.heap.page_allocator, .{});
    defer io_runtime.deinit();

    var proxy = try harness.MockServer.startCassetteSilent(&[_][]const u8{MESSAGE_BODY}, 0, 0);
    defer proxy.stop();
    clearProxyEnv();
    defer clearProxyEnv();
    var env_arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer env_arena_state.deinit();
    try setProxyEnv(env_arena_state.allocator(), "HTTPS_PROXY", try std.fmt.allocPrint(env_arena_state.allocator(), "http://127.0.0.1:{d}", .{proxy.port}));

    const client = try std.heap.page_allocator.create(cc.client_mod.Client);
    client.* = cc.client_mod.Client.initWithBaseUrl(std.heap.page_allocator, io_runtime.io(), "proxy-test-key", "claude-sonnet-4-20250514", TLS_TARGET_URL);
    defer {
        client.deinit();
        std.heap.page_allocator.destroy(client);
    }
    const abort = try std.heap.page_allocator.create(cc.util_abort.AbortSignal);
    abort.* = cc.util_abort.AbortSignal.init();
    const run = try std.heap.page_allocator.create(CancelRun);
    run.* = .{ .client = client, .url = TLS_TARGET_URL, .abort = abort };
    const thread = try std.Thread.spawn(.{}, cancelRunMain, .{run});

    platform.sync.sleepMs(300);
    abort.abort(.user_interrupt);

    var waited_ms: u32 = 0;
    while (!run.finished.load(.acquire) and waited_ms < 5_000) : (waited_ms += 20) platform.sync.sleepMs(20);
    if (!run.finished.load(.acquire)) return error.CancelDidNotReturnWithinFiveSeconds;
    thread.join();
    try std.testing.expect(!run.succeeded.load(.acquire));
    std.heap.page_allocator.destroy(run);
    std.heap.page_allocator.destroy(abort);

    var fresh = cc.util_abort.AbortSignal.init();
    const again = client.provider().sendStreamRetry(&MESSAGES, null, null, &fresh, null, null, 1, 1, null, "");
    if (again) |response| {
        var opened = response;
        opened.deinit();
    } else |_| {}
    try std.testing.expect(proxy.requestCount() >= 2);
    const second = proxy.requestAt(1).?.raw;
    try std.testing.expect(std.mem.startsWith(u8, second, "CONNECT api.example.test:443 HTTP/1.1\r\n"));
}

test "L2 proxy #1861: a CONNECT 407 does not spend the pre-send retry budget" {
    const RetryProbe = struct {
        max_attempts: u32 = 0,
        pre_send: u32 = 0,

        fn failed(ctx: *anyopaque, attempt: u32, max: u32, _: u64) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.max_attempts = max;
            return attempt < 2;
        }

        fn beforeAttempt(_: *anyopaque, _: u32, _: u32) bool {
            return true;
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_runtime = platform.signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    var proxy = try harness.MockServer.startRepeatingStatus("", "HTTP/1.1 407 Proxy Authentication Required", "Proxy-Authenticate: Basic realm=\"test\"\r\n");
    defer proxy.stop();
    clearProxyEnv();
    defer clearProxyEnv();
    try setProxyEnv(arena, "HTTPS_PROXY", try std.fmt.allocPrint(arena, "http://alice:hunter2@127.0.0.1:{d}", .{proxy.port}));
    var capture = cc.api_model_error.Capture{};
    const scope = cc.api_model_error.Scope.enter(&capture);
    defer scope.exit();
    var client = cc.client_mod.Client.initWithBaseUrl(arena, io_runtime.io(), "proxy-test-key", "claude-sonnet-4-20250514", TLS_TARGET_URL);
    defer client.deinit();
    var probe = RetryProbe{};
    const reporter = cc.api_provider.RetryReporter{
        .state = &probe,
        .failedFn = RetryProbe.failed,
        .beforeAttemptFn = RetryProbe.beforeAttempt,
        .connect_budget_enabled = true,
        .connect_not_sent_failures_out = &probe.pre_send,
    };
    const result = client.provider().sendStreamRetry(&MESSAGES, null, null, null, null, null, 10, 1, reporter, "");
    if (result) |response| {
        var opened = response;
        opened.deinit();
        return error.TestExpectedFailure;
    } else |err| {
        errdefer std.debug.print("407: CONNECT requests={d}, pre-send failures={d}, retry max={d}, result={s}\n", .{ proxy.requestCount(), probe.pre_send, probe.max_attempts, @errorName(err) });
        const first = proxy.requestAt(0) orelse return error.MissingConnect;
        try std.testing.expect(std.mem.startsWith(u8, first.raw, "CONNECT api.example.test:443 HTTP/1.1\r\n"));
        try std.testing.expectEqual(@as(usize, 1), proxy.requestCount());
        try std.testing.expectEqual(@as(u32, 0), probe.max_attempts);
        try std.testing.expectEqual(@as(u32, 0), probe.pre_send);
        try std.testing.expectEqual(error.ProxyRejected, err);
        try std.testing.expectEqual(.not_retryable, capture.failure.retry);
        var summary: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        for ([_][]const u8{ lastFailureSummary(&summary), capture.failure.view().message }) |said| {
            try std.testing.expect(namesVariable(said, "HTTPS_PROXY"));
            for ([_][]const u8{ "Proxy rejected", "407" }) |part| try std.testing.expect(std.mem.indexOf(u8, said, part) != null);
            for ([_][]const u8{ "127.0.0.1", "alice", "hunter2" }) |part| try std.testing.expect(std.mem.indexOf(u8, said, part) == null);
        }
    }
}

test "L2 proxy #1861: all four providers stop on a CONNECT 403" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_runtime = platform.signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    var proxy = try harness.MockServer.startRepeatingStatus("", "HTTP/1.0 403 Forbidden", "");
    defer proxy.stop();
    clearProxyEnv();
    defer clearProxyEnv();
    try setProxyEnv(arena, "ALL_PROXY", try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{proxy.port}));
    for (PROVIDERS, 1..) |provider, count| {
        const url = try std.fmt.allocPrint(arena, "https:{s}", .{baseUrlFor(provider)["http:".len..]});
        try std.testing.expect(!(try retryOnce(arena, io_runtime.io(), provider, url)));
        try std.testing.expectEqual(count, proxy.requestCount());
        var summary: [cc.api_last_error.SUMMARY_BUF_LEN]u8 = undefined;
        const said = lastFailureSummary(&summary);
        try std.testing.expect(namesVariable(said, "ALL_PROXY"));
        try std.testing.expect(std.mem.indexOf(u8, said, "403") != null);
    }
}

test "L2 proxy #1861: a CONNECT 503, 408 or 429 retries and opens the tunnel" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var io_runtime = platform.signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    var normal = std.http.Client{ .allocator = arena, .io = io_runtime.io() };
    defer normal.deinit();
    clearProxyEnv();
    defer clearProxyEnv();
    const uri = try std.Uri.parse(TLS_TARGET_URL);
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = try uri.getHost(&host_buf);
    for ([_][]const u8{ "HTTP/1.1 503 Unavailable", "HTTP/1.1 408 Timeout", "HTTP/1.1 429 Too Many Requests" }) |status| {
        var proxy = try harness.MockServer.startHttpCassette(&.{ "", "" }, &.{ status, "HTTP/1.1 200 OK" });
        defer proxy.stop();
        try setProxyEnv(arena, "HTTPS_PROXY", try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{proxy.port}));
        var retry = cc.client_mod.ConnectRetryFor("client").init(2, 1, null, null);
        while (true) {
            var diag = cc.api_http_proxy.Diagnostic{};
            const proxied = (try cc.api_http_proxy.openClient(&normal, uri, &diag)) orelse return error.MissingProxy;
            defer cc.api_http_proxy.releaseClient(proxied);
            const stream = host.connect(proxied.client.io, 443, .{ .mode = .stream }) catch |err| {
                try retry.afterFailure(cc.client_mod.requestSetupFailureVia("client", cc.util_log.genRequestId(), proxied, err), 0);
                continue;
            };
            stream.close(proxied.client.io);
            break;
        }
        try std.testing.expectEqual(@as(u32, 1), retry.connect_not_sent_failed);
        try std.testing.expectEqual(@as(usize, 2), proxy.requestCount());
        for (0..2) |i| try std.testing.expect(std.mem.startsWith(u8, proxy.requestAt(i).?.raw, "CONNECT api.example.test:443 HTTP/1.1\r\n"));
    }
}
