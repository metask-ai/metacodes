//! L2 for the `chatgpt-codex` provider: a ChatGPT plan's Codex quota, reached
//! the way the Codex CLI reaches it (plan appendix B), and the shared OAuth
//! pieces it needs (plan §4, "阶段 4、5 共用的部分").
//!
//! Every endpoint is a local mock: the authorization server, the token
//! endpoint, the revocation endpoint and the Codex backend. Nothing reaches
//! OpenAI. The real profile is used throughout, with only its OpenAI URLs
//! pointed at the mocks (or, through the real CLI, `METACODES_BASE_URL`).
//!
//! In process:
//! - the browser sign-in asks for the Codex client with its extra parameters,
//!   says it is unofficial first, takes the second registered port when the
//!   first is held, and stores the ChatGPT workspace from the ID token next to
//!   the client, without the ID token itself;
//! - with every registered port held it stops and names them, sending nothing
//!   to whatever holds them;
//! - a refusal carrying the right state ends the wait and says why; one with
//!   the wrong state does not;
//! - a start refreshes an expired sign-in with the client it recorded, and
//!   keeps the workspace;
//! - judging a stored default (`login status`, the startup order) counts the
//!   sign-in by being stored, near or past its expiry, and sends nothing;
//! - signing out revokes the refresh token at the endpoint the profile names,
//!   as JSON, then deletes the sign-in;
//! - only this route's requests get the Codex body fields.
//!
//! - a `/model` pick binds the stored sign-in with the Codex request profile,
//!   and the next start resolves the stored default and its sign-in.
//!
//! Through the real CLI (`METACODES_TEST_CLI_BIN`), with `METACODES_BASE_URL`
//! on the mock backend:
//! - `-p` on `--provider chatgpt-codex` signs in with the stored sign-in and
//!   sends the Codex request profile's headers and body;
//! - a used-up plan is not retried and says when it resets; a plan without
//!   Codex is not retried and says so;
//! - without a sign-in, `-p` says how to sign in and offers no key;
//! - with no state root and no key, `-p` gives the provider's credential
//!   help, not a sign-in failure.

const std = @import("std");
const harness = @import("harness");
const core = @import("test_core");
const ppaths = @import("platform").paths;
const net = @import("platform").net;

const testing = std.testing;
const codex = core.provider_registry.chatgpt_codex;
const oauth_login = core.api_oauth_login;
const provider_login = core.api_provider_login;

const ACCOUNT = "acc-workspace-1";
const CLIENT = "app_EMoamEEZ73f0CkXaXp7hrann";

/// A JWT whose payload is `payload`; header and signature are placeholders,
/// as nothing here verifies them.
fn jwt(a: std.mem.Allocator, payload: []const u8) ![]u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(payload.len));
    defer a.free(encoded);
    _ = encoder.encode(encoded, payload);
    return std.fmt.allocPrint(a, "eyJhbGciOiJSUzI1NiJ9.{s}.c2ln", .{encoded});
}

fn accessToken(a: std.mem.Allocator, account: []const u8) ![]u8 {
    const payload = try std.fmt.allocPrint(a, "{{\"https://api.openai.com/auth\":{{\"chatgpt_account_id\":\"{s}\",\"chatgpt_plan_type\":\"plus\"}},\"exp\":4102444800}}", .{account});
    defer a.free(payload);
    return jwt(a, payload);
}

