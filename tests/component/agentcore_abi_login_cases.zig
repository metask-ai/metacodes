const std = @import("std");
const builtin = @import("builtin");
const ppaths = @import("platform").paths;
const process = @import("platform").process;
const harness = @import("harness");
const abi = @import("agentcore-abi");
const sdk = @import("agentcore-sdk");
const core = @import("metacodes-core");
const wire = sdk.types;
const pfs = @import("platform").fs;

const testing = std.testing;
const MCP_AUTH_MOCK = "tests/_harness/mock_mcp_auth_server.py";

const Env = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !Env {
        const previous = if (std.c.getenv(name)) |raw| try testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: *Env) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            testing.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
    }
};

const cleared = [_][*:0]const u8{
    "METACODES_AUTH_FILE",     "METACODES_OAUTH_DIR",      "METASK_API_KEY",                      "METASK_GATEWAY_URL",
    "METACODES_KEY_CHECK_URL", "METACODE_OAUTH_TOKEN_URL", "METACODE_OAUTH_AUTHORIZE_URL",        "SSH_CONNECTION",
    "SSH_TTY",                 "METASK_SITE_URL",          "METACODES_LOGIN_CALLBACK_TIMEOUT_MS",
};

const Fixture = struct {
    tmp: testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    log_state: core.util_log.TestState,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    env: [cleared.len]Env,
    extra: [4]Env,
    extra_count: usize,
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *Fixture) !void {
        self.tmp = testing.tmpDir(.{});
        self.log_state = core.util_log.snapshotForTest();
        self.root = self.root_buf[0..try self.tmp.dir.realPath(testing.io, &self.root_buf)];
        abi.runtime_settings.resetForTest();
        core.util_state_root.resetForTest();
        self.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        self.extra_count = 0;
        for (cleared, 0..) |name, index| self.env[index] = try Env.set(name, null);
        try self.setEnv("METASK_SITE_URL", "http://127.0.0.1:9");
        const raw_api = abi.metask_agentcore_get_api(wire.ABI_VERSION_V1) orelse return error.MissingApi;
        self.api = try sdk.Api.validate(@ptrCast(@alignCast(raw_api)));
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(self.root);
        var config = std.mem.zeroes(wire.RuntimeConfigV1);
        config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        config.settings = &settings;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        var runtime: ?*wire.RuntimeHandle = null;
        try testing.expectEqual(wire.STATUS_OK, self.api.runtime().create()(&config, null, &runtime, &diagnostic));
        self.runtime = runtime.?;
    }

    fn deinit(self: *Fixture) void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        _ = self.api.runtime().destroy()(self.runtime, &diagnostic);
        self.api.bufferRelease()(&diagnostic);
        var extra = self.extra_count;
        while (extra > 0) {
            extra -= 1;
            self.extra[extra].restore();
        }
        var index = self.env.len;
        while (index > 0) {
            index -= 1;
            self.env[index].restore();
        }
        self.arena_state.deinit();
        abi.runtime_settings.resetForTest();
        core.util_log.restoreForTest(self.log_state);
        core.util_state_root.resetForTest();
        core.util_toolchain.resetLayoutForTest();
        core.util_pricing.installConfigured(&.{});
        core.context_caps.configureStateRoot("");
        core.context_caps.resetForTest();
        self.tmp.cleanup();
    }

    fn arena(self: *Fixture) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn setEnv(self: *Fixture, name: [*:0]const u8, value: []const u8) !void {
        const value_z = try self.arena().dupeZ(u8, value);
        for (cleared) |known| {
            if (std.mem.orderZ(u8, known, name) == .eq) {
                ppaths.setEnv(name, value_z.ptr);
                return;
            }
        }
        self.extra[self.extra_count] = try Env.set(name, value_z.ptr);
        self.extra_count += 1;
    }

    fn take(self: *Fixture, owned: *wire.OwnedBytesV1) ![]const u8 {
        defer self.api.bufferRelease()(owned);
        const bytes = if (owned.ptr) |ptr| ptr[0..@intCast(owned.len)] else "";
        return self.arena().dupe(u8, bytes);
    }

    fn object(self: *Fixture, text: []const u8) !std.json.ObjectMap {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, self.arena(), text, .{});
        if (value != .object) return error.NotAnObject;
        return value.object;
    }

    fn begin(self: *Fixture, request: []const u8) !*wire.LoginHandle {
        var login: ?*wire.LoginHandle = null;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const code = self.api.auth().beginLogin()(self.runtime, sdk.bytesView(request), &login, &diagnostic);
        const message = try self.take(&diagnostic);
        if (code != wire.STATUS_OK) {
            std.debug.print("begin_login refused ({d}): {s}\n", .{ code, message });
            return error.BeginRefused;
        }
        return login.?;
    }

    fn poll(self: *Fixture, login: *wire.LoginHandle) !std.json.ObjectMap {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        try testing.expectEqual(wire.STATUS_OK, self.api.auth().pollLogin()(login, &out, &diagnostic));
        return self.object(try self.take(&out));
    }

    fn settle(self: *Fixture, login: *wire.LoginHandle) !std.json.ObjectMap {
        var spins: usize = 0;
        while (spins < 1_000) : (spins += 1) {
            const state = try self.poll(login);
            if (!std.mem.eql(u8, state.get("state").?.string, "running")) return state;
            core.util_time.sleepMs(10);
        }
        return error.LoginNeverSettled;
    }

    fn submit(self: *Fixture, login: *wire.LoginHandle, input: []const u8) !void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        try testing.expectEqual(wire.STATUS_OK, self.api.auth().submitLoginInput()(login, sdk.bytesView(input), &diagnostic));
    }

    fn complete(self: *Fixture, login: *wire.LoginHandle, request: []const u8) !struct { code: u32, json: []const u8, message: []const u8 } {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const code = self.api.auth().completeLogin()(login, sdk.bytesView(request), &out, &diagnostic);
        const json = try self.take(&out);
        return .{ .code = code, .json = json, .message = try self.take(&diagnostic) };
    }

    fn cancel(self: *Fixture, login: *wire.LoginHandle) !void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        try testing.expectEqual(wire.STATUS_OK, self.api.auth().cancelLogin()(login, &diagnostic));
    }

    fn release(self: *Fixture, login: *wire.LoginHandle) void {
        self.api.auth().releaseLogin()(login);
    }

    fn importToken(self: *Fixture, token: []const u8) !std.json.ObjectMap {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        try testing.expectEqual(wire.STATUS_OK, self.api.auth().importTokenResponse()(self.runtime, sdk.bytesView("{\"provider\":\"metask\"}"), sdk.bytesView(token), &out, &diagnostic));
        return self.object(try self.take(&out));
    }

    fn mcpCall(self: *Fixture, call: wire.JsonRequestFnV1, request: []const u8) !std.json.ObjectMap {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const code = call(self.runtime, sdk.bytesView(request), &out, &diagnostic);
        const message = try self.take(&diagnostic);
        if (code != wire.STATUS_OK) {
            std.debug.print("mcp call refused ({d}): {s}\n", .{ code, message });
            return error.McpCallRefused;
        }
        return self.object(try self.take(&out));
    }

    fn read(self: *Fixture, sub_path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, sub_path, self.arena(), .limited(1 << 20));
    }

    fn tokenJson(self: *Fixture, origin: []const u8, access: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena(),
            \\{{"access_token":"{s}","refresh_token":"mrt-{s}","token_type":"bearer","expires_in":3600,"gateway_url":"{s}","models_url":"{s}/v1/models","scope":"read model:invoke"}}
        , .{ access, access, origin, origin });
    }
};

