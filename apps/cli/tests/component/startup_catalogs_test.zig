//! L2: what a start asks the gateway for, and when.
//!
//! The 2026-10-23 startup trace showed two fixed round trips before the
//! banner: the account's API-key list (refused with a plain API key, every
//! start) and `/v1/models` (~0.25 s). Locked here on a real `App.init`
//! against a MockServer that records every request:
//!   - startup sends `GET /v1/models` and nothing else; the key list waits
//!     for the `/models` key menu (`App.ensureApiKeyCatalog`), is skipped
//!     outright when only an API key could be sent to the account endpoint,
//!     and is fetched with the login token (or with the API key from a named
//!     `METACODE_API_KEYS_URL`) when there is one;
//!   - with the REPL's `models_cache`, a cold start fetches `/v1/models` and
//!     waits for it at most the startup wait, and stores it; a warm start
//!     sends nothing before init returns, answers from the stored copy, and a
//!     background refresh that the REPL adopts updates both the catalog and
//!     the copy; an expired copy is a cold start; an answer for a credential
//!     the session has since left is dropped.

const std = @import("std");
const cli_args = @import("cli_arguments.zig");
const app_mod = @import("metacodes-runner").app_root;
const routing = @import("metacodes-runner").routing;
const core = @import("test_core");
const harness = @import("harness");
const ppaths = @import("platform").paths;
const pfs = @import("platform").fs;

/// Sets (or unsets, with null) one variable and puts the old value back.
const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const a = std.testing.allocator;
        const previous = if (std.c.getenv(name)) |raw| try a.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            std.testing.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
    }
};

const MODELS_A =
    \\{"data":[{"id":"claude-sonnet-4-5","max_tokens":11111,"max_input_tokens":100000}]}
;
const MODELS_B =
    \\{"data":[{"id":"claude-sonnet-4-5","max_tokens":22222,"max_input_tokens":200000}]}
;
const MODELS_C =
    \\{"data":[{"id":"claude-sonnet-4-5","max_tokens":33333,"max_input_tokens":300000}]}
;
const KEYS =
    \\{"code":0,"data":{"items":[
    \\{"id":1,"name":"Prod key","key":"sk-prod-1111","status":"active"},
    \\{"id":2,"name":"Dev key","key":"sk-dev-2222","status":"active"}]}}
;

/// A HOME and a state root of their own, a probe-enabled environment, and the
/// guards that undo it. Each `start` builds a fresh App against `url`.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    io_rt: std.Io.Threaded,
    guards: [16]EnvGuard,
    guard_count: usize = 0,
    home: []const u8,
    state: []const u8,

    fn setup(self: *Fixture) !void {
        const a = std.testing.allocator;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(std.testing.io, &root_buffer);
        self.arena = std.heap.ArenaAllocator.init(a);
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        const root = try arena.dupe(u8, root_buffer[0..len]);
        try self.tmp.dir.createDirPath(std.testing.io, "home");
        try self.tmp.dir.createDirPath(std.testing.io, "state");
        self.home = try std.fs.path.join(arena, &.{ root, "home" });
        self.state = try std.fs.path.join(arena, &.{ root, "state" });
        self.guard_count = 0;
        errdefer self.restoreGuards();
        try self.guard("HOME", (try arena.dupeZ(u8, self.home)).ptr);
        try self.guard("CODEX_HOME", (try std.fs.path.joinZ(arena, &.{ self.home, ".codex" })).ptr);
        // The probes under test run only without METACODES_NO_PROBE.
        try self.guard("METACODES_NO_PROBE", null);
        try self.guard("METACODES_KG_AUTOSTART", "0");
        try self.guard("METACODE_API_KEYS_URL", null);
        try self.guard("METACODES_JEV_URL", "");
        self.io_rt = @import("platform").signal.threadedIo(arena, .{});
    }

    fn guard(self: *Fixture, name: [*:0]const u8, value: ?[*:0]const u8) !void {
        self.guards[self.guard_count] = try EnvGuard.set(name, value);
        self.guard_count += 1;
    }

    fn restoreGuards(self: *Fixture) void {
        while (self.guard_count > 0) {
            self.guard_count -= 1;
            self.guards[self.guard_count].restore();
        }
    }

    fn deinit(self: *Fixture) void {
        self.io_rt.deinit();
        self.restoreGuards();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn start(self: *Fixture, url: []const u8, options: app_mod.App.InitOptions) !*app_mod.App {
        const arena = self.arena.allocator();
        const argv = [_][*:0]const u8{
            "metacodes",
            "--permission",
            "bypassPermissions",
            "--base-url",
            (try arena.dupeZ(u8, url)).ptr,
            "--model",
            "claude-sonnet-4-5",
        };
        var config = cli_args.parse(&argv, arena);
        try std.testing.expect(config.parse_error == null);
        config.state_root = self.state;
        return app_mod.App.initWithOptions(std.testing.allocator, self.io_rt.io(), config, "test-key", options);
    }

    fn clearSignInEnv(self: *Fixture) !void {
        for ([_][*:0]const u8{
            "METASK_API_KEY",
            "METASK_GATEWAY_URL",
            "METASK_SITE_URL",
            "METACODES_PROVIDER",
            "METACODES_CONFIG_FILE",
            "METACODES_AUTH_FILE",
            "METACODES_OAUTH_DIR",
            "OPENROUTER_API_KEY",
        }) |name| try self.guard(name, null);
    }

    fn storeMetaskSession(self: *Fixture, gateway: []const u8, access: []const u8) !void {
        var session = try core.provider_oauth.Session.initHome(std.testing.allocator, self.state, core.provider_ids.Slug.lit("metask"));
        defer session.deinit();
        try session.importOutcome(.{
            .access_token = access,
            .refresh_token = "fake-metask-refresh-0100",
            .expires_in_seconds = 3600,
            .gateway_url = gateway,
        }, core.util_time.nowUnix());
    }

    fn startSignedIn(self: *Fixture, gateway: []const u8, access: []const u8, options: app_mod.App.InitOptions) !*app_mod.App {
        try self.storeMetaskSession(gateway, access);
        const arena = self.arena.allocator();
        const argv = [_][*:0]const u8{ "metacodes", "--permission", "bypassPermissions", "--provider", "metask" };
        var config = cli_args.parse(&argv, arena);
        try std.testing.expect(config.parse_error == null);
        config.state_root = self.state;
        config.metask_oauth_selected = true;
        config.resolved_provider_id = "metask";
        config.base_url = try std.fmt.allocPrint(arena, "{s}/v1/messages", .{gateway});
        config.model = "glm-5.3-flash";
        config.model_explicit = true;
        return app_mod.App.initWithOptions(std.testing.allocator, self.io_rt.io(), config, access, options);
    }

    fn keptMetaskList(self: *Fixture, gateway: []const u8) ?[]u8 {
        return app_mod.metask_listing_mod.kept(std.testing.allocator, self.state, .{ .session = .{ .gateway = gateway, .bearer = "" } });
    }

    fn expectNoKeptCopyHolds(self: *Fixture, secret: []const u8) !void {
        const a = std.testing.allocator;
        const models = try std.fs.path.join(a, &.{ self.state, "cache", "models" });
        defer a.free(models);
        var dir = try std.Io.Dir.openDirAbsolute(std.testing.io, models, .{ .iterate = true });
        defer dir.close(std.testing.io);
        var files: usize = 0;
        var it = dir.iterate();
        while (try it.next(std.testing.io)) |entry| {
            const bytes = try dir.readFileAlloc(std.testing.io, entry.name, a, .limited(1 << 20));
            defer a.free(bytes);
            try std.testing.expect(std.mem.indexOf(u8, bytes, secret) == null);
            try std.testing.expect(std.mem.indexOf(u8, entry.name, secret) == null);
            files += 1;
        }
        try std.testing.expect(files != 0);
    }

    /// The stored `/v1/models` copy for this fixture's route, if any.
    fn cached(self: *Fixture, url: []const u8, api_key: []const u8) ?[]u8 {
        const a = std.testing.allocator;
        const value = std.fmt.allocPrint(a, "Bearer {s}", .{api_key}) catch return null;
        defer a.free(value);
        const key = core.models_cache.Key.of(url, .{ .name = "authorization", .value = value });
        return core.models_cache.load(a, self.state, key, url, core.util_time.nowUnix(), core.models_cache.TTL_SECONDS);
    }
};

