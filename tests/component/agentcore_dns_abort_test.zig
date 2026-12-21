//! L2 AgentCore C ABI evidence (metask-ai/metawork#458, metask-ai/metacodes#1285):
//! `session_abort` immediately cancels a Run blocked inside DNS resolution on
//! both OpenAI `chat_completions` and Anthropic `messages` without retrying,
//! emitting a `model_error`, or poisoning the Session's `http.Client`, and a
//! subsequent Run on the exact same Session and route (without `setRoute`)
//! succeeds once DNS resolves to the loopback mock.

const std = @import("std");
const platform = @import("platform");
const harness = @import("harness");
const abi = @import("agentcore-abi");
const sdk = @import("agentcore-sdk");
const core = @import("metacodes-core");
const wire = sdk.types;

const testing = std.testing;
const name_lookup = platform.name_lookup;
const StalledNameLookup = platform.test_support.StalledNameLookup;

const ANTHROPIC_OK_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_ok\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-20250514\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"recovered\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const OPENAI_OK_SSE =
    "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"recovered\"}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

const EventCollector = struct {
    saw_model_error: std.atomic.Value(bool) = .init(false),
    saw_api_error: std.atomic.Value(bool) = .init(false),

    fn onEvent(raw: ?*anyopaque, _: ?*const wire.RunContextV1, payload: wire.BytesViewV1) callconv(.c) u32 {
        const self: *EventCollector = @ptrCast(@alignCast(raw orelse return wire.EVENT_CONTINUE));
        const bytes = sdk.borrowedBytes(payload) catch return wire.EVENT_CONTINUE;
        if (std.mem.startsWith(u8, bytes, "{\"model_error\"") or
            std.mem.indexOf(u8, bytes, "\"model_error\"") != null)
        {
            self.saw_model_error.store(true, .release);
        }
        if (std.mem.indexOf(u8, bytes, "\"api_error\"") != null) {
            self.saw_api_error.store(true, .release);
        }
        return wire.EVENT_CONTINUE;
    }
};

const LoopbackNameLookup = struct {
    fn resolve(
        _: std.Io.net.HostName,
        io: std.Io,
        answers: *name_lookup.Answers,
        options: std.Io.net.HostName.LookupOptions,
    ) std.Io.net.HostName.LookupError!void {
        defer answers.close(io);
        answers.putOne(io, .{ .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = options.port } } }) catch return;
    }
};