/// What the flow tells the user, collected across threads (as in
/// provider_oauth_login_test.zig): the callback port and the state are only
/// discoverable from the URL the user is asked to open.
const Instructions = struct {
    buffer: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,
    mutex: @import("platform").sync.Mutex = .{},
    url_seen: std.atomic.Value(bool) = .init(false),

    fn write(raw: *anyopaque, text: []const u8) void {
        const self: *Instructions = @ptrCast(@alignCast(raw));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.buffer.appendSlice(self.allocator, text) catch {};
        if (std.mem.indexOf(u8, self.buffer.items, "&state=") != null) self.url_seen.store(true, .release);
    }

    fn notify(self: *Instructions) oauth_login.Notify {
        return .{ .ctx = self, .write = write };
    }

    fn waitForUrl(self: *Instructions) !void {
        var spins: usize = 0;
        while (spins < 500) : (spins += 1) {
            if (self.url_seen.load(.acquire)) return;
            core.util_time.sleepMs(10);
        }
        return error.FlowNeverPublishedInstructions;
    }

    /// A copy of everything said so far.
    fn snapshot(self: *Instructions, a: std.mem.Allocator) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return a.dupe(u8, self.buffer.items);
    }

    fn deinit(self: *Instructions) void {
        self.buffer.deinit(self.allocator);
    }
};

/// Aborts after ten seconds unless told it is done first.
const Watchdog = struct {
    signal: core.util_abort.AbortSignal = core.util_abort.AbortSignal.init(),
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Watchdog) void {
        var waited_ms: u32 = 0;
        while (waited_ms < 10_000) : (waited_ms += 10) {
            if (self.done.load(.acquire)) return;
            core.util_time.sleepMs(10);
        }
        self.signal.abort(.user_interrupt);
    }
};

fn callbackPortIn(text: []const u8) !u16 {
    const marker = "redirect_uri=http%3A%2F%2Flocalhost%3A";
    const at = std.mem.indexOf(u8, text, marker) orelse return error.NoRedirectInInstructions;
    var cursor = at + marker.len;
    var port: u32 = 0;
    while (cursor < text.len and std.ascii.isDigit(text[cursor])) : (cursor += 1) port = port * 10 + (text[cursor] - '0');
    return std.math.cast(u16, port) orelse error.NoRedirectInInstructions;
}

fn stateIn(text: []const u8) ![]const u8 {
    const marker = "&state=";
    const at = std.mem.indexOf(u8, text, marker) orelse return error.NoStateInInstructions;
    const start = at + marker.len;
    var end = start;
    while (end < text.len and text[end] != '&' and text[end] != '\n') : (end += 1) {}
    return text[start..end];
}

/// The redirect the authorization server would send the browser on.
fn deliverCallback(port: u16, query: []const u8) !void {
    const socket = try net.connectLoopback(port);
    defer net.closeSocket(socket);
    var request_buffer: [1024]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buffer, "GET /auth/callback?{s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{query});
    _ = net.send(socket, request);
    var drain: [1024]u8 = undefined;
    while (net.recv(socket, &drain) > 0) {}
}

/// A loopback port nothing listens on right now.
fn freePort() !u16 {
    const listener = try net.listenLoopback(0, 1);
    defer net.closeSocket(listener.sock);
    return listener.port;
}

const FlowRun = struct {
    flow: provider_login.Flow,
    allocator: std.mem.Allocator,
    io: std.Io,
    notify: oauth_login.Notify,
    result: ?anyerror!provider_login.Outcome = null,

    fn run(self: *FlowRun) void {
        self.result = self.flow.run(self.allocator, self.io, self.notify, null);
    }
};

/// A state root of its own, and the variables that would point the store
/// elsewhere cleared for the test.
const Root = struct {
    tmp: testing.TmpDir,
    path_buffer: [std.fs.max_path_bytes]u8 = undefined,
    path: []const u8 = "",
    oauth_dir: ?[:0]u8 = null,

    fn init(self: *Root) !void {
        self.tmp = testing.tmpDir(.{});
        self.path = self.path_buffer[0..try self.tmp.dir.realPath(testing.io, &self.path_buffer)];
        if (std.c.getenv("METACODES_OAUTH_DIR")) |raw| self.oauth_dir = try testing.allocator.dupeZ(u8, std.mem.span(raw));
        ppaths.unsetEnv("METACODES_OAUTH_DIR");
    }

    fn deinit(self: *Root) void {
        if (self.oauth_dir) |saved| {
            ppaths.setEnv("METACODES_OAUTH_DIR", saved.ptr);
            testing.allocator.free(saved);
        }
        self.tmp.cleanup();
    }

    fn read(self: *Root, a: std.mem.Allocator, sub_path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, sub_path, a, .limited(64 * 1024));
    }

    fn exists(self: *Root, sub_path: []const u8) bool {
        self.tmp.dir.access(testing.io, sub_path, .{}) catch return false;
        return true;
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("expected to find `{s}` in:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedResult;
    }
}

