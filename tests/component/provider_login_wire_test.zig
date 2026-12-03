const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const core = @import("test_core");
const platform = @import("platform");
const ppaths = platform.paths;
const net = platform.net;
const pfs = platform.fs;

const testing = std.testing;
const Slug = core.provider_ids.Slug;
const provider_login = core.api_provider_login;
const key_store = core.provider_api_key_store;
const metask_oauth = core.api_metask_oauth;
const oauth_login = core.api_oauth_login;
const core_auth = core.core_auth;

const RELAY_LISTING =
    \\{"object":"list","data":[{"id":"glm-4.6","max_input_tokens":200000,"max_tokens":128000},{"id":"kimi-k2","name":"Kimi K2","context_length":256000},{"id":"qwen3-coder-plus"}]}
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

const cleared_variables = [_][*:0]const u8{
    "GEMINI_API_KEY",                      "GOOGLE_API_KEY",          "KIMI_CODE_API_KEY",        "KIMI_API_KEY",
    "MOONSHOT_API_KEY",                    "OPENROUTER_API_KEY",      "METASK_API_KEY",           "METASK_GATEWAY_URL",
    "METASK_SITE_URL",                     "METACODES_KEY_CHECK_URL", "METACODES_OPENROUTER_URL", "METACODES_OAUTH_DIR",
    "METACODES_AUTH_FILE",                 "METACODES_CONFIG_FILE",   "METACODE_OAUTH_TOKEN_URL", "METACODE_OAUTH_AUTHORIZE_URL",
    "METACODES_LOGIN_CALLBACK_TIMEOUT_MS", "SSH_CONNECTION",          "SSH_TTY",                  "METACODES_PROVIDER",
};

const Case = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    guards: [cleared_variables.len + 8]EnvGuard,
    guard_count: usize,

    fn init(self: *Case) !void {
        self.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        self.tmp = testing.tmpDir(.{});
        self.guard_count = 0;
        self.root = self.root_buf[0..try self.tmp.dir.realPath(testing.io, &self.root_buf)];
        for (cleared_variables) |name| try self.setEnv(name, null);
        try self.setEnv("HOME", (try self.arena().dupeZ(u8, self.root)).ptr);
        try self.setEnv("METACODES_NO_PROBE", "1");
    }

    fn deinit(self: *Case) void {
        var index = self.guard_count;
        while (index > 0) {
            index -= 1;
            self.guards[index].restore();
        }
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn arena(self: *Case) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn setEnv(self: *Case, name: [*:0]const u8, value: ?[*:0]const u8) !void {
        for (self.guards[0..self.guard_count]) |*guard| {
            if (std.mem.orderZ(u8, guard.name, name) == .eq) {
                if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
                return;
            }
        }
        self.guards[self.guard_count] = try EnvGuard.set(name, value);
        self.guard_count += 1;
    }

    fn setEnvText(self: *Case, name: [*:0]const u8, value: []const u8) !void {
        try self.setEnv(name, (try self.arena().dupeZ(u8, value)).ptr);
    }

    fn exists(self: *Case, sub_path: []const u8) bool {
        self.tmp.dir.access(testing.io, sub_path, .{}) catch return false;
        return true;
    }

    fn read(self: *Case, sub_path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, sub_path, self.arena(), .limited(1 << 20));
    }

    fn write(self: *Case, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| try self.tmp.dir.createDirPath(testing.io, parent);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
    }

    fn expectPrivate(self: *Case, sub_path: []const u8) !void {
        if (builtin.os.tag == .windows) return;
        const path = try std.fs.path.join(self.arena(), &.{ self.root, sub_path });
        const fd = try pfs.openZ(path, .{ .ACCMODE = .RDONLY }, 0);
        defer pfs.close(fd);
        const info = try pfs.fileInfo(fd);
        testing.expectEqual(@as(u32, 0o600), info.mode & 0o777) catch |err| {
            std.debug.print("{s} has mode {o}\n", .{ sub_path, info.mode & 0o777 });
            return err;
        };
    }

    fn expectNotInConfig(self: *Case, secret: []const u8) !void {
        const text = self.read("config.json") catch return;
        try expectAbsent(text, secret);
    }
};

