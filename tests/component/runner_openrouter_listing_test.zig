const std = @import("std");
const harness = @import("harness");
const core = @import("test_core");
const runner = @import("test_runner");

const ppaths = @import("platform").paths;
const testing = std.testing;
const catalog = core.api_openrouter_catalog;
const key_store = core.provider_api_key_store;
const App = runner.app_module.App;

const OPENROUTER = core.provider_ids.Slug.lit("openrouter");
const KEY = "test-openrouter-listing-key";
const LISTING =
    \\{"data": [
    \\  {"id": "deepseek/deepseek-v4.1-flash", "name": "DeepSeek: DeepSeek V4.1 Flash", "context_length": 1048576,
    \\   "top_provider": {"max_completion_tokens": 65536},
    \\   "pricing": {"prompt": "0.0000001", "completion": "0.0000004"},
    \\   "supported_parameters": ["tools", "reasoning"], "endpoints": ["/api/v1/chat/completions"]},
    \\  {"id": "moonshotai/kimi-k3", "name": "MoonshotAI: Kimi K3",
    \\   "pricing": {"prompt": "0.0000006", "completion": "0.0000025"},
    \\   "supported_parameters": ["tools"], "endpoints": ["/api/v1/chat/completions"]}
    \\]}
;

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            testing.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
    }
};

const cleared = [_][*:0]const u8{
    "OPENROUTER_API_KEY",
    "DEEPSEEK_API_KEY",
    "METASK_API_KEY",
    "METASK_GATEWAY_URL",
    "METACODES_PROVIDER",
    "METACODES_PRESET",
    "METACODES_KEY_CHECK_URL",
    "METACODES_CONFIG_FILE",
    "METACODES_NO_PROBE",
};

const Case = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    guards: [cleared.len + 3]EnvGuard,
    guard_count: usize,

    fn init(self: *Case) !void {
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        self.tmp = testing.tmpDir(.{});
        self.guard_count = 0;
        self.root = self.root_buf[0..try self.tmp.dir.realPath(testing.io, &self.root_buf)];
        for (cleared) |name| try self.setEnv(name, null);
        try self.setEnv("HOME", (try self.arena.allocator().dupeZ(u8, self.root)).ptr);
        try self.setEnv("METACODES_KG_AUTOSTART", "0");
    }

    fn deinit(self: *Case) void {
        var index = self.guard_count;
        while (index > 0) {
            index -= 1;
            self.guards[index].restore();
        }
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn setEnv(self: *Case, name: [*:0]const u8, value: ?[*:0]const u8) !void {
        self.guards[self.guard_count] = try EnvGuard.set(name, value);
        self.guard_count += 1;
    }

    fn openRouterAt(self: *Case, server: *harness.MockServer) !void {
        const url = try server.urlOwned(self.arena.allocator());
        const origin = url[0 .. url.len - "/v1/messages".len];
        try self.setEnv(core.api_openrouter_login.ORIGIN_ENV, (try self.arena.allocator().dupeZ(u8, origin)).ptr);
    }

    fn storeKey(self: *Case) !void {
        try key_store.saveWithMeta(testing.allocator, self.root, OPENROUTER, .api_key, KEY, null, .{ .obtained = .browser_sign_in }, 1);
    }
};

fn requestLine(captured: harness.CapturedRequest) []const u8 {
    const end = std.mem.indexOf(u8, captured.raw, "\r\n") orelse captured.raw.len;
    return captured.raw[0..end];
}

fn headerValue(captured: harness.CapturedRequest, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, captured.raw, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

fn expectListingRequest(captured: harness.CapturedRequest) !void {
    try testing.expectEqualStrings("GET /api/v1/models/user HTTP/1.1", requestLine(captured));
    try testing.expectEqualStrings("Bearer " ++ KEY, headerValue(captured, "authorization") orelse return error.NoAuthorization);
}

fn waitFinished(refresh: *catalog.Refresh) !void {
    const deadline = core.util_time.nowMs() + 10_000;
    while (!refresh.finished()) : (core.util_time.sleepMs(10)) {
        if (core.util_time.nowMs() >= deadline) return error.RefreshNeverFinished;
    }
}

test "L2 OpenRouter background listing: a dropped connection is tried once more with the key, and the second answer is kept" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startFlaky(LISTING, 1);
    defer server.stop();
    try case.openRouterAt(server);

    const refresh = try catalog.Refresh.start(KEY, case.root, .{ .retry_pause_ms = 20 });
    defer refresh.release();
    try waitFinished(refresh);

    try testing.expect(refresh.kept());
    try testing.expectEqual(@as(usize, 2), server.requestCount());
    try expectListingRequest(server.lastRequest() orelse return error.NoRequest);
    try testing.expectEqual(catalog.Kept.fresh, catalog.keptAge(testing.allocator, case.root));
}

test "L2 OpenRouter background listing: a connection dropped twice is tried exactly twice, fails as a connection failure and keeps nothing" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var server = try harness.MockServer.startFlaky(LISTING, 3);
    defer server.stop();
    try case.openRouterAt(server);

    const refresh = try catalog.Refresh.start(KEY, case.root, .{ .retry_pause_ms = 20 });
    defer refresh.release();
    try waitFinished(refresh);

    try testing.expect(!refresh.kept());
    try testing.expectEqual(catalog.Failure.connection, refresh.failureReason());
    try testing.expectEqual(@as(usize, 2), server.requestCount());
    try testing.expectEqual(catalog.Kept.none, catalog.keptAge(testing.allocator, case.root));
}

fn noHelp() void {}

test "L2 OpenRouter: a session with a stored key and no listing kept downloads the listing in the background once it builds its model catalog, and lists the models" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena.allocator();
    var listing_server = try harness.MockServer.start(LISTING, 0);
    defer listing_server.stop();
    try case.openRouterAt(listing_server);
    var provider_server = try harness.MockServer.startRepeatingStatus("{\"data\":[]}", "HTTP/1.1 200 OK", "");
    defer provider_server.stop();
    try case.storeKey();
    try testing.expectEqual(catalog.Kept.none, catalog.keptAge(testing.allocator, case.root));

    const base_url = try a.dupeZ(u8, try provider_server.urlOwned(a));
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "--base-url", base_url.ptr }, a, noHelp);
    try testing.expect(config.parse_error == null);
    config.state_root = case.root;
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const app = try App.initWithOptions(testing.allocator, io_runtime.io(), config, "test-key", .{ .models_cache = true });
    defer app.deinit();
    app.openrouter_retry_pause_ms = 20;

    try testing.expect(app.openrouter_refresh == null);
    _ = try app.providerHost();
    try testing.expect(app.openrouter_refresh != null);
    const deadline = core.util_time.nowMs() + 10_000;
    var listed = false;
    while (app.openrouter_refresh != null) : (core.util_time.sleepMs(10)) {
        if (core.util_time.nowMs() >= deadline) return error.RefreshNeverFinished;
        listed = app.takeOpenRouterRefresh(core.util_time.nowMs()).listed or listed;
    }
    try testing.expect(listed);
    try testing.expectEqual(@as(usize, 1), listing_server.requestCount());
    try expectListingRequest(listing_server.lastRequest() orelse return error.NoRequest);
    try testing.expectEqual(catalog.Kept.fresh, catalog.keptAge(testing.allocator, case.root));

    var offered: usize = 0;
    for ((try app.providerHost()).kernel.catalogSnapshot().items()) |item| {
        if (item.provider_id.eqlText("openrouter")) offered += 1;
    }
    try testing.expectEqual(@as(usize, 2), offered);
}