fn requestLine(srv: *harness.MockServer, index: usize) []const u8 {
    const req = srv.requestAt(index) orelse return "";
    const end = std.mem.indexOf(u8, req.raw, "\r\n") orelse req.raw.len;
    return req.raw[0..end];
}

fn hasHeader(srv: *harness.MockServer, index: usize, line: []const u8) bool {
    const req = srv.requestAt(index) orelse return false;
    return std.ascii.indexOfIgnoreCase(req.raw, line) != null;
}

/// Wait for the background refresh to settle (it talks to a local mock).
fn waitTaken(app: *app_mod.App, comptime taken: fn (*app_mod.App) bool) !void {
    var waited_ms: u32 = 0;
    while (!taken(app)) : (waited_ms += 5) {
        if (waited_ms > 20_000) return error.WaitTimedOut;
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
}

fn loadApiKeyCatalog(app: *app_mod.App) !void {
    app.ensureApiKeyCatalog();
    try waitTaken(app, app_mod.App.takeApiKeyCatalog);
}

fn pickApiKey(app: *app_mod.App, index: usize) !void {
    try app.selectApiKeyForModels(index);
    try waitTaken(app, app_mod.App.takeModelsRefresh);
}

const SIGN_IN_ACCESS = "fake-metask-access-0101";
const ROTATED_ACCESS = "fake-metask-access-0102";
const GATEWAY_LIST =
    \\{"object":"list","data":[{"id":"glm-5.3-flash","display_name":"GLM 5.3 Flash","max_tokens":8192}]}
;
const GATEWAY_LIST_GREW =
    \\{"object":"list","data":[{"id":"glm-5.3-flash","display_name":"GLM 5.3 Flash","max_tokens":16384},
    \\{"id":"kimi-k3","display_name":"Kimi K3","max_tokens":32768}]}
;
const GATEWAY_LIST_GREW_AGAIN =
    \\{"object":"list","data":[{"id":"glm-5.3-flash","display_name":"GLM 5.3 Flash","max_tokens":16384},
    \\{"id":"kimi-k3","display_name":"Kimi K3","max_tokens":32768},{"id":"glm-6","display_name":"GLM 6","max_tokens":65536}]}
;

fn gatewayOrigin(srv: *harness.MockServer) ![]u8 {
    const url = try srv.urlOwned(std.testing.allocator);
    defer std.testing.allocator.free(url);
    return std.testing.allocator.dupe(u8, url[0 .. url.len - "/v1/messages".len]);
}

fn offersMetaskModel(app: *app_mod.App, model: []const u8) !bool {
    const host = try app.providerHost();
    for (host.kernel.catalogSnapshot().items()) |offer| {
        if (offer.provider_id.eqlText("metask") and std.mem.eql(u8, offer.request_model_id, model)) return true;
    }
    return false;
}

fn pickerListsMetaskModel(app: *app_mod.App, model: []const u8) bool {
    var listing = app.modelRoutes().snapshot(std.testing.allocator) catch return false;
    defer listing.deinit();
    for (listing.offers) |offer| {
        if (offer.provider_id.eqlText("metask") and std.mem.eql(u8, offer.request_model_id, model)) return true;
    }
    return false;
}

fn waitMetaskList(app: *app_mod.App) !void {
    const refresh = app.metask_session_list.refresh orelse return error.NoRefresh;
    var waited_ms: u32 = 0;
    while (!refresh.finished()) : (waited_ms += 5) {
        if (waited_ms > 10_000) return error.RefreshTimeout;
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
}

fn waitRefresh(app: *app_mod.App) !void {
    const refresh = app.models_refresh orelse return error.NoRefresh;
    var waited_ms: u32 = 0;
    while (!refresh.finished()) : (waited_ms += 5) {
        if (waited_ms > 10_000) return error.RefreshTimeout;
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
}

test "L2 startup: init asks only for /v1/models; a plain API key never reaches the account key endpoint" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    var srv = try harness.MockServer.startCassette(&.{MODELS_A}, 0);
    defer srv.stop();
    const url = try srv.urlOwned(std.testing.allocator);
    defer std.testing.allocator.free(url);

    const app = try fx.start(url, .{});
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expect(std.mem.startsWith(u8, requestLine(srv, 0), "GET /v1/models "));
    try std.testing.expectEqual(@as(u32, 11111), app.api_client.resolveMaxTokens());
    try std.testing.expectEqual(app_mod.ApiKeyCatalogLoad.deferred, app.api_key_catalog_load);
    try std.testing.expectEqual(@as(usize, 0), app.api_key_catalog.entries.items.len);

    // The key menu needs the list: no login token, no named endpoint → no request,
    // and the key in use is the one entry.
    try loadApiKeyCatalog(app);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expectEqual(@as(usize, 1), app.api_key_catalog.entries.items.len);
    try std.testing.expectEqualStrings("Current API key", app.api_key_catalog.entries.items[0].label);
    try std.testing.expectEqualStrings("test-key", app.api_key_catalog.entries.items[0].secret);
    // Once.
    app.ensureApiKeyCatalog();
    try std.testing.expectEqual(@as(usize, 1), app.api_key_catalog.entries.items.len);
}

test "L2 startup: a named key endpoint gets the API key when the key menu first needs it" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    var srv = try harness.MockServer.startCassette(&.{ MODELS_A, KEYS }, 0);
    defer srv.stop();
    const url = try srv.urlOwned(std.testing.allocator);
    defer std.testing.allocator.free(url);
    const keys_url = try std.fmt.allocPrintSentinel(fx.arena.allocator(), "http://127.0.0.1:{d}/api/v1/keys?page=1&page_size=100", .{srv.port}, 0);
    try fx.guard("METACODE_API_KEYS_URL", keys_url.ptr);

    const app = try fx.start(url, .{});
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());

    try loadApiKeyCatalog(app);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    try std.testing.expect(std.mem.startsWith(u8, requestLine(srv, 1), "GET /api/v1/keys?page=1&page_size=100 "));
    try std.testing.expect(hasHeader(srv, 1, "authorization: Bearer test-key"));
    try std.testing.expectEqual(@as(usize, 2), app.api_key_catalog.entries.items.len);
    try std.testing.expectEqualStrings("Dev key", app.api_key_catalog.entries.items[1].label);
}