fn originOf(a: std.mem.Allocator, server: *harness.MockServer) ![]const u8 {
    const url = try server.urlOwned(a);
    return url[0 .. url.len - "/v1/messages".len];
}

fn requestLine(captured: harness.CapturedRequest) []const u8 {
    return captured.raw[0 .. std.mem.indexOf(u8, captured.raw, "\r\n") orelse captured.raw.len];
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("expected to find `{s}` in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

const McpAuthMock = struct {
    child: process.PipeChild,
    port: u16,

    fn start() !McpAuthMock {
        if (std.c.access(MCP_AUTH_MOCK, 1) != 0) return error.McpAuthMockMissing;
        const argv = [_]?[*:0]const u8{ MCP_AUTH_MOCK, null };
        const child = try process.spawnPipes(&argv, true, null);
        var buffer: [16]u8 = undefined;
        var length: usize = 0;
        while (length < buffer.len) {
            var byte: [1]u8 = undefined;
            if (!child.pollReadable(5000)) break;
            if (child.read(&byte) != 1) break;
            if (byte[0] == '\n') break;
            buffer[length] = byte[0];
            length += 1;
        }
        const port = std.fmt.parseInt(u16, buffer[0..length], 10) catch {
            child.closeStdin();
            child.closeStdout();
            child.terminate();
            return error.McpAuthMockDidNotStart;
        };
        return .{ .child = child, .port = port };
    }

    fn stop(self: *McpAuthMock) void {
        self.child.closeStdin();
        self.child.closeStdout();
        self.child.terminate();
    }

    fn log(self: *const McpAuthMock, a: std.mem.Allocator) ![]u8 {
        var client: std.http.Client = .{ .allocator = a, .io = testing.io };
        defer client.deinit();
        const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/log", .{self.port});
        var body: std.Io.Writer.Allocating = .init(a);
        defer body.deinit();
        _ = try client.fetch(.{ .location = .{ .url = url }, .response_writer = &body.writer });
        return body.toOwnedSlice();
    }
};

fn waitMcpLogin(fixture: *Fixture, login: *wire.McpLoginHandle) !std.json.ObjectMap {
    var spins: usize = 0;
    while (spins < 1_500) : (spins += 1) {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer fixture.api.bufferRelease()(&diagnostic);
        try testing.expectEqual(wire.STATUS_OK, fixture.api.mcp().pollLogin()(login, &out, &diagnostic));
        const state = try fixture.object(try fixture.take(&out));
        if (!std.mem.eql(u8, state.get("state").?.string, "running")) return state;
        core.util_time.sleepMs(10);
    }
    return error.McpLoginNeverSettled;
}

test "L2 kernel login ABI: an MCP login whose browser never answers fails at its bound saying so, sends no token request and stores nothing in mcp-oauth" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    const mock_started = core.util_time.nowMs();
    var mock = McpAuthMock.start() catch |err| {
        std.debug.print("the MCP auth mock did not start in {d} ms: {s}\n", .{ core.util_time.nowMs() - mock_started, @errorName(err) });
        return err;
    };
    defer mock.stop();
    try fixture.setEnv("METACODES_LOGIN_CALLBACK_TIMEOUT_MS", "1000");

    const mcp = fixture.api.mcp();
    _ = try fixture.mcpCall(mcp.editConfiguration(), try std.fmt.allocPrint(a,
        \\{{"action":"add","name":"authd","entry":{{"type":"http","url":"http://127.0.0.1:{d}/oauth-mcp"}}}}
    , .{mock.port}));

    var login: ?*wire.McpLoginHandle = null;
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    try testing.expectEqual(wire.STATUS_OK, mcp.beginLogin()(fixture.runtime, sdk.bytesView("{\"name\":\"authd\",\"open_browser\":false}"), &login, &diagnostic));
    _ = try fixture.take(&diagnostic);
    defer mcp.releaseLogin()(login);
    const started = core.util_time.nowMs();
    errdefer std.debug.print("MCP login checked {d} ms after it began\n", .{core.util_time.nowMs() - started});
    const settled = try waitMcpLogin(&fixture, login.?);
    const elapsed = core.util_time.nowMs() - started;
    errdefer std.debug.print("settled after {d} ms: {s}\nmock log:\n{s}\n", .{ elapsed, std.json.Stringify.valueAlloc(a, std.json.Value{ .object = settled }, .{}) catch "?", mock.log(a) catch "?" });

    try testing.expectEqualStrings("failed", settled.get("state").?.string);
    try testing.expectEqualStrings("no answer from the browser in 1 second; nothing was stored", settled.get("failure_text").?.string);
    try testing.expect(elapsed >= 800 and elapsed < 10_000);
    try expectContains(settled.get("transcript").?.string, "http://localhost:");

    var stored: usize = 0;
    if (fixture.tmp.dir.openDir(testing.io, "mcp-oauth", .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(testing.io);
        var entries = dir.iterate();
        while (try entries.next(testing.io)) |_| stored += 1;
    } else |_| {}
    try testing.expectEqual(@as(usize, 0), stored);
    const log = try mock.log(a);
    try testing.expect(std.mem.indexOf(u8, log, "\"/as/token\"") == null);
}

test "L2 kernel login ABI: a Metask sign-in that replaces a session whose revocation is refused completes, stores the new session and reports the replacement as failed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var site = try harness.MockServer.startHttpCassette(&.{"{\"error\":\"server_error\"}"}, &.{"HTTP/1.1 500 Internal Server Error"});
    defer site.stop();
    const origin = try originOf(a, site);
    try fixture.setEnv("METASK_SITE_URL", origin);

    try testing.expectEqualStrings("nothing_replaced", (try fixture.importToken(try fixture.tokenJson(origin, "at-old"))).get("replaced").?.string);
    try testing.expectEqual(@as(usize, 0), site.requestCount());

    const login = try fixture.begin("{\"method\":\"token_response\",\"progress\":false,\"list_models\":false}");
    defer fixture.release(login);
    try fixture.submit(login, try fixture.tokenJson(origin, "at-new"));
    try testing.expectEqualStrings("awaiting_completion", (try fixture.settle(login)).get("state").?.string);
    const done = try fixture.complete(login, "{}");
    try testing.expectEqual(wire.STATUS_OK, done.code);
    const result = try fixture.object(done.json);
    try testing.expectEqualStrings("failed", result.get("replaced").?.string);
    try testing.expectEqualStrings("succeeded", (try fixture.poll(login)).get("state").?.string);

    try testing.expectEqual(@as(usize, 1), site.requestCount());
    try testing.expect(std.mem.startsWith(u8, requestLine(site.requestAt(0).?), "POST /api/oauth/revoke "));
    try expectContains(site.requestAt(0).?.body(), "mrt-at-old");
    const stored = try fixture.read("oauth/metask.json");
    try expectContains(stored, "mrt-at-new");
    try testing.expect(std.mem.indexOf(u8, stored, "mrt-at-old") == null);
}