const Transcript = struct {
    mutex: platform.sync.Mutex = .{},
    text: std.ArrayList(u8) = .empty,

    fn deinit(self: *Transcript) void {
        self.text.deinit(testing.allocator);
    }

    fn append(raw: *anyopaque, said: []const u8) void {
        const self: *Transcript = @ptrCast(@alignCast(raw));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.text.appendSlice(testing.allocator, said) catch {};
    }

    fn notify(self: *Transcript) oauth_login.Notify {
        return .{ .ctx = self, .write = append };
    }

    fn authNotify(self: *Transcript) core_auth.Notify {
        return .{ .ctx = self, .write = append };
    }

    fn snapshot(self: *Transcript, a: std.mem.Allocator) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return a.dupe(u8, self.text.items);
    }

    fn waitFor(self: *Transcript, a: std.mem.Allocator, needle: []const u8) ![]u8 {
        var spins: usize = 0;
        while (spins < 500) : (spins += 1) {
            const said = try self.snapshot(a);
            if (std.mem.indexOf(u8, said, needle) != null) return said;
            core.util_time.sleepMs(10);
        }
        std.debug.print("never said `{s}`; said:\n{s}\n", .{ needle, try self.snapshot(a) });
        return error.TranscriptNeverShowed;
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("expected to find `{s}` in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn expectAbsent(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("`{s}` must not appear in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedAbsent;
    }
}

fn originOf(a: std.mem.Allocator, server: *harness.MockServer) ![]const u8 {
    const url = try server.urlOwned(a);
    return url[0 .. url.len - "/v1/messages".len];
}

fn requestLine(captured: harness.CapturedRequest) []const u8 {
    const end = std.mem.indexOf(u8, captured.raw, "\r\n") orelse captured.raw.len;
    return captured.raw[0..end];
}

fn headerValue(captured: harness.CapturedRequest, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, captured.raw, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

fn numberAfter(text: []const u8, marker: []const u8) !u16 {
    const at = std.mem.indexOf(u8, text, marker) orelse return error.MarkerMissing;
    var cursor = at + marker.len;
    var value: u32 = 0;
    while (cursor < text.len and std.ascii.isDigit(text[cursor])) : (cursor += 1) value = value * 10 + (text[cursor] - '0');
    return std.math.cast(u16, value) orelse error.MarkerMissing;
}

fn forwardLine(a: std.mem.Allocator, port: u16) ![]const u8 {
    return std.fmt.allocPrint(a, "Over SSH? Forward the port first: ssh -L {d}:127.0.0.1:{d} <you>@<this machine>\n", .{ port, port });
}

fn deliverCallback(port: u16, path_and_query: []const u8) !void {
    const socket = try net.connectLoopback(port);
    defer net.closeSocket(socket);
    var request_buffer: [1024]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buffer, "GET {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{path_and_query});
    _ = net.send(socket, request);
    var drain: [1024]u8 = undefined;
    while (net.recv(socket, &drain) > 0) {}
}

fn freePort() !u16 {
    const listener = try net.listenLoopback(0, 1);
    defer net.closeSocket(listener.sock);
    return listener.port;
}

fn metaskTokenJson(a: std.mem.Allocator, origin: []const u8, access: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"access_token":"{s}","refresh_token":"mrt-{s}","token_type":"bearer","expires_in":3600,"gateway_url":"{s}","models_url":"{s}/v1/models","scope":"read model:invoke"}}
    , .{ access, access, origin, origin });
}

fn storedMetaskRefresh(case: *Case) ![]const u8 {
    var stored = (try metask_oauth.StoredSession.load(testing.allocator, case.root)) orelse return error.NoSessionStored;
    defer stored.deinit();
    return case.arena().dupe(u8, stored.refresh_token);
}

const Watchdog = struct {
    signal: core.util_abort.AbortSignal = core.util_abort.AbortSignal.init(),
    done: std.atomic.Value(bool) = .init(false),
    limit_ms: u32 = 5_000,

    fn run(self: *Watchdog) void {
        var waited_ms: u32 = 0;
        while (waited_ms < self.limit_ms) : (waited_ms += 10) {
            if (self.done.load(.acquire)) return;
            core.util_time.sleepMs(10);
        }
        self.signal.abort(.user_interrupt);
    }
};