fn expectAbsent(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("`{s}` must not appear in:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedResult;
    }
}

test "L2 chatgpt-codex: the browser sign-in asks for the Codex client on a registered port and stores the workspace" {
    const a = testing.allocator;
    var root: Root = .{ .tmp = undefined };
    try root.init();
    defer root.deinit();

    const id_token = try jwt(a, "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"" ++ ACCOUNT ++ "\",\"chatgpt_plan_type\":\"plus\"},\"email\":\"someone@example.com\"}");
    defer a.free(id_token);
    const access = try accessToken(a, ACCOUNT);
    defer a.free(access);
    const token_body = try std.fmt.allocPrint(a, "{{\"access_token\":\"{s}\",\"refresh_token\":\"rt-codex-1\",\"id_token\":\"{s}\",\"token_type\":\"Bearer\",\"expires_in\":864000}}", .{ access, id_token });
    defer a.free(token_body);
    var token_server = try harness.MockServer.start(token_body, 0);
    defer token_server.stop();
    const token_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/oauth/token", .{token_server.port});
    defer a.free(token_url);

    // The first registered port is held by someone else; the second is free.
    const held = try net.listenLoopback(0, 1);
    defer net.closeSocket(held.sock);
    const second = try freePort();

    var profile = codex.PROFILE;
    profile.oauth_token_url = token_url;
    profile.oauth_authorize_url = "http://127.0.0.1:1/oauth/authorize";
    const flow = try provider_login.prepareFlow(&profile, .{
        .open_browser = false,
        .state_root = root.path,
        .callback_ports = &.{ held.port, second },
    }, null);
    try testing.expect(flow == .oauth);
    try testing.expectEqual(provider_login.ClientIdSource.declared, flow.oauth.client_id_source);

    var instructions = Instructions{ .allocator = a };
    defer instructions.deinit();
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var run = FlowRun{ .flow = flow, .allocator = a, .io = io_runtime.io(), .notify = instructions.notify() };
    var thread = try std.Thread.spawn(.{}, FlowRun.run, .{&run});
    instructions.waitForUrl() catch |err| {
        thread.detach();
        return err;
    };
    const said = try instructions.snapshot(a);
    defer a.free(said);

    // Said first, before the URL: the sign-in is unofficial.
    try testing.expect(std.mem.startsWith(u8, said, "ChatGPT (Codex): This sign-in is unofficial and may stop working at any time.\n"));
    // The second registered port, since the first was taken.
    try testing.expectEqual(second, try callbackPortIn(said));
    for ([_][]const u8{
        "http://127.0.0.1:1/oauth/authorize?response_type=code",
        "client_id=" ++ CLIENT,
        "scope=openid%20profile%20email%20offline_access",
        "code_challenge_method=S256",
        "&id_token_add_organizations=true",
        "&codex_cli_simplified_flow=true",
        "&originator=metacodes",
    }) |part| try expectContains(said, part);
    try expectContains(said, try std.fmt.allocPrint(fmtArena(), "Waiting for the login callback on http://localhost:{d}.", .{second}));

    const query = try std.fmt.allocPrint(a, "code=codex-code-1&state={s}", .{try stateIn(said)});
    defer a.free(query);
    try deliverCallback(second, query);
    thread.join();
    const outcome = try (run.result orelse return error.FlowDidNotRun);
    try testing.expectEqualStrings("chatgpt-codex", outcome.provider_id.slice());

    // The grant: the Codex client, the code, the same redirect, PKCE.
    const exchanged = token_server.lastRequest() orelse return error.NoTokenRequest;
    const body = exchanged.body();
    try expectContains(body, "grant_type=authorization_code");
    try expectContains(body, "client_id=" ++ CLIENT);
    try expectContains(body, "code=codex-code-1");
    try expectContains(body, try std.fmt.allocPrint(fmtArena(), "redirect_uri=http%3A%2F%2Flocalhost%3A{d}%2Fauth%2Fcallback", .{second}));
    try expectContains(body, "code_verifier=");
    // Whatever held the first port heard nothing.
    try testing.expect(!net.pollReadable(held.sock, 0));

    // Stored: the tokens, the client the refresh must present, and the
    // workspace from the ID token. Not the ID token, which names the user.
    const stored = try root.read(a, "oauth/chatgpt-codex.json");
    defer a.free(stored);
    try expectContains(stored, "\"account_id\":\"" ++ ACCOUNT ++ "\"");
    try expectContains(stored, "\"client_id\":\"" ++ CLIENT ++ "\"");
    try expectContains(stored, "\"refresh_token\":\"rt-codex-1\"");
    try expectAbsent(stored, "id_token");
    try expectAbsent(stored, "someone@example.com");
}