test "L2 kernel login ABI: a Metask browser sign-in cancelled while a session is stored revokes nothing and leaves the stored session's bytes as they were" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var site = try harness.MockServer.start("{}", 0);
    defer site.stop();
    const origin = try originOf(a, site);
    try fixture.setEnv("METASK_SITE_URL", origin);
    try fixture.setEnv("METACODE_OAUTH_TOKEN_URL", try std.fmt.allocPrint(a, "{s}/api/oauth/token", .{origin}));

    _ = try fixture.importToken(try fixture.tokenJson(origin, "at-kept"));
    const before = try fixture.read("oauth/metask.json");
    try testing.expectEqual(@as(usize, 0), site.requestCount());

    const login = try fixture.begin("{\"method\":\"browser\",\"open_browser\":false,\"port\":0}");
    var spins: usize = 0;
    while (spins < 1_000) : (spins += 1) {
        if (std.mem.indexOf(u8, (try fixture.poll(login)).get("transcript").?.string, "redirect_uri=") != null) break;
        core.util_time.sleepMs(10);
    }
    try fixture.cancel(login);
    try testing.expectEqualStrings("cancelled", (try fixture.settle(login)).get("state").?.string);
    try testing.expect((try fixture.complete(login, "{}")).code != wire.STATUS_OK);
    fixture.release(login);

    try testing.expectEqualStrings(before, try fixture.read("oauth/metask.json"));
    try testing.expectEqual(@as(usize, 0), site.requestCount());
}

