const std = @import("std");
const cc = @import("test_core");
const platform = @import("platform");

const name_lookup = platform.name_lookup;
const StalledNameLookup = platform.test_support.StalledNameLookup;

const DEADLINE_MS: u32 = 300;
const SLACK_MS: i64 = 1_000;
const STALLED_ORIGIN = "http://stalled-name-lookup.invalid";

const Stopwatch = struct {
    begun: std.Io.Timestamp,

    fn start() Stopwatch {
        return .{ .begun = std.Io.Timestamp.now(clock(), .awake) };
    }

    fn ms(self: Stopwatch) i64 {
        return self.begun.durationTo(std.Io.Timestamp.now(clock(), .awake)).toMilliseconds();
    }

    fn clock() std.Io {
        return std.Io.Threaded.global_single_threaded.io();
    }
};

fn expectEndedAtDeadline(watch: Stopwatch, stalled: *StalledNameLookup) !void {
    const waited = watch.ms();
    try std.testing.expect(waited >= DEADLINE_MS - 50);
    try std.testing.expect(waited < DEADLINE_MS + SLACK_MS);
    try std.testing.expectEqual(@as(u32, 1), stalled.asked());
    try std.testing.expectEqual(@as(u32, 1), name_lookup.inFlight());
}

fn expectNothingLeft(stalled: *StalledNameLookup) !void {
    stalled.release();
    const watch = Stopwatch.start();
    while (name_lookup.inFlight() != 0) {
        if (watch.ms() > 10_000) return error.TestUnexpectedResult;
        try std.Io.sleep(Stopwatch.clock(), .fromMilliseconds(5), .awake);
    }
}

test "L2 #1285 catalog fetch: a name the resolver never answers ends the fetch at its deadline" {
    const a = std.testing.allocator;
    var io_runtime = platform.signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var stalled = StalledNameLookup.install();
    defer stalled.remove();

    const watch = Stopwatch.start();
    try std.testing.expectError(error.TimedOut, cc.api_catalog_fetch.fetchAnswer(a, io_runtime.io(), .{
        .url = STALLED_ORIGIN ++ "/v1/models",
        .timeout_ms = DEADLINE_MS,
    }));
    try expectEndedAtDeadline(watch, &stalled);
    try expectNothingLeft(&stalled);
}

test "L2 #1285 key list: a name the resolver never answers ends the fetch at its deadline" {
    const a = std.testing.allocator;
    var io_runtime = platform.signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var stalled = StalledNameLookup.install();
    defer stalled.remove();

    const watch = Stopwatch.start();
    try std.testing.expectError(error.TimedOut, cc.api_api_keys.fetchList(
        a,
        io_runtime.io(),
        STALLED_ORIGIN ++ "/v1/api-keys",
        "token-1285",
        DEADLINE_MS,
    ));
    try expectEndedAtDeadline(watch, &stalled);
    try expectNothingLeft(&stalled);
}

test "L2 #1285 OAuth refresh: a name the resolver never answers ends the exchange at its deadline" {
    const a = std.testing.allocator;
    var io_runtime = platform.signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var stalled = StalledNameLookup.install();
    defer stalled.remove();

    var http_exchange: cc.api_oauth_exchange.HttpExchange = .{
        .allocator = a,
        .io = io_runtime.io(),
        .endpoint = .{ .token_url = STALLED_ORIGIN ++ "/oauth/token", .client_id = "client-1285" },
        .timeout_ms = DEADLINE_MS,
    };
    const exchange = http_exchange.exchange();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    const watch = Stopwatch.start();
    try std.testing.expectError(
        error.RefreshFailed,
        exchange.run(exchange.ctx, cc.api_oauth_exchange.Slug.lit("stalled"), "refresh-1285", arena.allocator()),
    );
    try expectEndedAtDeadline(watch, &stalled);
    try expectNothingLeft(&stalled);
}

test "L2 #1285 model list: a name the resolver never answers ends the provider client's page at its deadline" {
    const a = std.testing.allocator;
    var io_runtime = platform.signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var stalled = StalledNameLookup.install();
    defer stalled.remove();

    var client = cc.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "key-1285", "model-1285", STALLED_ORIGIN ++ "/v1/messages");
    defer client.deinit();
    var status: u16 = 0;

    const watch = Stopwatch.start();
    try std.testing.expectError(error.TimedOut, cc.client_mod.getModelsList(
        a,
        &client.http_client,
        client.base_url,
        .{ .header = .{ .name = "x-api-key", .value = "key-1285" } },
        &status,
        DEADLINE_MS,
    ));
    try expectEndedAtDeadline(watch, &stalled);
    try std.testing.expectEqual(@as(u16, 0), status);
    try expectNothingLeft(&stalled);
}