test "L2 startup: a stored login token lists the account's keys, still only when the menu needs them" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const a = std.testing.allocator;
    var creds = core.core_auth.StoredCredentials{ .oauth = .{
        .access_token = try a.dupe(u8, "login-token-l2"),
        .refresh_token = try a.dupe(u8, "login-refresh-l2"),
        .expires_at = core.util_time.nowUnix() + 3600,
    } };
    defer creds.deinit(a);
    try core.core_auth.saveDefault(a, fx.state, creds);

    var srv = try harness.MockServer.startCassette(&.{ MODELS_A, KEYS }, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    const app = try fx.start(url, .{});
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());

    try loadApiKeyCatalog(app);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    try std.testing.expect(std.mem.startsWith(u8, requestLine(srv, 1), "GET /api/v1/keys?page=1&page_size=100 "));
    try std.testing.expect(hasHeader(srv, 1, "authorization: Bearer login-token-l2"));
    try std.testing.expectEqual(@as(usize, 2), app.api_key_catalog.entries.items.len);
}

test "L2 startup: with the models cache, a cold start fetches /v1/models before init returns and stores the answer" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassette(&.{MODELS_A}, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);

    const app = try fx.start(url, .{ .models_cache = true });
    defer app.deinit();
    // The same request, answered before init returns, as without the cache.
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expect(std.mem.startsWith(u8, requestLine(srv, 0), "GET /v1/models "));
    try std.testing.expect(app.models_refresh == null);
    try std.testing.expectEqual(@as(u32, 11111), app.api_client.resolveMaxTokens());
    const stored = fx.cached(url, "test-key") orelse return error.NotStored;
    defer a.free(stored);
    try std.testing.expectEqualStrings(MODELS_A, stored);
    // Keyed by credential: another key has no copy.
    try std.testing.expect(fx.cached(url, "other-key") == null);
}

test "L2 startup: a warm start answers from the stored copy and adopts the background refresh at the REPL's idle point" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassette(&.{MODELS_B}, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    const key = core.models_cache.Key.of(url, .{ .name = "authorization", .value = "Bearer test-key" });
    try core.models_cache.store(a, fx.state, key, url, MODELS_A, core.util_time.nowUnix());

    const app = try fx.start(url, .{ .models_cache = true });
    defer app.deinit();
    // Init answered from the copy: the first request carries its limits.
    try std.testing.expect(app.models_refresh != null);
    try std.testing.expectEqual(@as(u32, 11111), app.api_client.resolveMaxTokens());
    try waitRefresh(app);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expect(std.mem.startsWith(u8, requestLine(srv, 0), "GET /v1/models "));
    try std.testing.expect(hasHeader(srv, 0, "authorization: Bearer test-key"));
    // Until the REPL adopts it, the session keeps the copy's answer.
    try std.testing.expectEqual(@as(u32, 11111), app.api_client.resolveMaxTokens());
    app.adoptModelCatalogRefresh();
    try std.testing.expect(app.models_refresh == null);
    try std.testing.expectEqual(@as(u32, 22222), app.api_client.resolveMaxTokens());
    // And the next start's copy is the refreshed answer.
    const stored = fx.cached(url, "test-key") orelse return error.NotStored;
    defer a.free(stored);
    try std.testing.expectEqualStrings(MODELS_B, stored);
}