const KEPT_MODELS = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5\",\"max_input_tokens\":200000,\"max_tokens\":32000},{\"id\":\"glm-5-air\",\"max_input_tokens\":128000,\"max_tokens\":16000}]}";
const CHOOSE_CONFIG = "{\"global_selection\":{\"target\":{\"kind\":\"auto_route\",\"selector\":\"c-model\"},\"scope\":\"global\"}}";

test "L2 kernel login ABI: a stored Metask sign-in with its list kept lets a model be chosen: auth.json takes it, the session and the stored default stay as they were, nothing is sent" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var site = try harness.MockServer.startCassette(&.{ KEPT_MODELS, KEPT_MODELS, KEPT_MODELS, KEPT_MODELS }, 0);
    defer site.stop();
    const origin = try originOf(a, site);
    try fixture.setEnv("METASK_SITE_URL", origin);

    try storeSessionWithListing(&fixture, origin);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = CHOOSE_CONFIG });
    const session_before = try fixture.read("oauth/metask.json");
    const config_before = try fixture.read("config.json");
    const requests_before = site.requestCount();

    const login = try fixture.begin("{\"method\":\"stored_session\",\"progress\":false}");
    defer fixture.release(login);
    const listed = try fixture.settle(login);
    try testing.expectEqualStrings("awaiting_completion", listed.get("state").?.string);
    try expectContains(listed.get("models_json").?.string, "glm-5-air");

    const done = try fixture.complete(login, "{\"action\":\"choose\",\"model\":\"glm-5\",\"effort\":null}");
    try testing.expectEqual(wire.STATUS_OK, done.code);
    try testing.expectEqualStrings("nothing_replaced", (try fixture.object(done.json)).get("replaced").?.string);

    const auth = try fixture.read("auth.json");
    try testing.expectEqualStrings("glm-5", (try authField(fixture.arena(), auth, "selected_model")).?.string);
    try testing.expectEqualStrings(session_before, try fixture.read("oauth/metask.json"));
    try testing.expectEqualStrings(config_before, try fixture.read("config.json"));
    try testing.expectEqual(requests_before, site.requestCount());
}