const AccountNameRun = struct {
    site: []const u8,
    wait_ms: u64,
    name: ?[]u8 = null,
    elapsed_ms: i64 = 0,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *AccountNameRun) void {
        const started = core.util_time.nowMs();
        self.name = metask_oauth.accountName(testing.allocator, self.site, "at-userinfo-silent", self.wait_ms);
        self.elapsed_ms = core.util_time.nowMs() - started;
        self.done.store(true, .release);
    }
};

test "L2 kernel login: a Metask sign-in gives up the account name within its bound when userinfo never answers" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var site = try harness.MockServer.startCassette(&.{"{\"name\":\"Ada\"}"}, 0);
    defer site.stop();
    site.gateResponseAt(0);
    defer site.releaseGatedResponse();

    var run = AccountNameRun{ .site = try originOf(case.arena(), site), .wait_ms = 300 };
    var thread = try std.Thread.spawn(.{}, AccountNameRun.run, .{&run});
    var spins: usize = 0;
    while (spins < 300 and !run.done.load(.acquire)) : (spins += 1) core.util_time.sleepMs(10);
    const ended = run.done.load(.acquire);
    if (!ended) site.releaseGatedResponse();
    thread.join();
    defer if (run.name) |name| testing.allocator.free(name);
    if (!ended) return error.AccountNameWaitedPastItsBound;

    try testing.expect(run.name == null);
    try testing.expect(run.elapsed_ms < 2_000);
    try site.waitUntilResponseGated();
    const asked = site.requestAt(0).?;
    try testing.expectEqualStrings("GET /api/oauth/userinfo HTTP/1.1", requestLine(asked));
    try testing.expectEqualStrings("Bearer at-userinfo-silent", headerValue(asked, "authorization") orelse "");
}

const ReplacedRun = struct {
    replaced: *const metask_oauth.Replaced,
    token_json: []const u8,
    site: []const u8,
    wait_ms: u64,
    outcome: ?metask_oauth.ReplacedOutcome = null,
    elapsed_ms: i64 = 0,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *ReplacedRun) void {
        const started = core.util_time.nowMs();
        self.outcome = self.replaced.revoke(self.token_json, self.site, self.wait_ms);
        self.elapsed_ms = core.util_time.nowMs() - started;
        self.done.store(true, .release);
    }
};

fn replaceMetaskSession(case: *Case, site: *harness.MockServer, wait_ms: u64) !ReplacedRun {
    const a = case.arena();
    const origin = try originOf(a, site);
    const metask = Slug.lit("metask");
    try provider_login.importTokenResponse(testing.allocator, case.root, metask, try metaskTokenJson(a, origin, "old"), null, null);
    var replaced = metask_oauth.Replaced.capture(testing.allocator, case.root);
    defer replaced.deinit();
    const new_json = try metaskTokenJson(a, origin, "new");
    try provider_login.importTokenResponse(testing.allocator, case.root, metask, new_json, null, null);

    var run = ReplacedRun{ .replaced = &replaced, .token_json = new_json, .site = origin, .wait_ms = wait_ms };
    var thread = try std.Thread.spawn(.{}, ReplacedRun.run, .{&run});
    var spins: usize = 0;
    while (spins < 500 and !run.done.load(.acquire)) : (spins += 1) core.util_time.sleepMs(10);
    const ended = run.done.load(.acquire);
    if (!ended) site.releaseGatedResponse();
    thread.join();
    if (!ended) return error.RevocationWaitedPastItsBound;
    return run;
}

test "L2 kernel login: replacing a Metask session whose revocation is refused keeps the new sign-in stored and does not call it revoked" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var site = try harness.MockServer.startHttpCassette(&.{"{\"error\":\"server_error\"}"}, &.{"HTTP/1.1 500 Internal Server Error"});
    defer site.stop();

    const run = try replaceMetaskSession(&case, site, 3_000);
    try testing.expectEqual(metask_oauth.ReplacedOutcome.failed, run.outcome.?);
    try testing.expectEqual(@as(usize, 1), site.requestCount());
    const revoke = site.requestAt(0).?;
    try testing.expect(std.mem.startsWith(u8, requestLine(revoke), "POST /api/oauth/revoke "));
    try expectContains(revoke.body(), "mrt-old");
    try expectAbsent(revoke.body(), "mrt-new");
    try testing.expectEqualStrings("mrt-new", try storedMetaskRefresh(&case));

    const note = metask_oauth.replacedNote(run.outcome.?).?;
    try testing.expect(note.warn);
    try expectAbsent(note.text, "Metask revoked");
    try expectContains(note.text, "could not revoke");
}