var fmt_arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

/// Scratch for formatted expectations and mock URLs; released with the
/// process.
fn fmtArena() std.mem.Allocator {
    return fmt_arena_state.allocator();
}

test "L2 chatgpt-codex: with every registered port held the sign-in stops, names them, and sends nothing to their holders" {
    const a = testing.allocator;
    var root: Root = .{ .tmp = undefined };
    try root.init();
    defer root.deinit();
    var token_server = try harness.MockServer.start("{}", 0);
    defer token_server.stop();

    const first = try net.listenLoopback(0, 1);
    defer net.closeSocket(first.sock);
    const second = try net.listenLoopback(0, 1);
    defer net.closeSocket(second.sock);

    // A sign-in that took another port would wait for a browser forever;
    // the watchdog ends that wait, so a regression fails here, not hangs.
    var watchdog = Watchdog{};
    const watchdog_thread = try std.Thread.spawn(.{}, Watchdog.run, .{&watchdog});
    defer {
        watchdog.done.store(true, .release);
        watchdog_thread.join();
    }
    var profile = codex.PROFILE;
    profile.oauth_token_url = try std.fmt.allocPrint(fmtArena(), "http://127.0.0.1:{d}/oauth/token", .{token_server.port});
    const flow = try provider_login.prepareFlow(&profile, .{
        .open_browser = false,
        .state_root = root.path,
        .callback_ports = &.{ first.port, second.port },
        .abort_signal = &watchdog.signal,
    }, null);
    var instructions = Instructions{ .allocator = a };
    defer instructions.deinit();
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    try testing.expectError(error.OAuthCallbackPortsInUse, flow.run(a, io_runtime.io(), instructions.notify(), null));

    const said = try instructions.snapshot(a);
    defer a.free(said);
    try expectContains(said, try std.fmt.allocPrint(fmtArena(), "can only receive its callback on port {d} and {d}, and every one of them is in use.", .{ first.port, second.port }));
    try expectContains(said, "Finish or close it, then try again.");
    // No URL to open, no request, nothing knocked on the holders' doors.
    try expectAbsent(said, "&state=");
    try testing.expectEqual(@as(usize, 0), token_server.requestCount());
    try testing.expect(!net.pollReadable(first.sock, 0));
    try testing.expect(!net.pollReadable(second.sock, 0));
    try testing.expect(!root.exists("oauth/chatgpt-codex.json"));
}