test "L2 kernel login ABI: choosing a model the stored sign-in's list does not offer stores nothing" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var site = try harness.MockServer.startCassette(&.{ KEPT_MODELS, KEPT_MODELS, KEPT_MODELS, KEPT_MODELS }, 0);
    defer site.stop();
    const origin = try originOf(a, site);
    try fixture.setEnv("METASK_SITE_URL", origin);
    try storeSessionWithListing(&fixture, origin);
    const requests_before = site.requestCount();

    const login = try fixture.begin("{\"method\":\"stored_session\",\"progress\":false}");
    defer fixture.release(login);
    _ = try fixture.settle(login);
    const refused = try fixture.complete(login, "{\"action\":\"choose\",\"model\":\"not-listed\",\"effort\":null}");
    try testing.expect(refused.code != wire.STATUS_OK);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "auth.json", .{}));
    try testing.expectEqual(requests_before, site.requestCount());
}

fn storeSessionWithListing(fixture: *Fixture, origin: []const u8) !void {
    const login = try fixture.begin("{\"method\":\"token_response\",\"progress\":false}");
    defer fixture.release(login);
    try fixture.submit(login, try fixture.tokenJson(origin, "at-listed"));
    try testing.expectEqualStrings("awaiting_completion", (try fixture.settle(login)).get("state").?.string);
    const done = try fixture.complete(login, "{}");
    try testing.expectEqual(wire.STATUS_OK, done.code);
}

const KEPT_AUTH = "{\"api_key\":\"sk-kept-key\",\"oauth\":{\"access_token\":\"at-stored\",\"refresh_token\":\"rt-stored\",\"token_type\":\"Bearer\",\"expires_at\":4102444800},\"unknown\":true,\"selected_model\":\"old-model\"}";

fn authField(arena: std.mem.Allocator, bytes: []const u8, name: []const u8) !?std.json.Value {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    return value.object.get(name);
}

test "L2 kernel login ABI: choose keeps auth.json's api_key, oauth and other fields and changes only the model and level" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var site = try harness.MockServer.startCassette(&.{ KEPT_MODELS, KEPT_MODELS, KEPT_MODELS, KEPT_MODELS }, 0);
    defer site.stop();
    const origin = try originOf(a, site);
    try fixture.setEnv("METASK_SITE_URL", origin);
    try storeSessionWithListing(&fixture, origin);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "auth.json", .data = KEPT_AUTH });
    const before = site.requestCount();

    const login = try fixture.begin("{\"method\":\"stored_session\",\"progress\":false}");
    defer fixture.release(login);
    _ = try fixture.settle(login);
    const done = try fixture.complete(login, "{\"action\":\"choose\",\"model\":\"glm-5\",\"effort\":null}");
    try testing.expectEqual(wire.STATUS_OK, done.code);

    const auth = try fixture.read("auth.json");
    try testing.expectEqualStrings("glm-5", (try authField(fixture.arena(), auth, "selected_model")).?.string);
    try testing.expect((try authField(fixture.arena(), auth, "reasoning_effort")) == null);
    try testing.expectEqualStrings("sk-kept-key", (try authField(fixture.arena(), auth, "api_key")).?.string);
    try testing.expect((try authField(fixture.arena(), auth, "unknown")).?.bool);
    try testing.expectEqualStrings("rt-stored", (try authField(fixture.arena(), auth, "oauth")).?.object.get("refresh_token").?.string);
    try testing.expectEqual(before, site.requestCount());
}

test "L2 kernel login ABI: a choice whose auth.json write fails leaves the stored file whole" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var site = try harness.MockServer.startCassette(&.{ KEPT_MODELS, KEPT_MODELS, KEPT_MODELS, KEPT_MODELS }, 0);
    defer site.stop();
    const origin = try originOf(a, site);
    try fixture.setEnv("METASK_SITE_URL", origin);
    try storeSessionWithListing(&fixture, origin);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "auth.json", .data = KEPT_AUTH });
    try fixture.tmp.dir.createDirPath(testing.io, "auth.json.tmp");

    const login = try fixture.begin("{\"method\":\"stored_session\",\"progress\":false}");
    defer fixture.release(login);
    _ = try fixture.settle(login);
    const refused = try fixture.complete(login, "{\"action\":\"choose\",\"model\":\"glm-5\",\"effort\":null}");
    try testing.expect(refused.code != wire.STATUS_OK);
    try testing.expectEqualStrings(KEPT_AUTH, try fixture.read("auth.json"));
}