test "L2 kernel login: replacing a Metask session whose revocation is never answered ends the wait at its bound, keeps the new sign-in and does not call it revoked" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var site = try harness.MockServer.startCassette(&.{"{}"}, 0);
    defer site.stop();
    site.gateResponseAt(0);
    defer site.releaseGatedResponse();

    const run = try replaceMetaskSession(&case, site, 300);
    try testing.expectEqual(metask_oauth.ReplacedOutcome.timed_out, run.outcome.?);
    try testing.expect(run.elapsed_ms < 2_000);
    try site.waitUntilResponseGated();
    try testing.expect(std.mem.startsWith(u8, requestLine(site.requestAt(0).?), "POST /api/oauth/revoke "));
    try testing.expectEqualStrings("mrt-new", try storedMetaskRefresh(&case));

    const note = metask_oauth.replacedNote(run.outcome.?).?;
    try testing.expect(note.warn);
    try expectAbsent(note.text, "Metask revoked");
}

test "L2 kernel login: the Metask session in oauth/metask.json and the choice in auth.json are written private to the user" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    try provider_login.importTokenResponse(testing.allocator, case.root, Slug.lit("metask"), try metaskTokenJson(a, "http://127.0.0.1:9", "private"), null, null);
    try testing.expect(case.exists("oauth/metask.json"));
    try case.expectPrivate("oauth/metask.json");

    var choice: core_auth.StoredCredentials = .{};
    defer choice.deinit(testing.allocator);
    try choice.recordSessionChoice(testing.allocator, "glm-5", .high);
    try core_auth.saveDefault(testing.allocator, case.root, choice);
    try expectContains(try case.read("auth.json"), "glm-5");
    try case.expectPrivate("auth.json");
}

const BrowserRun = struct {
    options: core_auth.BrowserLoginOptions,
    result: ?anyerror![]u8 = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *BrowserRun) void {
        self.result = core_auth.loginWithBrowserTokenJson(testing.allocator, self.options);
        self.done.store(true, .release);
    }

    fn finish(self: *BrowserRun, thread: std.Thread, watchdog: *Watchdog) void {
        thread.join();
        watchdog.done.store(true, .release);
        if (self.result) |outcome| if (outcome) |body| testing.allocator.free(body) else |_| {};
    }
};

fn metaskTokenMock(case: *Case) !*harness.MockServer {
    var token = try harness.MockServer.start("{}", 0);
    errdefer token.stop();
    try case.setEnvText("METACODE_OAUTH_TOKEN_URL", try std.fmt.allocPrint(case.arena(), "{s}/api/oauth/token", .{try originOf(case.arena(), token)}));
    return token;
}

test "L2 kernel login: a Metask authorization page that refuses with the sign-in's state ends the browser wait at once and sends no token request" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var token = try metaskTokenMock(&case);
    defer token.stop();
    var transcript: Transcript = .{};
    defer transcript.deinit();
    var watchdog = Watchdog{};
    const watchdog_thread = try std.Thread.spawn(.{}, Watchdog.run, .{&watchdog});
    defer watchdog_thread.join();

    var run = BrowserRun{ .options = .{
        .open_browser = false,
        .port = 0,
        .force_state = "kernel-state",
        .abort_signal = &watchdog.signal,
        .notify = transcript.authNotify(),
    } };
    const thread = try std.Thread.spawn(.{}, BrowserRun.run, .{&run});
    defer run.finish(thread, &watchdog);
    const said = try transcript.waitFor(a, "state=kernel-state");
    const port = try numberAfter(said, "http://localhost:");

    const sent = core.util_time.nowMs();
    try deliverCallback(port, "/auth/metask/callback?error=access_denied&error_description=The%20user%20said%20no&state=kernel-state");
    var spins: usize = 0;
    while (spins < 300 and !run.done.load(.acquire)) : (spins += 1) core.util_time.sleepMs(10);
    try testing.expect(run.done.load(.acquire));
    try testing.expect(core.util_time.nowMs() - sent < 3_000);
    try testing.expectError(error.OAuthAccessDenied, run.result.?);
    try expectContains(try transcript.snapshot(a), "access_denied");
    try testing.expectEqual(@as(usize, 0), token.requestCount());
    try testing.expect(!case.exists("oauth/metask.json"));
}