test "L2 startup: an expired models copy is a cold start" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassette(&.{MODELS_B}, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    const key = core.models_cache.Key.of(url, .{ .name = "authorization", .value = "Bearer test-key" });
    try core.models_cache.store(a, fx.state, key, url, MODELS_A, core.util_time.nowUnix() - core.models_cache.TTL_SECONDS - 60);

    const app = try fx.start(url, .{ .models_cache = true });
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expect(app.models_refresh == null);
    try std.testing.expectEqual(@as(u32, 22222), app.api_client.resolveMaxTokens());
    const stored = fx.cached(url, "test-key") orelse return error.NotStored;
    defer a.free(stored);
    try std.testing.expectEqualStrings(MODELS_B, stored);
}

test "L2 startup: a refresh for a key the session has since left is dropped" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const a = std.testing.allocator;
    // Refresh (B), then the key list, then the probe for the picked key (C).
    var srv = try harness.MockServer.startCassette(&.{ MODELS_B, KEYS, MODELS_C }, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    const keys_url = try std.fmt.allocPrintSentinel(fx.arena.allocator(), "http://127.0.0.1:{d}/api/v1/keys?page=1&page_size=100", .{srv.port}, 0);
    try fx.guard("METACODE_API_KEYS_URL", keys_url.ptr);
    const key = core.models_cache.Key.of(url, .{ .name = "authorization", .value = "Bearer test-key" });
    try core.models_cache.store(a, fx.state, key, url, MODELS_A, core.util_time.nowUnix());

    const app = try fx.start(url, .{ .models_cache = true });
    defer app.deinit();
    try waitRefresh(app);
    // `/models`: pick the Dev key; its own probe answers C.
    try loadApiKeyCatalog(app);
    try pickApiKey(app, 1);
    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
    try std.testing.expect(hasHeader(srv, 2, "authorization: Bearer sk-dev-2222"));
    try std.testing.expectEqual(@as(u32, 33333), app.api_client.resolveMaxTokens());
    // The finished refresh answered for test-key: not this session's key any more.
    app.adoptModelCatalogRefresh();
    try std.testing.expect(app.models_refresh == null);
    try std.testing.expectEqual(@as(u32, 33333), app.api_client.resolveMaxTokens());
}

test "L2 startup: the Metask sign-in list, once older than the refresh interval, is fetched again at an idle point that does not wait for it; a model the gateway added is offered without a restart" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    try fx.clearSignInEnv();
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassette(&.{ GATEWAY_LIST, GATEWAY_LIST_GREW }, 0);
    defer srv.stop();
    const gateway = try gatewayOrigin(srv);
    defer a.free(gateway);

    const app = try fx.startSignedIn(gateway, SIGN_IN_ACCESS, .{ .models_cache = true });
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expect(std.mem.startsWith(u8, requestLine(srv, 0), "GET /v1/models "));
    try std.testing.expect(try offersMetaskModel(app, "glm-5.3-flash"));
    try std.testing.expect(!try offersMetaskModel(app, "kimi-k3"));
    try std.testing.expectEqual(@as(u32, 8192), app.api_client.resolveMaxTokens());

    app.adoptModelCatalogRefresh();
    try std.testing.expect(app.metask_session_list.refresh == null);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());

    srv.gateResponseAt(1);
    app.metask_session_list.due_ms = core.util_time.nowMs();
    app.adoptModelCatalogRefresh();
    try srv.waitUntilResponseGated();
    try std.testing.expect(app.metask_session_list.refresh != null);
    try std.testing.expect(!app.takeMetaskSessionList());
    app.adoptModelCatalogRefresh();
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    try std.testing.expect(!try offersMetaskModel(app, "kimi-k3"));
    srv.releaseGatedResponse();

    try waitMetaskList(app);
    try std.testing.expect(std.mem.startsWith(u8, requestLine(srv, 1), "GET /v1/models "));
    try std.testing.expect(hasHeader(srv, 1, "authorization: Bearer " ++ SIGN_IN_ACCESS));
    try std.testing.expect(!try offersMetaskModel(app, "kimi-k3"));
    app.adoptModelCatalogRefresh();
    try std.testing.expect(app.metask_session_list.refresh == null);
    try std.testing.expect(try offersMetaskModel(app, "kimi-k3"));
    try std.testing.expect(pickerListsMetaskModel(app, "kimi-k3"));
    try std.testing.expectEqual(@as(u32, 16384), app.api_client.resolveMaxTokens());

    const kept = fx.keptMetaskList(gateway) orelse return error.NotKept;
    defer a.free(kept);
    try std.testing.expectEqualStrings(GATEWAY_LIST_GREW, kept);
    app.adoptModelCatalogRefresh();
    try std.testing.expect(app.metask_session_list.refresh == null);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
}

fn startOnDeepSeek(fx: *Fixture, endpoint_base: []const u8) !*app_mod.App {
    const arena = fx.arena.allocator();
    const argv = [_][*:0]const u8{ "metacodes", "--permission", "bypassPermissions", "--provider", "deepseek" };
    var config = cli_args.parse(&argv, arena);
    try std.testing.expect(config.parse_error == null);
    config.state_root = fx.state;
    var registry = try core.provider_registry.ProviderRegistry.initWithBuiltins(std.testing.allocator);
    defer registry.deinit();
    routing.applyStartupOutcome(&config, arena, try core.provider_startup.resolve(arena, &registry, .{ .provider = "deepseek", .base_url = endpoint_base }));
    return app_mod.App.initWithOptions(std.testing.allocator, fx.io_rt.io(), config, "fake-deepseek-key-0103", .{ .models_cache = true });
}