test "L2 kernel login ABI: a fresh sign-in with no model drops auth.json's api_key, oauth and chosen model, and the stored default" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var site = try harness.MockServer.start("{}", 0);
    defer site.stop();
    const origin = try originOf(a, site);
    try fixture.setEnv("METASK_SITE_URL", origin);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "auth.json", .data = KEPT_AUTH });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = CHOOSE_CONFIG });

    const login = try fixture.begin("{\"method\":\"token_response\",\"progress\":false,\"list_models\":false}");
    defer fixture.release(login);
    try fixture.submit(login, try fixture.tokenJson(origin, "at-fresh"));
    try testing.expectEqualStrings("awaiting_completion", (try fixture.settle(login)).get("state").?.string);
    const done = try fixture.complete(login, "{}");
    try testing.expectEqual(wire.STATUS_OK, done.code);

    const auth = try fixture.read("auth.json");
    try testing.expect(((try authField(fixture.arena(), auth, "api_key"))) == null);
    try testing.expect(((try authField(fixture.arena(), auth, "oauth"))) == null);
    try testing.expect(((try authField(fixture.arena(), auth, "selected_model"))) == null);
    try testing.expect(std.mem.indexOf(u8, try fixture.read("config.json"), "global_selection") == null);
}

test "L2 kernel login ABI: a sign-in whose auth.json cannot be read is refused before anything is stored, and the stored session stays as it was" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var site = try harness.MockServer.start("{}", 0);
    defer site.stop();
    const origin = try originOf(a, site);
    try fixture.setEnv("METASK_SITE_URL", origin);
    _ = try fixture.importToken(try fixture.tokenJson(origin, "at-before-unreadable"));
    const session_before = try fixture.read("oauth/metask.json");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "auth.json", .data = "{\"api_key\":\"sk-kept\"}" });
    const auth_z = try std.fmt.allocPrintSentinel(a, "{s}/auth.json", .{fixture.root}, 0);
    _ = pfs.chmod(auth_z.ptr, 0o000);
    defer _ = pfs.chmod(auth_z.ptr, 0o600);

    const login = try fixture.begin("{\"method\":\"token_response\",\"progress\":false,\"list_models\":false}");
    defer fixture.release(login);
    try fixture.submit(login, try fixture.tokenJson(origin, "at-unreadable-new"));
    _ = try fixture.settle(login);
    const done = try fixture.complete(login, "{}");
    try testing.expectEqual(wire.STATUS_CORE_ERROR, done.code);
    try expectContains(done.message, "auth.json");
    try testing.expectEqual(@as(usize, 0), site.requestCount());
    _ = pfs.chmod(auth_z.ptr, 0o600);
    try testing.expectEqualStrings(session_before, try fixture.read("oauth/metask.json"));
}

test "L2 kernel login ABI: a sign-in whose auth.json is a dangling link is refused and the message says the link points to nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var site = try harness.MockServer.start("{}", 0);
    defer site.stop();
    const origin = try originOf(a, site);
    try fixture.setEnv("METASK_SITE_URL", origin);
    _ = try fixture.importToken(try fixture.tokenJson(origin, "at-before-dangling"));
    const session_before = try fixture.read("oauth/metask.json");
    try @import("platform").test_support.symlinkOrSkip(fixture.tmp.dir, testing.io, "missing-auth.json", "auth.json", .{});

    const login = try fixture.begin("{\"method\":\"token_response\",\"progress\":false,\"list_models\":false}");
    defer fixture.release(login);
    try fixture.submit(login, try fixture.tokenJson(origin, "at-dangling-new"));
    _ = try fixture.settle(login);
    const done = try fixture.complete(login, "{}");
    try testing.expectEqual(wire.STATUS_CORE_ERROR, done.code);
    try expectContains(done.message, "does not exist");
    try testing.expectEqual(@as(usize, 0), site.requestCount());
    try testing.expectEqualStrings(session_before, try fixture.read("oauth/metask.json"));
}