test "L2 kernel login: a Metask browser wait with a bound ends at it, sends no token request and stores nothing" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var token = try metaskTokenMock(&case);
    defer token.stop();
    try case.setEnv(core_auth.LOGIN_CALLBACK_TIMEOUT_ENV, "400");
    var transcript: Transcript = .{};
    defer transcript.deinit();
    var watchdog = Watchdog{};
    const watchdog_thread = try std.Thread.spawn(.{}, Watchdog.run, .{&watchdog});
    defer watchdog_thread.join();

    try testing.expectEqual(@as(?u64, 400), core_auth.loginCallbackTimeoutMs());
    const started = core.util_time.nowMs();
    var run = BrowserRun{ .options = .{
        .open_browser = false,
        .port = 0,
        .abort_signal = &watchdog.signal,
        .notify = transcript.authNotify(),
        .timeout_ms = core_auth.loginCallbackTimeoutMs(),
    } };
    const thread = try std.Thread.spawn(.{}, BrowserRun.run, .{&run});
    defer run.finish(thread, &watchdog);
    var spins: usize = 0;
    while (spins < 400 and !run.done.load(.acquire)) : (spins += 1) core.util_time.sleepMs(10);
    try testing.expect(run.done.load(.acquire));
    const elapsed = core.util_time.nowMs() - started;
    try testing.expect(elapsed >= 300 and elapsed < 3_000);
    try testing.expectError(error.CallbackTimedOut, run.result.?);
    try testing.expectEqual(@as(usize, 0), token.requestCount());
    try testing.expect(!case.exists("oauth/metask.json"));
}

test "L2 kernel login: over SSH the Metask browser sign-in names the ssh -L forward for the port it bound" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var token = try metaskTokenMock(&case);
    defer token.stop();
    var watchdog = Watchdog{};
    const watchdog_thread = try std.Thread.spawn(.{}, Watchdog.run, .{&watchdog});
    defer {
        watchdog.done.store(true, .release);
        watchdog_thread.join();
    }

    for ([_]bool{ false, true }) |over_ssh| {
        try case.setEnv("SSH_CONNECTION", if (over_ssh) "192.0.2.10 50022 192.0.2.20 22" else null);
        var transcript: Transcript = .{};
        defer transcript.deinit();
        var run = BrowserRun{ .options = .{
            .open_browser = false,
            .port = 0,
            .abort_signal = &watchdog.signal,
            .notify = transcript.authNotify(),
            .timeout_ms = 300,
        } };
        const thread = try std.Thread.spawn(.{}, BrowserRun.run, .{&run});
        thread.join();
        if (run.result.?) |body| {
            testing.allocator.free(body);
            return error.SignInWithoutABrowser;
        } else |err| try testing.expectEqual(@as(anyerror, error.CallbackTimedOut), err);
        const said = try transcript.snapshot(a);
        const port = try numberAfter(said, "Starting local login server on http://localhost:");
        try testing.expect(port != 0);
        try expectContains(said, try std.fmt.allocPrint(a, "redirect_uri=http%3A%2F%2Flocalhost%3A{d}%2Fauth%2Fmetask%2Fcallback", .{port}));
        if (over_ssh) try expectContains(said, try forwardLine(a, port)) else try expectAbsent(said, "Over SSH?");
    }
    try testing.expectEqual(@as(usize, 0), token.requestCount());
}