fn currentProvider(app: *app_mod.App) ![]const u8 {
    const host = try app.providerHost();
    const current = host.kernel.currentOfferId() orelse return error.NoCurrentOffer;
    const offer = host.kernel.catalogSnapshot().find(current) orelse return error.NoCurrentOffer;
    return offer.provider_id.slice();
}

fn pickerOffersReadyMetaskModel(app: *app_mod.App, model: []const u8) bool {
    var listing = app.modelRoutes().snapshot(std.testing.allocator) catch return false;
    defer listing.deinit();
    for (listing.offers, 0..) |offer, index| {
        if (offer.provider_id.eqlText("metask") and std.mem.eql(u8, offer.request_model_id, model)) return listing.ready[index];
    }
    return false;
}

test "L2 #1230 a start on another provider lists the stored Metask sign-in: the kept list at once, the gateway's list at the first idle point, and the route stays where it started" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    try fx.clearSignInEnv();
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassette(&.{GATEWAY_LIST_GREW}, 0);
    defer srv.stop();
    const gateway = try gatewayOrigin(srv);
    defer a.free(gateway);
    var deepseek = try harness.MockServer.start("{}", 0);
    defer deepseek.stop();
    const deepseek_origin = try gatewayOrigin(deepseek);
    defer a.free(deepseek_origin);

    try fx.storeMetaskSession(gateway, SIGN_IN_ACCESS);
    app_mod.metask_listing_mod.keep(a, fx.state, .{ .session = .{ .gateway = gateway, .bearer = "" } }, GATEWAY_LIST);

    const app = try startOnDeepSeek(&fx, deepseek_origin);
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 0), srv.requestCount());
    try std.testing.expect(!app.config.metask_oauth_selected);
    try std.testing.expectEqualStrings("deepseek", app.config.resolved_provider_id.?);
    const started_offer = (try app.providerHost()).kernel.currentOfferId();
    try std.testing.expect(try offersMetaskModel(app, "glm-5.3-flash"));
    try std.testing.expect(pickerOffersReadyMetaskModel(app, "glm-5.3-flash"));

    app.adoptModelCatalogRefresh();
    try waitMetaskList(app);
    app.adoptModelCatalogRefresh();
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expect(std.mem.startsWith(u8, requestLine(srv, 0), "GET /v1/models "));
    try std.testing.expect(hasHeader(srv, 0, "authorization: Bearer " ++ SIGN_IN_ACCESS));
    try std.testing.expect(try offersMetaskModel(app, "kimi-k3"));
    try std.testing.expect(pickerOffersReadyMetaskModel(app, "kimi-k3"));
    try std.testing.expect(!app.config.metask_oauth_selected);
    try std.testing.expectEqualStrings("deepseek", app.config.resolved_provider_id.?);
    try std.testing.expectEqual(started_offer, (try app.providerHost()).kernel.currentOfferId());
    try std.testing.expect(std.mem.startsWith(u8, app.config.base_url.?, deepseek_origin));
    for (0..deepseek.requestCount()) |index| {
        try std.testing.expect(!hasHeader(deepseek, index, SIGN_IN_ACCESS));
    }

    const host = try app.providerHost();
    const offer_id = (try metaskOfferOn(app, "kimi-k3", "anthropic_messages")) orelse return error.NoMetaskRoute;
    const picked = host.kernel.catalogSnapshot().find(offer_id) orelse return error.NoMetaskRoute;
    const committed = try app.commitModelSelection(.{
        .offer_id = picked.offer_id,
        .offer_revision = picked.offer_revision,
        .controls = .{},
        .scope = .session,
    });
    try std.testing.expect(committed == .committed);
    try std.testing.expectEqualStrings("metask", try currentProvider(app));
}

test "L2 #1230 a Metask model from the kept list is refused once another process signs Metask in to another gateway, and that sign-in's bearer is bound to neither gateway" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    try fx.clearSignInEnv();
    const a = std.testing.allocator;
    var listed = try harness.MockServer.startCassette(&.{GATEWAY_LIST}, 0);
    defer listed.stop();
    const listed_gateway = try gatewayOrigin(listed);
    defer a.free(listed_gateway);
    var relogged = try harness.MockServer.startCassette(&.{GATEWAY_LIST}, 0);
    defer relogged.stop();
    const relogged_gateway = try gatewayOrigin(relogged);
    defer a.free(relogged_gateway);
    var deepseek = try harness.MockServer.start("{}", 0);
    defer deepseek.stop();
    const deepseek_origin = try gatewayOrigin(deepseek);
    defer a.free(deepseek_origin);

    try fx.storeMetaskSession(listed_gateway, SIGN_IN_ACCESS);
    app_mod.metask_listing_mod.keep(a, fx.state, .{ .session = .{ .gateway = listed_gateway, .bearer = "" } }, GATEWAY_LIST);
    const app = try startOnDeepSeek(&fx, deepseek_origin);
    defer app.deinit();
    const started_offer = (try app.providerHost()).kernel.currentOfferId();
    const started_endpoint = try a.dupe(u8, app.config.base_url.?);
    defer a.free(started_endpoint);
    try std.testing.expect(try offersMetaskModel(app, "glm-5.3-flash"));

    try fx.storeMetaskSession(relogged_gateway, ROTATED_ACCESS);
    const host = try app.providerHost();
    const offer_id = (try metaskOfferOn(app, "glm-5.3-flash", "anthropic_messages")) orelse return error.NoMetaskRoute;
    const picked = host.kernel.catalogSnapshot().find(offer_id) orelse return error.NoMetaskRoute;
    try std.testing.expectError(error.GatewayChanged, app.commitModelSelection(.{
        .offer_id = picked.offer_id,
        .offer_revision = picked.offer_revision,
        .controls = .{},
        .scope = .session,
    }));
    try std.testing.expectEqual(started_offer, host.kernel.currentOfferId());
    try std.testing.expectEqualStrings(started_endpoint, app.config.base_url.?);
    try std.testing.expect(!std.mem.startsWith(u8, app.config.base_url.?, listed_gateway));
    try std.testing.expectEqual(@as(usize, 0), listed.requestCount());
    try std.testing.expectEqual(@as(usize, 0), relogged.requestCount());
    for (0..deepseek.requestCount()) |index| {
        try std.testing.expect(!hasHeader(deepseek, index, ROTATED_ACCESS));
    }

    app.adoptModelCatalogRefresh();
    try std.testing.expect(app.metask_session_list.refresh == null);
    try std.testing.expectEqual(@as(usize, 0), listed.requestCount());
    try std.testing.expectEqual(@as(usize, 0), relogged.requestCount());
}