fn awaitInFlightZero(io: std.Io) !void {
    var waited_ms: u32 = 0;
    while (name_lookup.inFlight() != 0) : (waited_ms += 5) {
        if (waited_ms >= 10_000) return error.TestUnexpectedResult;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn verifyDnsAbortAndRecovery(
    provider_kind_code: u32,
    model: []const u8,
    stalled_host: []const u8,
    endpoint_path: []const u8,
    mock_sse: []const u8,
) !void {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buf);
    const root = root_buf[0..root_len];

    var server = try harness.MockServer.startCassette(&.{mock_sse}, 0);
    defer server.stop();
    // Same URL for both runs: Run 1 stalls inside DNS resolution; Run 2
    // resolves the exact same hostname to 127.0.0.1:<server.port> and reuses
    // the Session's existing provider & http.Client without setRoute.
    const endpoint_url = try std.fmt.allocPrint(a, "http://{s}:{d}{s}", .{ stalled_host, server.port, endpoint_path });
    defer a.free(endpoint_url);

    const raw_api = abi.metask_agentcore_get_api(wire.ABI_VERSION_V1) orelse return error.MissingApi;
    const api = try sdk.Api.validate(@ptrCast(@alignCast(raw_api)));

    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&diagnostic);

    var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
    runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
    var runtime: ?*wire.RuntimeHandle = null;
    try testing.expectEqual(wire.STATUS_OK, api.runtime().create()(&runtime_config, null, &runtime, &diagnostic));
    defer {
        var d = std.mem.zeroes(wire.OwnedBytesV1);
        _ = api.runtime().destroy()(runtime, &d);
        api.bufferRelease()(&d);
    }

    var host_config = std.mem.zeroes(wire.SessionHostConfigV1);
    host_config.struct_size = @sizeOf(wire.SessionHostConfigV1);
    host_config.provider_kind_code = provider_kind_code;
    host_config.protocol_kind_code = wire.PROTOCOL_DEFAULT;
    host_config.permission_mode_code = wire.PERMISSION_FULL_ACCESS;
    host_config.shell_policy_code = wire.SHELL_DISABLED;
    host_config.api_key = sdk.bytesView("test-key");
    host_config.base_url = sdk.bytesView(endpoint_url);
    host_config.workspace_root = sdk.bytesView(root);
    host_config.workspace_home = sdk.bytesView(root);
    host_config.run_journal_mode_code = wire.RUN_JOURNAL_EPHEMERAL;

    var session_config = std.mem.zeroes(wire.SessionCreateConfigV1);
    session_config.struct_size = @sizeOf(wire.SessionCreateConfigV1);
    session_config.host = &host_config;
    session_config.model = sdk.bytesView(model);

    var collector = EventCollector{};
    var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
    callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
    callbacks.ctx = &collector;
    callbacks.on_event = EventCollector.onEvent;

    var session: ?*wire.SessionHandle = null;
    try testing.expectEqual(
        wire.STATUS_OK,
        api.session().create()(runtime, &session_config, &callbacks, &session, &diagnostic),
    );
    defer {
        var d = std.mem.zeroes(wire.OwnedBytesV1);
        _ = api.session().destroy()(session, &d);
        api.bufferRelease()(&d);
    }

    var stalled = StalledNameLookup.install();
    defer stalled.remove();

    var io_rt = platform.signal.threadedIo(a, .{});
    defer io_rt.deinit();

    const Aborter = struct {
        api: sdk.Api,
        session: ?*wire.SessionHandle,
        stalled: *const StalledNameLookup,
        io: std.Io,
        called_abort: std.atomic.Value(bool) = .init(false),
        abort_sent_ms: std.atomic.Value(i64) = .init(0),
        abort_status: u32 = std.math.maxInt(u32),

        fn run(ctx: *@This()) void {
            ctx.stalled.awaitAsked(ctx.io, 1) catch return;
            var d = std.mem.zeroes(wire.OwnedBytesV1);
            ctx.abort_sent_ms.store(core.util_time.nowMs(), .release);
            ctx.called_abort.store(true, .release);
            ctx.abort_status = ctx.api.session().abort()(ctx.session, 1, wire.ABORT_USER_REQUEST, &d);
            ctx.api.bufferRelease()(&d);
        }
    };
    var aborter = Aborter{
        .api = api,
        .session = session,
        .stalled = &stalled,
        .io = io_rt.io(),
    };
    const abort_thread = try std.Thread.spawn(.{}, Aborter.run, .{&aborter});

    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 1;
    var first_result = std.mem.zeroes(wire.RunResultV1);

    const first_status = api.session().runText(
        session,
        1,
        sdk.bytesView("hello during stalled dns"),
        &options,
        &first_result,
        &diagnostic,
    );
    const run_ended_ms = core.util_time.nowMs();
    abort_thread.join();

    try testing.expect(aborter.called_abort.load(.acquire));
    try testing.expectEqual(wire.STATUS_OK, aborter.abort_status);
    try testing.expectEqual(wire.STATUS_OK, first_status);
    try testing.expectEqual(wire.STOP_ABORTED, first_result.stop_reason_code);
    try testing.expect(run_ended_ms - aborter.abort_sent_ms.load(.acquire) < 1_000);
    // Must not retry or emit model_error/api_error after abort during stalled DNS lookup.
    try testing.expectEqual(@as(u32, 1), stalled.asked());
    try testing.expect(!collector.saw_model_error.load(.acquire));
    try testing.expect(!collector.saw_api_error.load(.acquire));

    stalled.remove();
    try awaitInFlightZero(io_rt.io());

    // Now resolve the exact same hostname to 127.0.0.1 and verify a subsequent
    // Run on the same Session & http.Client (without setRoute) succeeds.
    name_lookup.replaceSystemLookupForTest(LoopbackNameLookup.resolve);
    defer name_lookup.replaceSystemLookupForTest(null);

    var second_result = std.mem.zeroes(wire.RunResultV1);
    try testing.expectEqual(
        wire.STATUS_OK,
        api.session().runText(
            session,
            2,
            sdk.bytesView("hello after recovery"),
            &options,
            &second_result,
            &diagnostic,
        ),
    );
    try testing.expectEqual(wire.STOP_END_TURN, second_result.stop_reason_code);
    try testing.expectEqual(@as(usize, 1), server.requestCount());
    try testing.expect(!collector.saw_model_error.load(.acquire));
    try testing.expect(!collector.saw_api_error.load(.acquire));
    try awaitInFlightZero(io_rt.io());
}

test "L2 AgentCore ABI: session_abort cancels stalled DNS on OpenAI chat_completions and same Session recovers" {
    try verifyDnsAbortAndRecovery(
        wire.PROVIDER_OPENAI,
        "gpt-4o",
        "stalled-openai.invalid",
        "/v1/chat/completions",
        OPENAI_OK_SSE,
    );
}

test "L2 AgentCore ABI: session_abort cancels stalled DNS on Anthropic messages and same Session recovers" {
    try verifyDnsAbortAndRecovery(
        wire.PROVIDER_ANTHROPIC,
        "claude-sonnet-4-20250514",
        "stalled-anthropic.invalid",
        "/v1/messages",
        ANTHROPIC_OK_SSE,
    );
}