const FlowRun = struct {
    flow: provider_login.Flow,
    io: std.Io,
    notify: oauth_login.Notify,
    result: ?anyerror!provider_login.Outcome = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *FlowRun) void {
        self.result = self.flow.run(testing.allocator, self.io, self.notify, null);
        self.done.store(true, .release);
    }

    fn finish(self: *FlowRun, thread: std.Thread, abort: *core.util_abort.AbortSignal) !void {
        var spins: usize = 0;
        while (spins < 500 and !self.done.load(.acquire)) : (spins += 1) core.util_time.sleepMs(10);
        if (!self.done.load(.acquire)) {
            abort.abort(.user_interrupt);
            thread.join();
            return error.FlowDidNotEnd;
        }
        thread.join();
    }
};

test "L2 kernel login: over SSH the ChatGPT-Codex sign-in names the ssh -L forward for the callback port it took" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    try case.setEnv("SSH_CONNECTION", "192.0.2.10 50022 192.0.2.20 22");
    var token = try harness.MockServer.start("{}", 0);
    defer token.stop();
    const port = try freePort();

    var profile = core.provider_registry.chatgpt_codex.PROFILE;
    profile.oauth_token_url = try std.fmt.allocPrint(a, "{s}/oauth/token", .{try originOf(a, token)});
    profile.oauth_authorize_url = "http://127.0.0.1:1/oauth/authorize";
    var abort = core.util_abort.AbortSignal.init();
    const flow = try provider_login.prepareFlow(&profile, .{
        .open_browser = false,
        .state_root = case.root,
        .callback_ports = &.{port},
        .abort_signal = &abort,
    }, null);
    var transcript: Transcript = .{};
    defer transcript.deinit();
    var io_runtime = platform.signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    var run = FlowRun{ .flow = flow, .io = io_runtime.io(), .notify = transcript.notify() };
    var thread = try std.Thread.spawn(.{}, FlowRun.run, .{&run});
    const said = transcript.waitFor(a, "&state=") catch |err| {
        abort.abort(.user_interrupt);
        thread.join();
        return err;
    };
    abort.abort(.user_interrupt);
    try run.finish(thread, &abort);

    try expectContains(said, try std.fmt.allocPrint(a, "Waiting for the login callback on http://localhost:{d}.", .{port}));
    try expectContains(said, try forwardLine(a, port));
    try testing.expectEqual(@as(usize, 0), token.requestCount());
    try testing.expect(!case.exists("oauth/chatgpt-codex.json"));
}

fn relayConfig(a: std.mem.Allocator, base: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"custom_providers":{{"relay":{{"display_name":"House relay","channels":[{{"id":"openai","base_url":"{s}","protocol":"openai_chat"}}],"models":[{{"request_model_id":"glm-4.6"}}]}}}}}}
    , .{base});
}

test "L2 kernel login: a pasted key for a provider of one's own is checked at its own /v1/models with a bearer and stored privately in keys/<id>.json, never in config.json" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var relay = try harness.MockServer.start(RELAY_LISTING, 0);
    defer relay.stop();
    const config_text = try relayConfig(a, try std.fmt.allocPrint(a, "{s}/v1", .{try originOf(a, relay)}));
    try case.write("config.json", config_text);

    const host = try core.provider_host.Host.create(testing.allocator);
    defer host.destroy();
    try host.adoptCustomProviders(try case.read("config.json"));
    const profile = host.registry.find("relay") orelse return error.RelayNotDefined;
    const key = "sk-relay-paste-42";
    const prepared = try provider_login.prepareApiKey(profile, null, profile.default_channel, key, .{ .state_root = case.root });
    var transcript: Transcript = .{};
    defer transcript.deinit();
    var io_runtime = platform.signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    _ = try prepared.run(testing.allocator, io_runtime.io(), transcript.notify(), null);

    try testing.expectEqual(@as(usize, 1), relay.requestCount());
    const check = relay.lastRequest().?;
    try testing.expect(std.mem.startsWith(u8, requestLine(check), "GET /v1/models"));
    try testing.expectEqualStrings("Bearer " ++ key, headerValue(check, "authorization") orelse "");
    try expectContains(try transcript.snapshot(a), "Stored the key for House relay.");

    var stored = (try key_store.load(testing.allocator, case.root, Slug.lit("relay"))).?;
    defer stored.deinit();
    try testing.expectEqualStrings(key, stored.secret);
    try testing.expectEqual(core.provider_credential.CredentialKind.api_key, stored.kind);
    try case.expectPrivate("keys/relay.json");
    try testing.expectEqualStrings(config_text, try case.read("config.json"));
    try case.expectNotInConfig(key);
}