fn failPickOfAnotherOAuthProvider(app: *app_mod.App) !void {
    const host = try app.providerHost();
    const offer = for (host.kernel.catalogSnapshot().items()) |*candidate| {
        if (candidate.provider_id.eqlText("chatgpt-codex")) break candidate;
    } else return error.NoOAuthProviderOffer;
    try std.testing.expect(std.meta.isError(app.commitModelSelection(.{
        .offer_id = offer.offer_id,
        .offer_revision = offer.offer_revision,
        .controls = .{},
        .scope = .session,
    })));
}

fn expectRouteKeepsBearer(app: *app_mod.App, listed_gateway: []const u8, kept: []const u8, foreign: []const u8) !void {
    try std.testing.expect(std.mem.startsWith(u8, app.config.base_url.?, listed_gateway));
    _ = app.refreshRouteCredential() catch false;
    try std.testing.expectEqualStrings(kept, app.api_key);
    try std.testing.expect(!std.mem.eql(u8, app.api_key, foreign));
    try std.testing.expect(std.mem.startsWith(u8, app.config.base_url.?, listed_gateway));
}

test "L2 #1230 after another process signs Metask in to another gateway, a failed pick of another OAuth provider does not hand the new sign-in's bearer to the listed gateway's route" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    try fx.clearSignInEnv();
    ppaths.setEnv("METASK_SITE_URL", "http://127.0.0.1:1");
    const a = std.testing.allocator;
    var listed = try harness.MockServer.startCassette(&.{GATEWAY_LIST}, 0);
    defer listed.stop();
    const listed_gateway = try gatewayOrigin(listed);
    defer a.free(listed_gateway);
    var relogged = try harness.MockServer.startCassette(&.{GATEWAY_LIST}, 0);
    defer relogged.stop();
    const relogged_gateway = try gatewayOrigin(relogged);
    defer a.free(relogged_gateway);
    var deepseek = try harness.MockServer.start("{}", 0);
    defer deepseek.stop();
    const deepseek_origin = try gatewayOrigin(deepseek);
    defer a.free(deepseek_origin);

    try fx.storeMetaskSession(listed_gateway, SIGN_IN_ACCESS);
    app_mod.metask_listing_mod.keep(a, fx.state, .{ .session = .{ .gateway = listed_gateway, .bearer = "" } }, GATEWAY_LIST);
    const app = try startOnDeepSeek(&fx, deepseek_origin);
    defer app.deinit();
    const host = try app.providerHost();
    const offer_id = (try metaskOfferOn(app, "glm-5.3-flash", "anthropic_messages")) orelse return error.NoMetaskRoute;
    const picked = host.kernel.catalogSnapshot().find(offer_id) orelse return error.NoMetaskRoute;
    try std.testing.expect((try app.commitModelSelection(.{
        .offer_id = picked.offer_id,
        .offer_revision = picked.offer_revision,
        .controls = .{},
        .scope = .session,
    })) == .committed);
    try std.testing.expectEqualStrings(SIGN_IN_ACCESS, app.api_key);

    try fx.storeMetaskSession(relogged_gateway, ROTATED_ACCESS);
    try failPickOfAnotherOAuthProvider(app);
    try expectRouteKeepsBearer(app, listed_gateway, SIGN_IN_ACCESS, ROTATED_ACCESS);
    try std.testing.expectEqual(@as(usize, 0), listed.requestCount());
    try std.testing.expectEqual(@as(usize, 0), relogged.requestCount());
}

test "L2 #1230 on a Metask sign-in route, a failed pick of another OAuth provider after another process signs in to another gateway keeps the route's own bearer" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    try fx.clearSignInEnv();
    ppaths.setEnv("METASK_SITE_URL", "http://127.0.0.1:1");
    const a = std.testing.allocator;
    var listed = try harness.MockServer.startCassette(&.{GATEWAY_LIST}, 0);
    defer listed.stop();
    const listed_gateway = try gatewayOrigin(listed);
    defer a.free(listed_gateway);
    var relogged = try harness.MockServer.startCassette(&.{GATEWAY_LIST}, 0);
    defer relogged.stop();
    const relogged_gateway = try gatewayOrigin(relogged);
    defer a.free(relogged_gateway);

    const app = try fx.startSignedIn(listed_gateway, SIGN_IN_ACCESS, .{});
    defer app.deinit();
    try std.testing.expectEqualStrings(SIGN_IN_ACCESS, app.api_key);
    try std.testing.expectEqual(@as(usize, 1), listed.requestCount());

    try fx.storeMetaskSession(relogged_gateway, ROTATED_ACCESS);
    try failPickOfAnotherOAuthProvider(app);
    try expectRouteKeepsBearer(app, listed_gateway, SIGN_IN_ACCESS, ROTATED_ACCESS);
    try std.testing.expectEqual(@as(usize, 1), listed.requestCount());
    try std.testing.expectEqual(@as(usize, 0), relogged.requestCount());
}