test "L2 chatgpt-codex: a refusal with the right state ends the wait and says why; one with the wrong state does not" {
    const a = testing.allocator;
    var root: Root = .{ .tmp = undefined };
    try root.init();
    defer root.deinit();
    var token_server = try harness.MockServer.start("{}", 0);
    defer token_server.stop();
    const port = try freePort();

    var profile = codex.PROFILE;
    profile.oauth_token_url = try std.fmt.allocPrint(fmtArena(), "http://127.0.0.1:{d}/oauth/token", .{token_server.port});
    const flow = try provider_login.prepareFlow(&profile, .{
        .open_browser = false,
        .state_root = root.path,
        .callback_ports = &.{port},
    }, null);
    var instructions = Instructions{ .allocator = a };
    defer instructions.deinit();
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var run = FlowRun{ .flow = flow, .allocator = a, .io = io_runtime.io(), .notify = instructions.notify() };
    var thread = try std.Thread.spawn(.{}, FlowRun.run, .{&run});
    instructions.waitForUrl() catch |err| {
        thread.detach();
        return err;
    };
    const said = try instructions.snapshot(a);
    defer a.free(said);

    // A stale tab's refusal is not this sign-in's answer.
    try deliverCallback(port, "error=access_denied&error_description=stale&state=not-the-state");
    try testing.expect(run.result == null);
    const refusal = try std.fmt.allocPrint(a, "error=access_denied&error_description=missing_codex_entitlement%3A%20workspace&state={s}", .{try stateIn(said)});
    defer a.free(refusal);
    try deliverCallback(port, refusal);
    thread.join();
    try testing.expectError(error.OAuthAccessDenied, run.result orelse return error.FlowDidNotRun);

    const after = try instructions.snapshot(a);
    defer a.free(after);
    try expectContains(after, "The sign-in was refused: access_denied (missing_codex_entitlement: workspace).");
    try expectAbsent(after, "stale");
    try testing.expectEqual(@as(usize, 0), token_server.requestCount());
    try testing.expect(!root.exists("oauth/chatgpt-codex.json"));
}

// ── the stored sign-in ───────────────────────────────────────────────────────

test "L2 chatgpt-codex: only this route's requests carry the Codex body fields" {
    const a = testing.allocator;
    const messages = [_]core.types_mod.ApiMessage{.{ .role = .user, .content = &.{.{ .text = "hi" }} }};
    const dialect = core.api_dialect.dialectFor(.openai, "gpt-6.1-sol");
    var report = core.json_mod.SerializationReport{};
    defer report.deinit(a);
    const codex_body = try core.api_openai.serializeOpenAIResponsesRequestProfiled(a, "gpt-6.1-sol", &messages, null, null, .{}, dialect, .chatgpt_codex, &report);
    defer a.free(codex_body);
    try expectContains(codex_body, "\"stream\":true,\"store\":false,\"include\":[\"reasoning.encrypted_content\"]");
    // No system prompt, yet `instructions` is there.
    try expectContains(codex_body, "\"instructions\":\"\"");
    try expectAbsent(codex_body, "max_output_tokens");

    // The same model on an ordinary Responses route gets none of it.
    const plain_body = try core.api_openai.serializeOpenAIResponsesRequestProfiled(a, "gpt-6.1-sol", &messages, null, null, .{}, dialect, null, &report);
    defer a.free(plain_body);
    try expectAbsent(plain_body, "\"include\"");
    try expectAbsent(plain_body, "\"instructions\"");
    // And the built-in OpenAI profile's routes name no request profile.
    for (core.provider_registry.openai.PROFILE.channels) |channel| {
        for (channel.routes) |route| try testing.expect(route.request_profile == null);
    }
}

// ── through the real CLI ─────────────────────────────────────────────────────

const cleared = [_][*:0]const u8{
    "METASK_API_KEY",      "OPENAI_API_KEY",     "METACODES_PROVIDER",        "METACODES_MODEL",
    "METACODES_BASE_URL",  "METASK_GATEWAY_URL", "METACODES_CONFIG_FILE",     "METACODES_AUTH_FILE",
    "METACODES_OAUTH_DIR", "METASK_SITE_URL",    "METACODES_OPENAI_PROTOCOL",
};