test "L2 kernel login ABI: a re-sign-in while a session is stored keeps the chosen model and drops the old api_key" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var site = try harness.MockServer.start("{}", 0);
    defer site.stop();
    const origin = try originOf(a, site);
    try fixture.setEnv("METASK_SITE_URL", origin);
    _ = try fixture.importToken(try fixture.tokenJson(origin, "at-before-reauth"));
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "auth.json", .data = "{\"api_key\":\"sk-old-key\",\"selected_model\":\"glm-5\",\"reasoning_effort\":\"low\"}" });

    const login = try fixture.begin("{\"method\":\"token_response\",\"progress\":false,\"list_models\":false}");
    defer fixture.release(login);
    try fixture.submit(login, try fixture.tokenJson(origin, "at-reauth"));
    _ = try fixture.settle(login);
    const done = try fixture.complete(login, "{}");
    try testing.expectEqual(wire.STATUS_OK, done.code);

    const auth = try fixture.read("auth.json");
    try testing.expect((try authField(fixture.arena(), auth, "api_key")) == null);
    try testing.expectEqualStrings("glm-5", (try authField(fixture.arena(), auth, "selected_model")).?.string);
}

test "L2 kernel login ABI: stored_session fetches and keeps the gateway listing when cache/models is empty" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var site = try harness.MockServer.startCassette(&.{KEPT_MODELS}, 0);
    defer site.stop();
    const origin = try originOf(a, site);
    try fixture.setEnv("METASK_SITE_URL", origin);
    _ = try fixture.importToken(try fixture.tokenJson(origin, "at-uncached"));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "cache/models", .{}));

    const first = try fixture.begin("{\"method\":\"stored_session\",\"progress\":false}");
    defer fixture.release(first);
    const listed = try fixture.settle(first);
    try testing.expectEqualStrings("awaiting_completion", listed.get("state").?.string);
    try expectContains(listed.get("models_json").?.string, "glm-5-air");
    try testing.expectEqual(@as(usize, 1), site.requestCount());
    const req = site.requestAt(0).?;
    try testing.expectEqualStrings("GET /v1/models HTTP/1.1", requestLine(req));
    try expectContains(req.raw, "Bearer at-uncached");

    var cache_dir = try fixture.tmp.dir.openDir(testing.io, "cache/models", .{ .iterate = true });
    defer cache_dir.close(testing.io);
    var it = cache_dir.iterate();
    var cache_files: usize = 0;
    while (try it.next(testing.io)) |entry| {
        if (entry.kind != .file) continue;
        cache_files += 1;
        const cached_bytes = try cache_dir.readFileAlloc(testing.io, entry.name, a, .limited(1 << 20));
        try expectContains(cached_bytes, "glm-5-air");
    }
    try testing.expectEqual(@as(usize, 1), cache_files);

    const done = try fixture.complete(first, "{\"action\":\"choose\",\"model\":\"glm-5\",\"effort\":null}");
    try testing.expectEqual(wire.STATUS_OK, done.code);
    const auth = try fixture.read("auth.json");
    try testing.expectEqualStrings("glm-5", (try authField(a, auth, "selected_model")).?.string);

    const second = try fixture.begin("{\"method\":\"stored_session\",\"progress\":false}");
    defer fixture.release(second);
    const cached = try fixture.settle(second);
    try testing.expectEqualStrings("awaiting_completion", cached.get("state").?.string);
    try expectContains(cached.get("models_json").?.string, "glm-5-air");
    try testing.expectEqual(@as(usize, 1), site.requestCount());
}

test "L2 kernel login ABI: stored_session with no kept listing refuses with the fetch error when the gateway rejects it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var site = try harness.MockServer.startWithStatus("{\"error\":\"unauthorized\"}", 0, "HTTP/1.1 401 Unauthorized");
    defer site.stop();
    const origin = try originOf(a, site);
    try fixture.setEnv("METASK_SITE_URL", origin);
    _ = try fixture.importToken(try fixture.tokenJson(origin, "at-refused"));

    const login = try fixture.begin("{\"method\":\"stored_session\",\"progress\":false}");
    defer fixture.release(login);
    const settled = try fixture.settle(login);
    try testing.expectEqualStrings("failed", settled.get("state").?.string);
    try testing.expectEqualStrings("models", settled.get("failure_step").?.string);
    try testing.expectEqualStrings("Unauthorized", settled.get("failure").?.string);
    try testing.expectEqual(@as(usize, 1), site.requestCount());
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "cache/models", .{}));
}