fn metaskOfferOn(app: *app_mod.App, model: []const u8, protocol: []const u8) !?core.provider_ids.OfferId {
    const host = try app.providerHost();
    for (host.kernel.catalogSnapshot().items()) |offer| {
        if (offer.provider_id.eqlText("metask") and std.mem.eql(u8, offer.request_model_id, model) and std.mem.eql(u8, offer.protocol, protocol)) return offer.offer_id;
    }
    return null;
}

test "L2 startup: a background refresh of the Metask sign-in list keeps the route picked in this session" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    try fx.clearSignInEnv();
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startCassette(&.{ GATEWAY_LIST, GATEWAY_LIST_GREW }, 0);
    defer srv.stop();
    const gateway = try gatewayOrigin(srv);
    defer a.free(gateway);

    const app = try fx.startSignedIn(gateway, SIGN_IN_ACCESS, .{ .models_cache = true });
    defer app.deinit();
    const host = try app.providerHost();
    const messages = (try metaskOfferOn(app, "glm-5.3-flash", "anthropic_messages")) orelse return error.NoMessagesRoute;
    const chat = (try metaskOfferOn(app, "glm-5.3-flash", "openai_chat")) orelse return error.NoChatRoute;
    try std.testing.expect(!messages.eql(chat));
    const picked = host.kernel.catalogSnapshot().find(chat) orelse return error.NoChatRoute;
    const committed = try app.commitModelSelection(.{
        .offer_id = picked.offer_id,
        .offer_revision = picked.offer_revision,
        .controls = .{},
        .scope = .session,
    });
    try std.testing.expect(committed == .committed);
    try std.testing.expect(host.kernel.currentOfferId().?.eql(chat));

    app.metask_session_list.due_ms = core.util_time.nowMs();
    app.adoptModelCatalogRefresh();
    try waitMetaskList(app);
    app.adoptModelCatalogRefresh();
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    try std.testing.expect(try offersMetaskModel(app, "kimi-k3"));
    try std.testing.expect(host.kernel.currentOfferId().?.eql(chat));
}

test "L2 startup: a Metask sign-in list fetch that fails at the start takes the list an earlier start kept, under a rotated token too, and is fetched again at the first idle point" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    try fx.clearSignInEnv();
    const a = std.testing.allocator;
    var srv = try harness.MockServer.startHttpCassette(
        &.{ "{\"error\":\"unavailable\"}", GATEWAY_LIST_GREW, "{\"error\":\"unavailable\"}", GATEWAY_LIST_GREW_AGAIN },
        &.{ "HTTP/1.1 503 Service Unavailable", "HTTP/1.1 200 OK", "HTTP/1.1 503 Service Unavailable", "HTTP/1.1 200 OK" },
    );
    defer srv.stop();
    const gateway = try gatewayOrigin(srv);
    defer a.free(gateway);

    {
        const nothing_kept = try fx.startSignedIn(gateway, SIGN_IN_ACCESS, .{});
        defer nothing_kept.deinit();
        try std.testing.expect(try offersMetaskModel(nothing_kept, "claude-opus-4-6"));
        try std.testing.expect(!try offersMetaskModel(nothing_kept, "kimi-k3"));
        nothing_kept.adoptModelCatalogRefresh();
        try std.testing.expect(nothing_kept.metask_session_list.refresh == null);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    }
    {
        const fetched = try fx.startSignedIn(gateway, SIGN_IN_ACCESS, .{});
        defer fetched.deinit();
        try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
        try std.testing.expect(try offersMetaskModel(fetched, "kimi-k3"));
    }

    const app = try fx.startSignedIn(gateway, ROTATED_ACCESS, .{ .models_cache = true });
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
    try std.testing.expect(hasHeader(srv, 2, "authorization: Bearer " ++ ROTATED_ACCESS));
    try std.testing.expect(try offersMetaskModel(app, "kimi-k3"));
    try std.testing.expect(!try offersMetaskModel(app, "claude-opus-4-6"));
    try std.testing.expectEqual(@as(u32, 16384), app.api_client.resolveMaxTokens());
    try fx.expectNoKeptCopyHolds(SIGN_IN_ACCESS);
    try fx.expectNoKeptCopyHolds(ROTATED_ACCESS);

    app.adoptModelCatalogRefresh();
    try waitMetaskList(app);
    try std.testing.expectEqual(@as(usize, 4), srv.requestCount());
    try std.testing.expect(hasHeader(srv, 3, "authorization: Bearer " ++ ROTATED_ACCESS));
    app.adoptModelCatalogRefresh();
    try std.testing.expect(try offersMetaskModel(app, "glm-6"));
    try std.testing.expect(pickerListsMetaskModel(app, "glm-6"));
    const kept = fx.keptMetaskList(gateway) orelse return error.NotKept;
    defer a.free(kept);
    try std.testing.expectEqualStrings(GATEWAY_LIST_GREW_AGAIN, kept);
}