test "L2 kernel login: a custom provider's probed listing carries max_input_tokens and max_tokens into the definition's limits" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var relay = try harness.MockServer.start(RELAY_LISTING, 0);
    defer relay.stop();
    var io_runtime = platform.signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();

    const probed = try core.api_model_probe.probe(a, io_runtime.io(), .{
        .base_url = try std.fmt.allocPrint(a, "{s}/v1", .{try originOf(a, relay)}),
        .wire = .openai_chat,
        .secret = "sk-relay-probe",
    });
    try testing.expectEqualStrings("Bearer sk-relay-probe", headerValue(relay.lastRequest().?, "authorization") orelse "");
    const listed = switch (probed.outcome) {
        .listed => |listing| listing.models,
        else => return error.NotListed,
    };
    try testing.expectEqual(@as(usize, 3), listed.len);
    try testing.expectEqualStrings("glm-4.6", listed[0].id);
    try testing.expectEqual(@as(?u32, 200000), listed[0].context_window);
    try testing.expectEqual(@as(?u32, 128000), listed[0].max_output_tokens);
    try testing.expectEqual(@as(?u32, 256000), listed[1].context_window);

    var models: [2]core.provider_custom.DraftModel = undefined;
    for ([_]usize{ 0, 2 }, 0..) |picked, index| models[index] = .{
        .request_model_id = listed[picked].id,
        .display_name = listed[picked].name,
        .context_window = listed[picked].context_window,
        .max_output_tokens = listed[picked].max_output_tokens,
    };
    const entry = try core.provider_custom.renderDraft(testing.allocator, .{
        .display_name = "House relay",
        .channels = &.{.{ .id = "openai", .base_url = "https://relay.example.com/v1", .wire = .openai_chat }},
        .models = &models,
    });
    defer testing.allocator.free(entry);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, entry, .{});
    const written = parsed.object.get("models").?.array.items;
    try testing.expectEqual(@as(usize, 2), written.len);
    try testing.expectEqualStrings("glm-4.6", written[0].object.get("request_model_id").?.string);
    const limits = written[0].object.get("limits").?.object;
    try testing.expectEqual(@as(i64, 200000), limits.get("context_window").?.integer);
    try testing.expectEqual(@as(i64, 128000), limits.get("max_output_tokens").?.integer);
    try testing.expectEqualStrings("qwen3-coder-plus", written[1].object.get("request_model_id").?.string);
    try testing.expect(written[1].object.get("limits") == null);
}

test "L2 kernel login: the placeholder key none for a server that needs no key is stored as the provider's key and the probe sends it as Bearer none" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var relay = try harness.MockServer.start(RELAY_LISTING, 0);
    defer relay.stop();
    const base = try std.fmt.allocPrint(a, "{s}/v1", .{try originOf(a, relay)});
    try case.write("config.json", try relayConfig(a, base));

    try key_store.save(testing.allocator, case.root, Slug.lit("relay"), .api_key, "none", null, core.util_time.nowUnix());
    var stored = (try key_store.load(testing.allocator, case.root, Slug.lit("relay"))).?;
    defer stored.deinit();
    try testing.expectEqualStrings("none", stored.secret);
    try case.expectPrivate("keys/relay.json");

    const host = try core.provider_host.Host.create(testing.allocator);
    defer host.destroy();
    try host.adoptCustomProviders(try case.read("config.json"));
    const profile = host.registry.find("relay") orelse return error.RelayNotDefined;
    var io_runtime = platform.signal.threadedIo(testing.allocator, .{});
    defer io_runtime.deinit();
    const probed = try core.api_model_probe.probe(a, io_runtime.io(), .{
        .base_url = profile.channels[0].base_url,
        .wire = .openai_chat,
        .secret = stored.secret,
        .auth = profile.auth,
    });
    try testing.expect(probed.outcome == .listed);
    try testing.expectEqual(@as(usize, 1), relay.requestCount());
    try testing.expectEqualStrings("Bearer none", headerValue(relay.lastRequest().?, "authorization") orelse "");
}