test "L2 kernel login ABI: stored_session renews an expired session before fetching an uncached listing" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var gateway = try harness.MockServer.startCassette(&.{KEPT_MODELS}, 0);
    defer gateway.stop();
    const gateway_origin = try originOf(a, gateway);
    const refreshed_body = try fixture.tokenJson(gateway_origin, "at-renewed");
    var site = try harness.MockServer.startCassette(&.{refreshed_body}, 0);
    defer site.stop();
    const site_origin = try originOf(a, site);
    try fixture.setEnv("METASK_SITE_URL", site_origin);
    const expired_at = core.util_time.nowUnix() - 360;
    const expired_session = try std.fmt.allocPrint(a,
        \\{{"access_token":"at-expired","refresh_token":"mrt-expired","expires_at":{d},"gateway_url":"{s}","scope":"read model:invoke"}}
    , .{ expired_at, gateway_origin });
    try fixture.tmp.dir.createDirPath(testing.io, "oauth");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "oauth/metask.json", .data = expired_session });

    const login = try fixture.begin("{\"method\":\"stored_session\",\"progress\":false}");
    defer fixture.release(login);
    const listed = try fixture.settle(login);
    try testing.expectEqualStrings("awaiting_completion", listed.get("state").?.string);
    try expectContains(listed.get("models_json").?.string, "glm-5-air");
    try testing.expectEqual(@as(usize, 1), site.requestCount());
    const refresh_req = site.requestAt(0).?;
    try testing.expectEqualStrings("POST /api/oauth/token HTTP/1.1", requestLine(refresh_req));
    try expectContains(refresh_req.body(), "mrt-expired");
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
    const models_req = gateway.requestAt(0).?;
    try testing.expectEqualStrings("GET /v1/models HTTP/1.1", requestLine(models_req));
    try expectContains(models_req.raw, "Bearer at-renewed");
    var cache_dir = try fixture.tmp.dir.openDir(testing.io, "cache/models", .{ .iterate = true });
    defer cache_dir.close(testing.io);
    var it = cache_dir.iterate();
    var cache_files: usize = 0;
    while (try it.next(testing.io)) |entry| {
        if (entry.kind != .file) continue;
        cache_files += 1;
        const cached_bytes = try cache_dir.readFileAlloc(testing.io, entry.name, a, .limited(1 << 20));
        try expectContains(cached_bytes, "glm-5-air");
    }
    try testing.expectEqual(@as(usize, 1), cache_files);
    const stored = try fixture.read("oauth/metask.json");
    try expectContains(stored, "at-renewed");
}

test "L2 kernel login ABI: stored_session with no kept listing returns from begin_login without blocking while the gateway delays" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var gateway = try harness.MockServer.startCassetteDelayedBurst(&.{KEPT_MODELS}, 0, 0, 800);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    try fixture.setEnv("METASK_SITE_URL", origin);
    _ = try fixture.importToken(try fixture.tokenJson(origin, "at-delayed"));

    const started = core.util_time.nowMs();
    const login = try fixture.begin("{\"method\":\"stored_session\",\"progress\":false}");
    defer fixture.release(login);
    try testing.expect(core.util_time.nowMs() - started < 400);
    const initial = try fixture.poll(login);
    try testing.expectEqualStrings("running", initial.get("state").?.string);

    const listed = try fixture.settle(login);
    try testing.expectEqualStrings("awaiting_completion", listed.get("state").?.string);
    try expectContains(listed.get("models_json").?.string, "glm-5-air");
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
}

test "L2 kernel login ABI: stored_session with no kept listing can be cancelled while the fetch is in flight" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena();
    var gateway = try harness.MockServer.startCassetteDelayedBurst(&.{KEPT_MODELS}, 0, 0, 600);
    const origin = try originOf(a, gateway);
    try fixture.setEnv("METASK_SITE_URL", origin);
    _ = try fixture.importToken(try fixture.tokenJson(origin, "at-cancel"));

    const started = core.util_time.nowMs();
    const login = try fixture.begin("{\"method\":\"stored_session\",\"progress\":false}");
    defer fixture.release(login);
    try testing.expect(core.util_time.nowMs() - started < 400);

    var spins: usize = 0;
    while (gateway.requestCount() == 0 and spins < 100) : (spins += 1) {
        core.util_time.sleepMs(10);
    }
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
    try testing.expectEqualStrings("running", (try fixture.poll(login)).get("state").?.string);

    try fixture.cancel(login);
    try testing.expectEqualStrings("cancelled", (try fixture.poll(login)).get("state").?.string);
    gateway.stop();
    core.util_time.sleepMs(100);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "cache/models", .{}));
}