test "L2 startup: without the models cache, a hung /v1/models endpoint does not block startup for 10s" {
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const a = std.testing.allocator;

    const HangingServer = struct {
        listener: std.Io.net.Server,
        stop: std.atomic.Value(bool) = .init(false),
        accepted: std.atomic.Value(u32) = .init(0),
        thread: std.Thread = undefined,

        fn run(self: *@This()) void {
            var threaded = @import("platform").signal.threadedIo(std.heap.c_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conn = self.listener.accept(io) catch return;
            defer conn.close(io);
            _ = self.accepted.fetchAdd(1, .release);
            while (!self.stop.load(.acquire)) {
                core.util_time.sleepMs(20);
            }
        }
    };

    const loopback: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var hs = HangingServer{ .listener = try loopback.listen(fx.io_rt.io(), .{}) };
    const port = hs.listener.socket.address.getPort();
    hs.thread = try std.Thread.spawn(.{}, HangingServer.run, .{&hs});
    defer {
        hs.stop.store(true, .release);
        if (std.Io.net.IpAddress.connect(&.{ .ip4 = std.Io.net.Ip4Address.loopback(port) }, fx.io_rt.io(), .{ .mode = .stream })) |stream| {
            var s = stream;
            s.close(fx.io_rt.io());
        } else |_| {}
        hs.thread.join();
        hs.listener.deinit(fx.io_rt.io());
    }

    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/messages", .{port});
    defer a.free(url);

    const started_ms = core.util_time.nowMs();
    const app = try fx.start(url, .{ .models_cache = false });
    defer app.deinit();
    const elapsed_ms = core.util_time.nowMs() - started_ms;

    try std.testing.expect(hs.accepted.load(.acquire) >= 1);
    try std.testing.expect(elapsed_ms < 4_500);
    try std.testing.expect(app.api_client.resolveMaxTokens() > 0);
}

test "L2 startup: explicit Metask API-key hanging /v1/models falls back within the 2s probe bound" {
    const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.setup();
    defer fx.deinit();
    try fx.clearSignInEnv();

    const HangingModelsServer = struct {
        listener: std.Io.net.Server,
        stop: std.atomic.Value(bool) = .init(false),
        models_accepted: std.atomic.Value(u32) = .init(0),
        messages_accepted: std.atomic.Value(u32) = .init(0),
        models_accepted_ms: std.atomic.Value(i64) = .init(0),
        messages_accepted_ms: std.atomic.Value(i64) = .init(0),
        thread: std.Thread = undefined,

        fn handleConn(self: *@This(), conn: std.Io.net.Stream) void {
            var c = conn;
            var threaded = @import("platform").signal.threadedIo(std.heap.c_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            defer c.close(io);
            var rbuf: [4096]u8 = undefined;
            var r = c.reader(io, &rbuf);
            const first_line = r.interface.takeDelimiter('\n') catch return orelse return;
            if (std.mem.indexOf(u8, first_line, "/v1/models") != null) {
                _ = self.models_accepted_ms.cmpxchgStrong(0, core.util_time.nowMs(), .acq_rel, .acquire);
                _ = self.models_accepted.fetchAdd(1, .release);
                while (!self.stop.load(.acquire)) core.util_time.sleepMs(20);
                return;
            }
            if (std.mem.indexOf(u8, first_line, "/v1/messages") != null) {
                _ = self.messages_accepted_ms.cmpxchgStrong(0, core.util_time.nowMs(), .acq_rel, .acquire);
                _ = self.messages_accepted.fetchAdd(1, .release);
                const sse =
                    "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[],\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
                    "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
                    "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n";
                var wbuf: [1024]u8 = undefined;
                var w = c.writer(io, &wbuf);
                w.interface.print(
                    "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
                    .{ sse.len, sse },
                ) catch {};
                w.interface.flush() catch {};
            }
        }

        fn run(self: *@This()) void {
            var threaded = @import("platform").signal.threadedIo(std.heap.c_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var workers: [4]?std.Thread = [_]?std.Thread{null} ** 4;
            var worker_count: usize = 0;
            defer for (workers[0..worker_count]) |t| if (t) |th| th.join();
            while (!self.stop.load(.acquire)) {
                const conn = self.listener.accept(io) catch break;
                if (self.stop.load(.acquire)) {
                    var c = conn;
                    c.close(io);
                    break;
                }
                if (worker_count < workers.len) {
                    workers[worker_count] = std.Thread.spawn(.{}, handleConn, .{ self, conn }) catch blk: {
                        var c = conn;
                        c.close(io);
                        break :blk null;
                    };
                    worker_count += 1;
                } else {
                    var c = conn;
                    c.close(io);
                }
            }
        }
    };

    const loopback: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var hs = HangingModelsServer{ .listener = try loopback.listen(fx.io_rt.io(), .{}) };
    const port = hs.listener.socket.address.getPort();
    hs.thread = try std.Thread.spawn(.{}, HangingModelsServer.run, .{&hs});
    defer {
        hs.stop.store(true, .release);
        if (std.Io.net.IpAddress.connect(&.{ .ip4 = std.Io.net.Ip4Address.loopback(port) }, fx.io_rt.io(), .{ .mode = .stream })) |stream| {
            var s = stream;
            s.close(fx.io_rt.io());
        } else |_| {}
        hs.thread.join();
        hs.listener.deinit(fx.io_rt.io());
    }

    const a = std.testing.allocator;
    const arena = fx.arena.allocator();
    const cli = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, std.mem.span(raw_cli), arena);
    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/v1/messages", .{port});
    var env = std.process.Environ.Map.init(arena);
    defer env.deinit();
    try env.put("HOME", fx.home);
    try env.put("METACODES_STATE_DIR", fx.state);
    try env.put("METASK_API_KEY", "test-metask-key");
    try env.put("METASK_GATEWAY_URL", url);
    try env.put("METACODES_KG_AUTOSTART", "0");
    try env.put("METACODES_JEV_URL", "");
    try env.put("PATH", "/usr/bin:/bin");

    const started_ms = core.util_time.nowMs();
    const result = try std.process.run(a, fx.io_rt.io(), .{
        .argv = &.{
            cli,
            "--provider",
            "metask",
            "--model",
            "claude-sonnet-4-5",
            "--base-url",
            url,
            "--permission",
            "bypassPermissions",
            "-p",
            "hi",
        },
        .environ_map = &env,
    });
    const elapsed_ms = core.util_time.nowMs() - started_ms;
    defer a.free(result.stdout);
    defer a.free(result.stderr);

    try std.testing.expectEqual(@as(u32, 1), hs.models_accepted.load(.acquire));
    try std.testing.expect(hs.messages_accepted.load(.acquire) >= 1);
    const models_at = hs.models_accepted_ms.load(.acquire);
    const messages_at = hs.messages_accepted_ms.load(.acquire);
    try std.testing.expect(models_at > 0 and messages_at >= models_at);
    try std.testing.expect(messages_at - models_at < 3_500);
    try std.testing.expect(elapsed_ms < 8_000);
    try std.testing.expect(result.term == .exited and result.term.exited == 0);
}
