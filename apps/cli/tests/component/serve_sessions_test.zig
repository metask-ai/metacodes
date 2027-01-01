//! L2: the multi-session daemon's dynamic session lifecycle over HTTP (#254),
//! driven over real sockets against a real `MultiDaemon` — real Apps (own io
//! runtimes), drivers, journals, the HTTP server and the UDS binding — with a
//! MockServer as the provider.
//!
//!   - create → message → the turn on SSE → listed → destroy: the stream gets
//!     `session_lifecycle.closed` and ends, the session routes are 404 and
//!     `GET /health` drops.
//!   - destroy while a turn generates against a provider that never answers:
//!     bounded, and the driver is joined before the session closes.
//!   - destroy never waits for a lease: SSE and UDS attach end and give their
//!     leases back, and the slot is freed only after the last release
//!     (counters, not a crash: testing.allocator has no page protection, so a
//!     use-after-free test that waits for a crash proves nothing).
//!   - create: caller id, 409 duplicate, 400 malformed, 429 cap, `--sessions 0`.
//!   - `"resume":true` restores the persisted conversation (the provider sees
//!     the earlier turn; the transcript is not written twice);
//!     `/sessions/<id>/resume` is 200 live, 404 otherwise.
//!   - with a token, `/sessions` routes need it; without the daemon they are 404.
//!   - the `--sessions` / `--max-sessions` / `--uds` flag rules.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const app_mod = @import("metacodes-runner").app_root;
const core = @import("test_core");
const pnet = @import("platform").net;
const psync = @import("platform").sync;
const ppaths = @import("platform").paths;
const pfs = @import("platform").fs;

const MultiDaemon = cc.daemon_serve_multi.MultiDaemon;
const SessionId = core.session_id.SessionId;

const TOKEN = "lifecycle-t0ken";
const VERSION = "serve-sessions-test";

fn resetKernelProcess() void {
    @import("agentcore-abi").runtime_settings.resetForTest();
    @import("metacodes-base").util.state_root.resetForTest();
    @import("metacodes-base").util.toolchain.resetLayoutForTest();
    @import("metacodes-internal").core.context_caps.configureStateRoot("");
}

fn stopKernel() void {
    cc.kernel_runtime.stop();
    @import("platform").process.stopSharingSpawnLockForTest();
    resetKernelProcess();
}

fn textSse(comptime text: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

/// One turn that calls `name` with `input_json`, given escaped as it sits
/// inside a JSON string (`{\"k\":\"v\"}`).
fn toolUseSse(comptime id: []const u8, comptime name: []const u8, comptime input_json: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"" ++ id ++ "\",\"name\":\"" ++ name ++ "\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"" ++ input_json ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

/// One AskUserQuestion turn: the driver announces a `ui_request` and blocks on
/// the frontend's answer (the UDS `respond`/`capabilities` tests below).
const ASK_SSE = toolUseSse(
    "tu_ask",
    "AskUserQuestion",
    "{\\\"questions\\\":[{\\\"question\\\":\\\"Favorite color?\\\",\\\"header\\\":\\\"Color\\\",\\\"options\\\":[{\\\"label\\\":\\\"Red\\\",\\\"description\\\":\\\"r\\\"},{\\\"label\\\":\\\"Blue\\\",\\\"description\\\":\\\"b\\\"}],\\\"multiSelect\\\":false}]}",
);

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: [*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try std.testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        ppaths.setEnv(name, value);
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

/// A daemon in a temporary HOME and state root, talking to a MockServer.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    state_root: []const u8,
    guards: [4]EnvGuard,
    provider: *harness.MockServer,
    md: *MultiDaemon,
    uds_path: ?[]const u8,
    token: ?[]const u8,
    /// What `md` was started with, for `restartDaemon`.
    config: core.types_mod.Config,
    daemon_options: cc.daemon_serve_multi.Options,

    const Setup = struct {
        responses: []const []const u8 = &.{textSse("hello from the provider")},
        /// The first provider request gets no response at all (never a head).
        silent_first: bool = false,
        /// Every provider request from this one on gets no response at all.
        silent_from: ?usize = null,
        initial: usize = 0,
        max_sessions: usize = 8,
        token: ?[]const u8 = null,
        uds: bool = false,
        /// `--agent-teams`: sessions offer TeamCreate/SendMessage.
        agent_teams: bool = false,
        /// `--permission`: `default` makes a Write ask the frontend.
        permission: [*:0]const u8 = "bypassPermissions",
        model: [*:0]const u8 = "test-model",
        provider: ?[*:0]const u8 = null,
    };

    /// In place: `self` must be at its final address.
    fn setup(self: *Fixture, options: Setup) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buffer[0..try self.tmp.dir.realPath(std.testing.io, &root_buffer)];
        try self.tmp.dir.createDirPath(std.testing.io, "state");
        self.state_root = try std.fmt.allocPrint(arena, "{s}/state", .{root});

        self.guards[0] = try EnvGuard.set("HOME", (try arena.dupeZ(u8, root)).ptr);
        errdefer self.guards[0].restore();
        self.guards[1] = try EnvGuard.set("METACODES_NO_PROBE", "1");
        errdefer self.guards[1].restore();
        self.guards[2] = try EnvGuard.set("METACODES_KG_AUTOSTART", "0");
        errdefer self.guards[2].restore();
        // Well above every bound below: only the destroy's cancel can end a stalled request in time.
        self.guards[3] = try EnvGuard.set("METACODES_STREAM_IDLE_TIMEOUT_MS", "20000");
        errdefer self.guards[3].restore();

        self.provider = if (options.silent_first)
            try harness.MockServer.startCassetteSilent(options.responses, 0, 0)
        else if (options.silent_from) |first|
            try harness.MockServer.startCassetteSilentFrom(options.responses, first)
        else
            try harness.MockServer.startCassette(options.responses, 0);
        errdefer self.provider.stop();
        const url = try arena.dupeZ(u8, try self.provider.urlOwned(arena));
        var argv_buf: [16][*:0]const u8 = undefined;
        var argv_len: usize = 0;
        const base_argv = [_][*:0]const u8{ "metacodes", "serve", "0", "--base-url", url.ptr, "--model", options.model, "--permission", options.permission };
        @memcpy(argv_buf[0..base_argv.len], &base_argv);
        argv_len = base_argv.len;
        if (options.provider) |prov| {
            argv_buf[argv_len] = "--provider";
            argv_buf[argv_len + 1] = prov;
            argv_len += 2;
        }
        if (options.agent_teams) {
            argv_buf[argv_len] = "--agent-teams";
            argv_len += 1;
        }
        var config = cli_args.parse(argv_buf[0..argv_len], arena);
        try std.testing.expect(config.parse_error == null);
        config.state_root = self.state_root;

        self.uds_path = null;
        if (options.uds) {
            // sun_path holds ~104 bytes: the test's tmp dir path is too long for
            // it. The tmp dir's random name keeps the socket unique.
            self.uds_path = try std.fmt.allocPrint(arena, "/tmp/mc-{s}.sock", .{&self.tmp.sub_path});
        }
        self.token = options.token;
        self.config = config;
        self.daemon_options = .{
            .initial = options.initial,
            .max_sessions = options.max_sessions,
            .surface = .{ .version = VERSION, .token = options.token },
            .uds_path = self.uds_path,
        };
        resetKernelProcess();
        try cc.kernel_runtime.start(.{
            .state_dir = self.state_root,
            .release_layout = false,
            .quiet_stderr = true,
            .builtin_tools = &cc.host_tools.builtin,
            .enable_teams = options.agent_teams,
        });
        errdefer stopKernel();
        self.md = try self.startDaemon();
    }

    fn startDaemon(self: *Fixture) !*MultiDaemon {
        const gpa = std.heap.c_allocator;
        const pool = try app_mod.SessionFactory.takePool(gpa, .{ .config = self.config, .api_key = "test-key" }, null, false);
        return MultiDaemon.start(gpa, pool, self.daemon_options);
    }

    /// Stop the daemon as SIGINT does and start it again on the same state
    /// root and provider: its sessions are gone until restored.
    fn restartDaemon(self: *Fixture) !void {
        self.md.stop();
        // Freed only once the next one runs: if it does not start, `deinit`
        // stops the old one again (a no-op) and frees it.
        const restarted = try self.startDaemon();
        self.md.destroy();
        self.md = restarted;
    }

    fn deinit(self: *Fixture) void {
        self.md.stop();
        self.md.destroy();
        stopKernel();
        self.provider.stop();
        var i = self.guards.len;
        while (i > 0) {
            i -= 1;
            self.guards[i].restore();
        }
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn port(self: *Fixture) u16 {
        return self.md.port();
    }

    /// One HTTP request, read to the end (owned).
    fn call(self: *Fixture, method: []const u8, path: []const u8, body: []const u8) ![]u8 {
        return self.callAs(self.token, method, path, body);
    }

    fn callAs(self: *Fixture, token: ?[]const u8, method: []const u8, path: []const u8, body: []const u8) ![]u8 {
        const a = std.testing.allocator;
        var auth_buffer: [128]u8 = undefined;
        const auth = if (token) |t| try std.fmt.bufPrint(&auth_buffer, "Authorization: Bearer {s}\r\n", .{t}) else "";
        const raw = try std.fmt.allocPrint(a, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{ method, path, auth, body.len, body });
        defer a.free(raw);
        return harness.clientRoundtrip(a, self.port(), raw, null);
    }

    /// `POST /sessions/create` that must answer 201; the new id.
    fn create(self: *Fixture, body: []const u8) !SessionId {
        const response = try self.call("POST", "/sessions/create", body);
        defer std.testing.allocator.free(response);
        try expectStatus(response, "201");
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bodyOf(response), .{});
        defer parsed.deinit();
        return SessionId.fromSlice(parsed.value.object.get("session_id").?.string) orelse error.BadSessionId;
    }

    fn expectHealth(self: *Fixture, sessions: i64) !void {
        const response = try self.callAs(null, "GET", "/health", "");
        defer std.testing.allocator.free(response);
        try expectStatus(response, "200");
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bodyOf(response), .{});
        defer parsed.deinit();
        try std.testing.expectEqual(sessions, parsed.value.object.get("sessions").?.integer);
    }

    /// The status of `method path` (the response is dropped).
    fn status(self: *Fixture, method: []const u8, path: []const u8, body: []const u8) !u16 {
        const response = try self.call(method, path, body);
        defer std.testing.allocator.free(response);
        return statusOf(response);
    }

    fn sessionPath(buffer: []u8, id: SessionId, comptime rest: []const u8) []const u8 {
        return std.fmt.bufPrint(buffer, "/s/{s}" ++ rest, .{id.asSlice()}) catch unreachable;
    }

    fn lifecyclePath(buffer: []u8, id: SessionId, comptime verb: []const u8) []const u8 {
        return std.fmt.bufPrint(buffer, "/sessions/{s}/" ++ verb, .{id.asSlice()}) catch unreachable;
    }

    /// Wait (≤ 5 s) for every lease on a destroyed session to come back, then
    /// reap it, as the daemon's main loop would.
    fn settle(self: *Fixture, id: SessionId) !void {
        const deadline = core.util_time.nowMs() + 5000;
        while ((self.md.leasesOf(id) orelse 0) != 0) {
            if (core.util_time.nowMs() >= deadline) return error.LeaseNeverReturned;
            core.util_time.sleepMs(10);
        }
        self.md.reap();
        if (self.md.leasesOf(id) != null) return error.NotReaped;
    }

    /// Send a prompt to a session; must be accepted.
    fn message(self: *Fixture, id: SessionId, text: []const u8) !void {
        var path_buffer: [64]u8 = undefined;
        var body_buffer: [256]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buffer, "{{\"text\":\"{s}\"}}", .{text});
        const response = try self.call("POST", sessionPath(&path_buffer, id, "/message"), body);
        defer std.testing.allocator.free(response);
        try expectStatus(response, "200");
    }
};

/// A long-lived reader (SSE or UDS attach) on its own thread, reading until
/// the peer closes or 30 s pass.
const Stream = struct {
    conn: pnet.Socket,
    mutex: psync.Mutex = .{},
    bytes: std.ArrayList(u8) = .empty,
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn openSse(fx: *Fixture, id: SessionId) !*Stream {
        const conn = try pnet.connectLoopback(fx.port());
        errdefer pnet.closeSocket(conn);
        var auth_buffer: [128]u8 = undefined;
        const auth = if (fx.token) |t| try std.fmt.bufPrint(&auth_buffer, "Authorization: Bearer {s}\r\n", .{t}) else "";
        var request_buffer: [256]u8 = undefined;
        const request = try std.fmt.bufPrint(&request_buffer, "GET /s/{s}/events HTTP/1.1\r\nHost: 127.0.0.1\r\n{s}\r\n", .{ id.asSlice(), auth });
        try sendAll(conn, request);
        return start(conn);
    }

    fn openAttach(path: []const u8, id: SessionId) !*Stream {
        const conn = try pnet.connectUnix(path);
        errdefer pnet.closeSocket(conn);
        var request_buffer: [128]u8 = undefined;
        try sendAll(conn, try std.fmt.bufPrint(&request_buffer, "{{\"op\":\"attach\",\"session\":\"{s}\",\"since\":0}}\n", .{id.asSlice()}));
        return start(conn);
    }

    fn start(conn: pnet.Socket) !*Stream {
        const self = try std.testing.allocator.create(Stream);
        errdefer std.testing.allocator.destroy(self);
        self.* = .{ .conn = conn };
        pnet.setRecvTimeoutMs(conn, 500);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    fn run(self: *Stream) void {
        const deadline = core.util_time.nowMs() + 30_000;
        var chunk: [4096]u8 = undefined;
        while (core.util_time.nowMs() < deadline) {
            const n = pnet.recv(self.conn, &chunk);
            if (n == 0) break; // the peer closed
            if (n < 0) {
                if (pnet.recvRetriable()) continue;
                break;
            }
            self.mutex.lock();
            defer self.mutex.unlock();
            self.bytes.appendSlice(std.testing.allocator, chunk[0..@intCast(n)]) catch break;
        }
        self.done.store(true, .release);
    }

    fn contains(self: *Stream, needle: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return std.mem.indexOf(u8, self.bytes.items, needle) != null;
    }

    /// Wait (≤ 10 s) for `needle` to arrive.
    fn waitFor(self: *Stream, needle: []const u8) !void {
        const deadline = core.util_time.nowMs() + 10_000;
        while (!self.contains(needle)) {
            if (core.util_time.nowMs() >= deadline) {
                std.debug.print("stream never showed {s}; got:\n{s}\n", .{ needle, self.bytes.items });
                return error.StreamTimeout;
            }
            core.util_time.sleepMs(10);
        }
    }

    /// Wait (≤ 10 s) for the peer to close.
    fn waitClosed(self: *Stream) !void {
        const deadline = core.util_time.nowMs() + 10_000;
        while (!self.done.load(.acquire)) {
            if (core.util_time.nowMs() >= deadline) return error.StreamStillOpen;
            core.util_time.sleepMs(10);
        }
    }

    /// Byte offset of `needle`, or null.
    fn offsetOf(self: *Stream, needle: []const u8) ?usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return std.mem.indexOf(u8, self.bytes.items, needle);
    }

    /// The decimal number right after the first `needle` (e.g. the id in
    /// `"type":"ui_request","id":`). Call after `waitFor(needle)`.
    fn idAfter(self: *Stream, needle: []const u8) !u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const at = std.mem.indexOf(u8, self.bytes.items, needle) orelse return error.NeedleMissing;
        const rest = self.bytes.items[at + needle.len ..];
        var end: usize = 0;
        while (end < rest.len and rest[end] >= '0' and rest[end] <= '9') end += 1;
        if (end == 0) return error.NoDigitsAfterNeedle;
        return std.fmt.parseInt(u64, rest[0..end], 10);
    }

    fn destroy(self: *Stream) void {
        pnet.shutdownSocket(self.conn);
        self.thread.join();
        pnet.closeSocket(self.conn);
        self.bytes.deinit(std.testing.allocator);
        std.testing.allocator.destroy(self);
    }
};

fn sendAll(conn: pnet.Socket, bytes: []const u8) !void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const n = pnet.send(conn, bytes[pos..]);
        if (n <= 0) return error.WriteFailed;
        pos += @intCast(n);
    }
}

/// One NDJSON request on the UDS binding, one response line (owned).
fn udsRequest(path: []const u8, line: []const u8) ![]u8 {
    const conn = try pnet.connectUnix(path);
    defer pnet.closeSocket(conn);
    pnet.setRecvTimeoutMs(conn, 3000);
    try sendAll(conn, line);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(std.testing.allocator);
    var chunk: [4096]u8 = undefined;
    while (std.mem.indexOfScalar(u8, out.items, '\n') == null) {
        const n = pnet.recv(conn, &chunk);
        if (n <= 0) break;
        try out.appendSlice(std.testing.allocator, chunk[0..@intCast(n)]);
    }
    return out.toOwnedSlice(std.testing.allocator);
}

fn statusOf(response: []const u8) u16 {
    if (response.len < 12 or !std.mem.startsWith(u8, response, "HTTP/1.1 ")) return 0;
    return std.fmt.parseInt(u16, response[9..12], 10) catch 0;
}

fn expectStatus(response: []const u8, comptime code: []const u8) !void {
    const expected = comptime std.fmt.parseInt(u16, code, 10) catch unreachable;
    if (statusOf(response) != expected) {
        std.debug.print("expected {d}, got:\n{s}\n", .{ expected, response });
        return error.UnexpectedStatus;
    }
}

fn bodyOf(response: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return "";
    return response[at + 4 ..];
}

fn elapsedSince(start_ms: anytype) u64 {
    return @intCast(core.util_time.nowMs() - start_ms);
}

// ── the round trip ──────────────────────────────────────────────────────────

test "#254 /sessions follows the published SDK model and permission mode just like /state" {
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.{});
    defer fx.deinit();
    const id = try fx.create("");
    const held = fx.md.resolve(id.asSlice()) orelse return error.NotResolvable;
    defer held.release();
    const slot = blk: {
        fx.md.mutex.lock();
        defer fx.md.mutex.unlock();
        break :blk fx.md.table.get(id.bytes) orelse return error.NotResolvable;
    };
    slot.host.stopDriver();
    const abi = &slot.binding.abi;
    try abi.session.setModel("published-model");
    try abi.session.setPermissionMode(@import("agentcore-sdk").types.PERMISSION_ACCEPT_EDITS);
    try abi.publish();

    var path: [96]u8 = undefined;
    for ([_][]const u8{ Fixture.sessionPath(&path, id, "/state"), "/sessions" }) |endpoint| {
        const response = try fx.call("GET", endpoint, "");
        defer a.free(response);
        try expectStatus(response, "200");
        const parsed = try std.json.parseFromSlice(std.json.Value, a, bodyOf(response), .{});
        defer parsed.deinit();
        const root = parsed.value.object;
        const state = if (root.get("sessions")) |list| list.array.items[0].object else root;
        try std.testing.expectEqualStrings("published-model", state.get("model").?.string);
        try std.testing.expectEqualStrings("accept_edits", state.get("permission_mode").?.string);
    }
}

test "#254 create → message → the turn on SSE → listed → destroy ends the stream; routes 404, /health drops, slot reaped" {
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.{});
    defer fx.deinit();

    try fx.expectHealth(0);
    const id = try fx.create("");
    try fx.expectHealth(1);

    const sse = try Stream.openSse(&fx, id);
    defer sse.destroy();
    var needle_buffer: [96]u8 = undefined;
    try sse.waitFor(try std.fmt.bufPrint(&needle_buffer, "\"type\":\"session_lifecycle\",\"data\":{{\"created\":\"{s}\"}}", .{id.asSlice()}));

    try fx.message(id, "hello daemon");
    try sse.waitFor("hello from the provider");
    try sse.waitFor("\"run_done\"");

    // GET /sessions lists it, with what /state reads the same way.
    {
        const response = try fx.call("GET", "/sessions", "");
        defer a.free(response);
        try expectStatus(response, "200");
        const parsed = try std.json.parseFromSlice(std.json.Value, a, bodyOf(response), .{});
        defer parsed.deinit();
        const sessions = parsed.value.object.get("sessions").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), sessions.len);
        const entry = sessions[0].object;
        try std.testing.expectEqualStrings(id.asSlice(), entry.get("session_id").?.string);
        try std.testing.expectEqualStrings("test-model", entry.get("model").?.string);
        try std.testing.expectEqualStrings("bypass_permissions", entry.get("permission_mode").?.string);
        try std.testing.expectEqual(@as(i64, 0), entry.get("pending_request_id").?.integer);
        try std.testing.expect(entry.get("generating").? == .bool);
    }
    // `generating` is live: it settles to false once the run is over.
    {
        const deadline = core.util_time.nowMs() + 5000;
        while (true) {
            const response = try fx.call("GET", "/sessions", "");
            defer a.free(response);
            if (std.mem.indexOf(u8, response, "\"generating\":false") != null) break;
            if (core.util_time.nowMs() >= deadline) return error.GeneratingNeverCleared;
            core.util_time.sleepMs(20);
        }
    }

    var path_buffer: [96]u8 = undefined;
    {
        const response = try fx.call("POST", Fixture.lifecyclePath(&path_buffer, id, "destroy"), "");
        defer a.free(response);
        try expectStatus(response, "200");
        try std.testing.expect(std.mem.indexOf(u8, response, "\"ok\":true") != null);
    }
    try std.testing.expectEqual(@as(usize, 1), fx.md.stats().drivers_joined);

    // The stream sees the run end, then the session close, then the transport's close, and ends.
    try sse.waitClosed();
    const closed = try std.fmt.bufPrint(&needle_buffer, "\"type\":\"session_lifecycle\",\"data\":{{\"closed\":\"{s}\"}}", .{id.asSlice()});
    const at_run_done = sse.offsetOf("\"run_done\"").?;
    const at_closed = sse.offsetOf(closed) orelse return error.NoClosedLifecycle;
    const at_transport_close = sse.offsetOf("event: session_closed") orelse return error.NoSessionClosedEvent;
    try std.testing.expect(at_run_done < at_closed and at_closed < at_transport_close);

    try std.testing.expectEqual(@as(u16, 404), try fx.status("GET", Fixture.sessionPath(&path_buffer, id, "/state"), ""));
    try std.testing.expectEqual(@as(u16, 404), try fx.status("POST", Fixture.sessionPath(&path_buffer, id, "/message"), "{\"text\":\"late\"}"));
    try fx.expectHealth(0);
    try std.testing.expectEqual(@as(u16, 404), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, id, "resume"), ""));
    try std.testing.expectEqual(@as(u16, 404), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, id, "destroy"), ""));
    {
        const response = try fx.call("GET", "/sessions", "");
        defer a.free(response);
        try std.testing.expectEqualStrings("{\"sessions\":[]}", bodyOf(response));
    }

    // The stream's lease came back when it ended: the reaper frees the slot.
    try std.testing.expectEqual(@as(?usize, 0), fx.md.leasesOf(id));
    fx.md.reap();
    const stats = fx.md.stats();
    try std.testing.expectEqual(@as(usize, 1), stats.reaped);
    try std.testing.expectEqual(@as(usize, 0), stats.retired);
    try std.testing.expectEqual(@as(?usize, null), fx.md.leasesOf(id));
}

test "#254 destroy while a turn is generating: bounded, the driver joined, the run ends before the session closes" {
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    // The provider takes the request and never answers: only the destroy's
    // abort + cancel ends it (the stream idle limit is 20 s).
    try fx.setup(.{ .silent_first = true });
    defer fx.deinit();

    const id = try fx.create("");
    const sse = try Stream.openSse(&fx, id);
    defer sse.destroy();
    try fx.message(id, "stall please");

    // In flight: the provider holds the request and the session is generating.
    var path_buffer: [96]u8 = undefined;
    {
        const deadline = core.util_time.nowMs() + 10_000;
        while (true) {
            if (fx.provider.requestCount() >= 1) {
                const response = try fx.call("GET", Fixture.sessionPath(&path_buffer, id, "/state"), "");
                defer a.free(response);
                if (std.mem.indexOf(u8, response, "\"generating\":true") != null) break;
            }
            if (core.util_time.nowMs() >= deadline) return error.NeverGenerating;
            core.util_time.sleepMs(20);
        }
    }

    const started = core.util_time.nowMs();
    {
        // The client gives up after 5 s without a byte: past that the status is moot.
        const response = try fx.call("POST", Fixture.lifecyclePath(&path_buffer, id, "destroy"), "");
        defer a.free(response);
        const took = elapsedSince(started);
        std.debug.print("destroy while a turn is generating took {d} ms\n", .{took});
        if (took >= 5000) return error.DestroyNotBounded;
        try expectStatus(response, "200");
    }
    try std.testing.expectEqual(@as(usize, 1), fx.md.stats().drivers_joined);

    // Joined before the close: the aborted run's run_done precedes the closed lifecycle.
    try sse.waitClosed();
    var needle_buffer: [96]u8 = undefined;
    const closed = try std.fmt.bufPrint(&needle_buffer, "\"type\":\"session_lifecycle\",\"data\":{{\"closed\":\"{s}\"}}", .{id.asSlice()});
    const at_run_done = sse.offsetOf("\"type\":\"run_done\",\"data\":{\"run_id\":1,\"trace_id\":null,\"stop_reason\":\"aborted\"") orelse return error.NoAbortedRunDone;
    const at_closed = sse.offsetOf(closed) orelse return error.NoClosedLifecycle;
    try std.testing.expect(at_run_done < at_closed);
    try fx.expectHealth(0);
}

test "#254 destroy never waits for leases: SSE and UDS attach end and give theirs back; the slot is freed after the last release" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the UDS binding is POSIX-only
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.{ .uds = true });
    defer fx.deinit();

    const id = try fx.create("");
    var needle_buffer: [96]u8 = undefined;
    const created = try std.fmt.bufPrint(&needle_buffer, "\"type\":\"session_lifecycle\",\"data\":{{\"created\":\"{s}\"}}", .{id.asSlice()});

    // Both readers hold a lease from the moment they have read anything.
    const sse = try Stream.openSse(&fx, id);
    defer sse.destroy();
    try sse.waitFor(created);
    const attach = try Stream.openAttach(fx.uds_path.?, id);
    defer attach.destroy();
    try attach.waitFor(created);
    try std.testing.expectEqual(@as(?usize, 2), fx.md.leasesOf(id));

    // The UDS `list` op lists the dynamic table.
    {
        const listed = try udsRequest(fx.uds_path.?, "{\"op\":\"list\"}\n");
        defer a.free(listed);
        try std.testing.expect(std.mem.indexOf(u8, listed, id.asSlice()) != null);
    }

    // A third lease that nobody gives back until the test says so.
    const held = fx.md.resolve(id.asSlice()) orelse return error.NotResolvable;
    try std.testing.expectEqual(@as(?usize, 3), fx.md.leasesOf(id));

    const started = core.util_time.nowMs();
    var path_buffer: [96]u8 = undefined;
    {
        const response = try fx.call("POST", Fixture.lifecyclePath(&path_buffer, id, "destroy"), "");
        defer a.free(response);
        try expectStatus(response, "200");
    }
    try std.testing.expect(elapsedSince(started) < 5000);
    try std.testing.expectEqual(@as(usize, 1), fx.md.stats().retired);
    // Being destroyed: never resolved again, never listed.
    try std.testing.expect(fx.md.resolve(id.asSlice()) == null);
    {
        const listed = try udsRequest(fx.uds_path.?, "{\"op\":\"list\"}\n");
        defer a.free(listed);
        try std.testing.expect(std.mem.indexOf(u8, listed, id.asSlice()) == null);
    }

    // The journal close ends both readers; each sees the closed lifecycle and
    // its transport's close, and gives its lease back.
    const closed = try std.fmt.bufPrint(&needle_buffer, "\"type\":\"session_lifecycle\",\"data\":{{\"closed\":\"{s}\"}}", .{id.asSlice()});
    try sse.waitClosed();
    try attach.waitClosed();
    try std.testing.expect(sse.contains(closed) and sse.contains("event: session_closed"));
    try std.testing.expect(attach.contains(closed) and attach.contains("{\"type\":\"session_closed\"}"));
    try std.testing.expectEqual(@as(?usize, 1), fx.md.leasesOf(id));

    // Not freed while a lease is out, however often the reaper runs.
    fx.md.reap();
    fx.md.reap();
    try std.testing.expectEqual(@as(usize, 0), fx.md.stats().reaped);
    try std.testing.expectEqual(@as(usize, 1), fx.md.stats().retired);
    // The lease still reads the session it was given (nothing was freed under it).
    try std.testing.expect(held.view.journal.isClosed());

    held.release();
    fx.md.reap();
    try std.testing.expectEqual(@as(usize, 1), fx.md.stats().reaped);
    try std.testing.expectEqual(@as(usize, 0), fx.md.stats().retired);
    try std.testing.expectEqual(@as(?usize, null), fx.md.leasesOf(id));
}

const START_BACKGROUND_AGENT = toolUseSse("tu_bg", "Task", "{\\\"description\\\":\\\"slow work\\\",\\\"prompt\\\":\\\"run the slow command\\\",\\\"subagent_type\\\":\\\"general-purpose\\\",\\\"run_in_background\\\":true}");

test "#254 destroy stops the session's background work before it returns: an agent job busy in a shell" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the job runs `sleep`
    // The session's next turn and the job's first turn (in either order) each
    // get `sleep 30`: both are in a shell when the destroy lands.
    const sleep_long = toolUseSse("tu_sleep", "Bash", "{\\\"command\\\":\\\"sleep 30\\\"}");
    var fx: Fixture = undefined;
    try fx.setup(.{ .responses = &.{ START_BACKGROUND_AGENT, sleep_long, sleep_long } });
    defer fx.deinit();
    try expectDestroyStopsBackgroundAgent(&fx);
}

test "#254 destroy stops the session's background work before it returns: an agent job stalled in a provider request" {
    // After turn 1 nothing answers: the session and the job both wait on a
    // silent provider, which only a cancel ends (the idle limit is 20 s).
    var fx: Fixture = undefined;
    try fx.setup(.{ .responses = &.{START_BACKGROUND_AGENT}, .silent_from = 1 });
    defer fx.deinit();
    try expectDestroyStopsBackgroundAgent(&fx);
}

/// Turn 1 of the session starts a background agent job; once the job runs
/// (and the session generates), a destroy must return within 5 s with the
/// job already stopped, as a lease that outlives the destroy reads it.
fn expectDestroyStopsBackgroundAgent(fx: *Fixture) !void {
    const a = std.testing.allocator;
    const id = try fx.create("");
    try fx.message(id, "start the background work");

    // Running: the job is on the session's roster and three requests are out
    // (turn 1, the session's turn 2, the job's turn 1).
    var path_buffer: [96]u8 = undefined;
    {
        const deadline = core.util_time.nowMs() + 15_000;
        while (true) {
            if (fx.provider.requestCount() >= 3) {
                const response = try fx.call("GET", Fixture.sessionPath(&path_buffer, id, "/state"), "");
                defer a.free(response);
                if (std.mem.indexOf(u8, response, "\"state\":\"running\"") != null and
                    std.mem.indexOf(u8, response, "\"generating\":true") != null) break;
            }
            if (core.util_time.nowMs() >= deadline) return error.BackgroundJobNeverRan;
            core.util_time.sleepMs(20);
        }
    }
    core.util_time.sleepMs(300); // both shells are spawned

    // A lease keeps the closed session readable after the destroy.
    const held = fx.md.resolve(id.asSlice()) orelse return error.NotResolvable;
    defer held.release();
    const started = core.util_time.nowMs();
    {
        const response = try fx.call("POST", Fixture.lifecyclePath(&path_buffer, id, "destroy"), "");
        defer a.free(response);
        const took = elapsedSince(started);
        std.debug.print("destroy with a background agent job took {d} ms\n", .{took});
        if (took >= 5000) return error.DestroyNotBounded;
        try expectStatus(response, "200");
    }

    // By the time destroy answered, the job had been stopped and joined.
    const snapshot = try held.view.state_fn(held.view.state_ctx, a);
    defer a.free(snapshot);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, snapshot, .{});
    defer parsed.deinit();
    const agents = parsed.value.object.get("agents").?.array.items;
    try std.testing.expect(agents.len >= 1);
    for (agents) |agent| {
        const state = agent.object.get("state").?.string;
        if (std.mem.eql(u8, state, "running")) {
            std.debug.print("after destroy: {s}\n", .{snapshot});
            return error.BackgroundJobStillRunning;
        }
    }
}

test "#254 a destroyed session keeps its id until it is reaped: 409 while closing, 201 after" {
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.{});
    defer fx.deinit();

    const wanted = "0123456789abcdef0123abcd";
    const id = try fx.create("{\"session_id\":\"" ++ wanted ++ "\"}");
    // A request still using the session keeps it from being reaped.
    const held = fx.md.resolve(wanted) orelse return error.NotResolvable;
    var held_out = true;
    defer if (held_out) held.release();
    var path_buffer: [96]u8 = undefined;
    try std.testing.expectEqual(@as(u16, 200), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, id, "destroy"), ""));
    try std.testing.expectEqual(@as(u16, 404), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, id, "resume"), ""));

    // Its App still owns the session directory: neither a fresh create nor a
    // restore may build a second App on it yet.
    for ([_][]const u8{ "{\"session_id\":\"" ++ wanted ++ "\"}", "{\"session_id\":\"" ++ wanted ++ "\",\"resume\":true}" }) |body| {
        const response = try fx.call("POST", "/sessions/create", body);
        defer a.free(response);
        try expectStatus(response, "409");
        try std.testing.expectEqualStrings("{\"error\":\"session is still closing\"}", bodyOf(response));
    }
    fx.md.reap();
    try std.testing.expectEqual(@as(u16, 409), try fx.status("POST", "/sessions/create", "{\"session_id\":\"" ++ wanted ++ "\"}"));
    // A different id is not affected.
    _ = try fx.create("");

    held.release();
    held_out = false;
    fx.md.reap();
    try std.testing.expectEqual(@as(usize, 1), fx.md.stats().reaped);
    const again = try fx.create("{\"session_id\":\"" ++ wanted ++ "\"}");
    try std.testing.expectEqualStrings(wanted, again.asSlice());
}

test "daemon session pool releases both directory copies on allocation failure" {
    const Case = struct {
        fn build(gpa: std.mem.Allocator) !void {
            const pool = try app_mod.SessionFactory.takePool(gpa, .{
                .config = .{ .state_root = "state", .sessions_root = "history" },
                .api_key = "",
            }, null, false);
            defer pool.release(pool.ctx);
            try std.testing.expect(pool.take_first(pool.ctx) == null);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.build, .{});
}

test "#254 the destroy's provider cancel is serialized with a route switch (App.route_mutex)" {
    var fx: Fixture = undefined;
    try fx.setup(.{});
    defer fx.deinit();
    const id = try fx.create("");
    const held = fx.md.resolve(id.asSlice()) orelse return error.NotResolvable;
    defer held.release();
    const state: *cc.web_session.StateSource = @ptrCast(@alignCast(held.view.state_ctx));
    const binding: *cc.web_session.SessionBinding = @fieldParentPtr("state", state);
    const app: *app_mod.App = @alignCast(@fieldParentPtr("abort", binding.product.abort));

    const Canceller = struct {
        returned: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This(), target: *app_mod.App) void {
            // What app_driver.abortFn does from a destroy thread (nothing is in
            // flight here, so it shuts nothing down).
            target.cancelInFlightRequest(&target.abort);
            self.returned.store(true, .release);
        }
    };
    var canceller: Canceller = .{};
    // A route switch holds the lock while it builds a client and moves the kind.
    app.route_mutex.lock();
    const thread = try std.Thread.spawn(.{}, Canceller.run, .{ &canceller, app });
    core.util_time.sleepMs(200);
    const returned_during_switch = canceller.returned.load(.acquire);
    app.route_mutex.unlock();
    thread.join();
    try std.testing.expect(!returned_during_switch);
    try std.testing.expect(canceller.returned.load(.acquire));
}

test "ABI daemon: rejected final destroy retains the callback owner and id until a later reap succeeds" {
    const sdk = @import("agentcore-sdk");
    const Gate = @import("../helpers/abi_destroy_gate.zig").Gate;
    const a = std.testing.allocator;
    for ([_]u32{ sdk.types.STATUS_BUSY, sdk.types.STATUS_INVALID_STATE }) |refusal| {
        var gate: Gate = undefined;
        defer gate.deinit();
        var fx: Fixture = undefined;
        try fx.setup(.{});
        defer fx.deinit();
        const wanted = "00000000000000aa00000009";
        const id = try fx.create("{\"session_id\":\"" ++ wanted ++ "\"}");
        const held = fx.md.resolve(id.asSlice()) orelse return error.NotResolvable;
        var held_out = true;
        defer if (held_out) held.release();
        const view = held.view;
        const state: *cc.web_session.StateSource = @ptrCast(@alignCast(view.state_ctx));
        const session = state.abi.session;
        gate.install(session.api, refusal);
        defer gate.status = sdk.types.STATUS_OK;
        session.api = try gate.api();
        var path_buffer: [96]u8 = undefined;
        const destroyed = try fx.call("POST", Fixture.lifecyclePath(&path_buffer, id, "destroy"), "");
        defer a.free(destroyed);
        try expectStatus(destroyed, "200");
        held.release();
        held_out = false;
        fx.md.reap();
        try std.testing.expectEqual(@as(usize, 0), fx.md.stats().reaped);
        try std.testing.expectEqual(@as(usize, 1), fx.md.stats().retired);
        const snapshot = try view.state_fn(view.state_ctx, a);
        defer a.free(snapshot);
        try std.testing.expect(std.mem.indexOf(u8, snapshot, wanted) != null);
        try std.testing.expect(view.journal.isClosed());
        const duplicate = try fx.call("POST", "/sessions/create", "{\"session_id\":\"" ++ wanted ++ "\"}");
        defer a.free(duplicate);
        try expectStatus(duplicate, "409");
        gate.status = sdk.types.STATUS_OK;
        fx.md.reap();
        try std.testing.expectEqual(@as(usize, 1), fx.md.stats().reaped);
        try std.testing.expectEqual(@as(usize, 0), fx.md.stats().retired);
    }
}

test "ABI daemon: a create waiting behind a rejected destroy cannot reuse its id" {
    const sdk = @import("agentcore-sdk");
    const Gate = @import("../helpers/abi_destroy_gate.zig").Gate;
    var gate: Gate = undefined;
    defer gate.deinit();
    var fx: Fixture = undefined;
    try fx.setup(.{});
    defer fx.deinit();
    const wanted = "00000000000000aa00000011";
    const body = "{\"session_id\":\"" ++ wanted ++ "\"}";
    const id = try fx.create(body);
    const held = fx.md.resolve(id.asSlice()) orelse return error.NotResolvable;
    const state: *cc.web_session.StateSource = @ptrCast(@alignCast(held.view.state_ctx));
    const session = state.abi.session;
    gate.install(session.api, sdk.types.STATUS_BUSY);
    defer gate.status = sdk.types.STATUS_OK;
    session.api = try gate.api();
    held.release();
    var path_buffer: [96]u8 = undefined;
    try std.testing.expectEqual(@as(u16, 200), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, id, "destroy"), ""));
    const Attempt = struct {
        entered: std.atomic.Value(bool) = .init(false),
        resume_destroy: std.atomic.Value(bool) = .init(false),
        result: anyerror!u16 = error.NotReturned,

        fn pause(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.entered.store(true, .release);
            while (!self.resume_destroy.load(.acquire)) core.util_time.sleepMs(1);
        }

        fn create(self: *@This(), fixture: *Fixture, request: []const u8) void {
            self.result = fixture.status("POST", "/sessions/create", request);
        }
    };
    var attempt: Attempt = .{};
    gate.destroy_context = &attempt;
    gate.before_destroy = Attempt.pause;
    defer gate.before_destroy = null;
    const reaper = try std.Thread.spawn(.{}, MultiDaemon.reap, .{fx.md});
    defer {
        attempt.resume_destroy.store(true, .release);
        reaper.join();
    }
    const deadline = core.util_time.nowMs() + 5000;
    while (!attempt.entered.load(.acquire)) {
        if (core.util_time.nowMs() >= deadline) return error.DestroyNeverEntered;
        core.util_time.sleepMs(1);
    }
    const creator = try std.Thread.spawn(.{}, Attempt.create, .{ &attempt, &fx, body });
    var creator_joined = false;
    defer {
        attempt.resume_destroy.store(true, .release);
        if (!creator_joined) creator.join();
    }
    var reserved = false;
    while (!reserved and core.util_time.nowMs() < deadline) {
        fx.md.mutex.lock();
        reserved = fx.md.reserved.contains(id.bytes);
        fx.md.mutex.unlock();
        if (!reserved) core.util_time.sleepMs(1);
    }
    attempt.resume_destroy.store(true, .release);
    try std.testing.expect(reserved);
    creator.join();
    creator_joined = true;
    try std.testing.expectEqual(@as(u16, 409), try attempt.result);
}

test "ABI daemon: refused background stop is retried before closing a leased session" {
    const sdk = @import("agentcore-sdk");
    const Gate = @import("../helpers/abi_destroy_gate.zig").Gate;
    const a = std.testing.allocator;
    var gate: Gate = undefined;
    defer gate.deinit();
    var fx: Fixture = undefined;
    try fx.setup(.{});
    defer fx.deinit();
    const id = try fx.create("");
    const held = fx.md.resolve(id.asSlice()) orelse return error.NotResolvable;
    var held_out = true;
    defer if (held_out) held.release();
    const state: *cc.web_session.StateSource = @ptrCast(@alignCast(held.view.state_ctx));
    const session = state.abi.session;
    gate.install(session.api, sdk.types.STATUS_OK);
    gate.stop_status = sdk.types.STATUS_BUSY;
    defer gate.stop_status = null;
    session.api = try gate.api();
    var path_buffer: [96]u8 = undefined;
    const response = try fx.call("POST", Fixture.lifecyclePath(&path_buffer, id, "destroy"), "");
    defer a.free(response);
    try expectStatus(response, "500");
    try std.testing.expect(!held.view.journal.isClosed());
    fx.md.reap();
    try std.testing.expectEqual(@as(usize, 0), fx.md.stats().drivers_joined);
    try std.testing.expect(!held.view.journal.isClosed());
    const snapshot = try held.view.state_fn(held.view.state_ctx, a);
    defer a.free(snapshot);
    try std.testing.expect(std.mem.indexOf(u8, snapshot, id.asSlice()) != null);
    gate.stop_status = null;
    fx.md.reap();
    try std.testing.expectEqual(@as(usize, 1), fx.md.stats().drivers_joined);
    try std.testing.expect(held.view.journal.isClosed());
    try std.testing.expectEqual(@as(usize, 0), fx.md.stats().reaped);
    held.release();
    held_out = false;
    fx.md.reap();
    try std.testing.expectEqual(@as(usize, 1), fx.md.stats().reaped);
    try std.testing.expectEqual(@as(usize, 0), fx.md.stats().retired);
}

// ── create ──────────────────────────────────────────────────────────────────

test "#254 create: caller id, 409 live duplicate, 400 malformed, 429 at the cap (live sessions only), 404 unknown routes" {
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.{ .max_sessions = 2 });
    defer fx.deinit();

    const wanted = "0123456789abcdef01234567";
    const id = try fx.create("{\"session_id\":\"" ++ wanted ++ "\"}");
    try std.testing.expectEqualStrings(wanted, id.asSlice());
    try std.testing.expectEqual(@as(u16, 409), try fx.status("POST", "/sessions/create", "{\"session_id\":\"" ++ wanted ++ "\"}"));

    // Malformed requests are refused before anything is built.
    const bad_bodies = [_][]const u8{
        "{\"session_id\":\"too-short\"}",
        "{\"session_id\":\"0123456789ABCDEF01234567\"}", // upper case
        "{\"session_id\":\"../../../../../../../etc\"}",
        "{\"session_id\":42}",
        "{\"resume\":true}", // resume needs an id
        "{\"resume\":\"yes\",\"session_id\":\"" ++ wanted ++ "\"}",
        "not json",
        "[1,2]",
    };
    for (bad_bodies) |body| {
        const code = try fx.status("POST", "/sessions/create", body);
        if (code != 400) {
            std.debug.print("body {s} → {d}\n", .{ body, code });
            return error.ExpectedBadRequest;
        }
    }
    try fx.expectHealth(1);

    // The cap: 2 live sessions.
    const second = try fx.create("{}");
    {
        const response = try fx.call("POST", "/sessions/create", "");
        defer a.free(response);
        try expectStatus(response, "429");
        try std.testing.expectEqualStrings("{\"error\":\"session limit reached\",\"max_sessions\":2}", bodyOf(response));
    }
    // A destroyed session no longer counts.
    var path_buffer: [96]u8 = undefined;
    try std.testing.expectEqual(@as(u16, 200), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, second, "destroy"), ""));
    _ = try fx.create("");
    try fx.expectHealth(2);

    // Anything else under /sessions, and a wrong method, is 404.
    try std.testing.expectEqual(@as(u16, 404), try fx.status("GET", "/sessions/create", ""));
    try std.testing.expectEqual(@as(u16, 404), try fx.status("POST", "/sessions", ""));
    try std.testing.expectEqual(@as(u16, 404), try fx.status("POST", "/sessions/" ++ wanted ++ "/reboot", ""));
    try std.testing.expectEqual(@as(u16, 404), try fx.status("GET", "/sessions/" ++ wanted ++ "/destroy", ""));
    try std.testing.expectEqual(@as(u16, 404), try fx.status("POST", "/sessions/not-an-id/destroy", ""));
    try fx.expectHealth(2);
}

test "#254 --sessions 0 starts empty and accepts a create; startup sessions are ordinary sessions" {
    const a = std.testing.allocator;
    {
        var fx: Fixture = undefined;
        try fx.setup(.{ .initial = 0 });
        defer fx.deinit();
        try fx.expectHealth(0);
        const listed = try fx.call("GET", "/sessions", "");
        defer a.free(listed);
        try std.testing.expectEqualStrings("{\"sessions\":[]}", bodyOf(listed));
        const page = try fx.call("GET", "/", "");
        defer a.free(page);
        try std.testing.expect(std.mem.indexOf(u8, page, "POST /sessions/create") != null);
        try std.testing.expect(std.mem.indexOf(u8, page, "--web") == null);
        try std.testing.expect(std.mem.indexOf(u8, page, "<script") == null);

        const id = try fx.create("");
        try fx.expectHealth(1);
        const sse = try Stream.openSse(&fx, id);
        defer sse.destroy();
        try fx.message(id, "first");
        try sse.waitFor("hello from the provider");
    }
    {
        var fx: Fixture = undefined;
        try fx.setup(.{ .initial = 2, .max_sessions = 2 });
        defer fx.deinit();
        try fx.expectHealth(2);
        const listed = try fx.call("GET", "/sessions", "");
        defer a.free(listed);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, bodyOf(listed), .{});
        defer parsed.deinit();
        const sessions = parsed.value.object.get("sessions").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), sessions.len);
        // A startup session is destroyed like any other, and frees its place under the cap.
        const first = SessionId.fromSlice(sessions[0].object.get("session_id").?.string).?;
        try std.testing.expectEqual(@as(u16, 429), try fx.status("POST", "/sessions/create", ""));
        var path_buffer: [96]u8 = undefined;
        try std.testing.expectEqual(@as(u16, 200), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, first, "destroy"), ""));
        _ = try fx.create("");
    }
}

// ── resume ──────────────────────────────────────────────────────────────────

test "#254 create {resume:true} restores the persisted conversation; /sessions/<id>/resume is 200 live, 404 otherwise" {
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.{ .responses = &.{ textSse("first answer"), textSse("second answer") } });
    defer fx.deinit();

    const wanted = "00000000000000aa00000001";
    // Nothing persisted yet: a restore has nothing to load.
    try std.testing.expectEqual(@as(u16, 404), try fx.status("POST", "/sessions/create", "{\"session_id\":\"" ++ wanted ++ "\",\"resume\":true}"));
    try fx.expectHealth(0);

    const id = try fx.create("{\"session_id\":\"" ++ wanted ++ "\"}");
    var path_buffer: [96]u8 = undefined;
    try std.testing.expectEqual(@as(u16, 200), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, id, "resume"), ""));
    {
        const sse = try Stream.openSse(&fx, id);
        defer sse.destroy();
        try fx.message(id, "remember the word PELICAN");
        try sse.waitFor("\"run_done\"");
    }
    try std.testing.expectEqual(@as(u16, 200), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, id, "destroy"), ""));
    try std.testing.expectEqual(@as(u16, 404), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, id, "resume"), ""));
    // The id comes back once the closed session is reaped (the daemon's main loop does this).
    try fx.settle(id);

    // A fresh create would overwrite the persisted conversation: refused.
    {
        const response = try fx.call("POST", "/sessions/create", "{\"session_id\":\"" ++ wanted ++ "\"}");
        defer a.free(response);
        try expectStatus(response, "409");
        try std.testing.expect(std.mem.indexOf(u8, response, "a transcript is persisted") != null);
    }

    // Restore: the two persisted messages come back.
    {
        const response = try fx.call("POST", "/sessions/create", "{\"session_id\":\"" ++ wanted ++ "\",\"resume\":true}");
        defer a.free(response);
        try expectStatus(response, "201");
        try std.testing.expectEqualStrings("{\"session_id\":\"" ++ wanted ++ "\",\"messages\":2}", bodyOf(response));
    }
    try std.testing.expectEqual(@as(u16, 200), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, id, "resume"), ""));
    // Live again: a second restore is a live duplicate.
    try std.testing.expectEqual(@as(u16, 409), try fx.status("POST", "/sessions/create", "{\"session_id\":\"" ++ wanted ++ "\",\"resume\":true}"));
    {
        const sse = try Stream.openSse(&fx, id);
        defer sse.destroy();
        try fx.message(id, "which word was it?");
        try sse.waitFor("second answer");
        try sse.waitFor("\"run_done\"");
    }

    // The provider saw the earlier turn: the restored conversation is the context.
    try std.testing.expectEqual(@as(usize, 2), fx.provider.requestCount());
    const second = fx.provider.requestAt(1).?;
    const body = second.body();
    try std.testing.expect(std.mem.indexOf(u8, body, "remember the word PELICAN") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "first answer") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "which word was it?") != null);
    try std.testing.expect(std.mem.indexOf(u8, fx.provider.requestAt(0).?.body(), "first answer") == null);

    // The transcript continues: four records, none written twice.
    const cwd = try core.util_fs.getCwd(a);
    defer a.free(cwd);
    const dir = try core.transcript.sessionDir(a, .{ .path = fx.state_root }, cwd, id);
    defer a.free(dir);
    var file_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const file = try std.fmt.bufPrint(&file_buffer, "{s}/transcript.jsonl", .{dir});
    const content = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, file, a, .limited(1 << 20));
    defer a.free(content);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, content, "\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, content, "remember the word PELICAN"));
}

test "#1826 create {resume:false} returns 409 without moving session when transcript exists in legacy root" {
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.{});
    defer fx.deinit();

    const wanted = "00000000000000aa00001826";
    const id = SessionId.fromSlice(wanted).?;
    const legacy_root = try std.fmt.allocPrint(a, "{s}-legacy", .{fx.state_root});
    defer a.free(legacy_root);
    try core.util_fs.mkdirParents(legacy_root);
    try core.util_state_root.setLegacySessionsRoot(legacy_root);
    defer core.util_state_root.resetForTest();

    const cwd = try core.util_fs.getCwd(a);
    defer a.free(cwd);
    const legacy_dir = try core.transcript.sessionDir(a, .{ .path = legacy_root }, cwd, id);
    defer a.free(legacy_dir);
    const shared_dir = try core.transcript.sessionDir(a, .{ .path = fx.state_root }, cwd, id);
    defer a.free(shared_dir);
    try core.util_fs.mkdirParents(legacy_dir);
    const meta_path = try std.fs.path.join(a, &.{ legacy_dir, "meta.json" });
    defer a.free(meta_path);
    const tr_path = try std.fs.path.join(a, &.{ legacy_dir, "transcript.jsonl" });
    defer a.free(tr_path);
    const meta_bytes = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":10,\"message_count\":1,\"title_guess\":\"legacy\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr_bytes = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"legacy marker\"}]}\n";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = meta_path, .data = meta_bytes });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = tr_path, .data = tr_bytes });

    const response = try fx.call("POST", "/sessions/create", "{\"session_id\":\"" ++ wanted ++ "\"}");
    defer a.free(response);
    try expectStatus(response, "409");
    try std.testing.expect(std.mem.indexOf(u8, response, "a transcript is persisted") != null);
    const shared_tr = try std.fs.path.join(a, &.{ shared_dir, "transcript.jsonl" });
    defer a.free(shared_tr);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, shared_tr, .{}));
    const kept = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, tr_path, a, .limited(1 << 16));
    defer a.free(kept);
    try std.testing.expectEqualStrings(tr_bytes, kept);
}

test "L2 daemon POST /sessions/create returns 422 with upgrade diagnostic and zero disk mutations on future format_version" {
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.{ .initial = 0 });
    defer fx.deinit();

    const future_id_str = "fedcba9876543210fedcba98";
    const future_id = SessionId.fromSlice(future_id_str).?;
    const cwd = try core.util_fs.getCwd(a);
    defer a.free(cwd);
    const dir = try core.transcript.sessionDir(a, .{ .path = fx.state_root }, cwd, future_id);
    defer a.free(dir);
    try core.util_fs.mkdirParents(dir);

    const meta_bytes = "{\"format_version\":2,\"writer_product\":\"metacodes-future\",\"kernel_version\":\"2.0.0\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":1,\"title_guess\":\"hi\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const transcript_bytes = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"future\"}]}\n";
    {
        const mp = try std.fs.path.join(a, &.{ dir, "meta.json" });
        defer a.free(mp);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = mp, .data = meta_bytes });
        const tp = try std.fs.path.join(a, &.{ dir, "transcript.jsonl" });
        defer a.free(tp);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = tp, .data = transcript_bytes });
    }

    for ([_][]const u8{
        "{\"session_id\":\"" ++ future_id_str ++ "\",\"resume\":true}",
        "{\"session_id\":\"" ++ future_id_str ++ "\"}",
    }) |req_body| {
        const resp = try fx.call("POST", "/sessions/create", req_body);
        defer a.free(resp);
        try expectStatus(resp, "422");
        const body = bodyOf(resp);
        try std.testing.expect(std.mem.indexOf(u8, body, "format_version 2") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "metacodes-future") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "2.0.0") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "upgrade") != null);
    }

    try fx.expectHealth(0);

    var opened = try std.Io.Dir.openDirAbsolute(std.testing.io, dir, .{ .iterate = true });
    defer opened.close(std.testing.io);
    var it = opened.iterate();
    var entry_count: usize = 0;
    while (try it.next(std.testing.io)) |_| entry_count += 1;
    try std.testing.expectEqual(@as(usize, 2), entry_count);

    const mp = try std.fs.path.join(a, &.{ dir, "meta.json" });
    defer a.free(mp);
    const meta_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, mp, a, .limited(1 << 20));
    defer a.free(meta_after);
    try std.testing.expectEqualStrings(meta_bytes, meta_after);
    const tp = try std.fs.path.join(a, &.{ dir, "transcript.jsonl" });
    defer a.free(tp);
    const transcript_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, tp, a, .limited(1 << 20));
    defer a.free(transcript_after);
    try std.testing.expectEqualStrings(transcript_bytes, transcript_after);

    const v0_meta = "{\"format_version\":0,\"model\":\"m\"}\n";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = mp, .data = v0_meta });
    for ([_][]const u8{
        "{\"session_id\":\"" ++ future_id_str ++ "\",\"resume\":true}",
        "{\"session_id\":\"" ++ future_id_str ++ "\"}",
    }) |req_body| {
        const resp = try fx.call("POST", "/sessions/create", req_body);
        defer a.free(resp);
        try expectStatus(resp, "500");
    }
    try fx.expectHealth(0);
    const v0_meta_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, mp, a, .limited(1 << 20));
    defer a.free(v0_meta_after);
    try std.testing.expectEqualStrings(v0_meta, v0_meta_after);

    const v2_corrupt_meta = "{\"format_version\":2,\"writer_product\":\"metacodes-future\",\"broken";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = mp, .data = v2_corrupt_meta });
    for ([_][]const u8{
        "{\"session_id\":\"" ++ future_id_str ++ "\",\"resume\":true}",
        "{\"session_id\":\"" ++ future_id_str ++ "\"}",
    }) |req_body| {
        const resp = try fx.call("POST", "/sessions/create", req_body);
        defer a.free(resp);
        try expectStatus(resp, "422");
    }
    try fx.expectHealth(0);
    const v2c_meta_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, mp, a, .limited(1 << 20));
    defer a.free(v2c_meta_after);
    try std.testing.expectEqualStrings(v2_corrupt_meta, v2c_meta_after);
}

test "L2 daemon POST /sessions/create with resume is 503 while another process moves the saved sessions, and 201 once the move is over" {
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.{ .initial = 0 });
    defer fx.deinit();
    const arena = fx.arena.allocator();
    const legacy_root = try std.fmt.allocPrint(arena, "{s}/legacy", .{std.fs.path.dirname(fx.state_root).?});
    try core.util_fs.mkdirParents(legacy_root);
    try @import("metacodes-base").util.state_root.setLegacySessionsRoot(legacy_root);

    const id_str = "aedcba9876543210fedcba19";
    const id = SessionId.fromSlice(id_str).?;
    const cwd = try core.util_fs.getCwd(arena);
    const old_dir = try core.transcript.sessionDir(arena, .{ .path = legacy_root }, cwd, id);
    const new_dir = try core.transcript.sessionDir(arena, .{ .path = fx.state_root }, cwd, id);
    try core.util_fs.mkdirParents(old_dir);
    const files = [_]struct { name: []const u8, bytes: []const u8 }{
        .{ .name = "meta.json", .bytes = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":1,\"title_guess\":\"hi\",\"compact_boundary\":0,\"compact_summary\":null}\n" },
        .{ .name = "transcript.jsonl", .bytes = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"before\"}]}\n" },
    };
    for (files) |file| try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ old_dir, file.name }), .data = file.bytes });

    const lock_path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ fx.state_root, core.session_migrate.MIGRATION_LOCK_NAME }, 0);
    const lock = pfs.open(lock_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(lock >= 0);
    var held = true;
    defer if (held) pfs.close(lock);
    try pfs.tryLockExclusive(lock);
    core.session_migrate.resume_testing.limit_ms = 300;
    defer core.session_migrate.resume_testing.limit_ms = null;

    const request = "{\"session_id\":\"" ++ id_str ++ "\",\"resume\":true}";
    const refused = try fx.call("POST", "/sessions/create", request);
    defer a.free(refused);
    try expectStatus(refused, "503");
    try std.testing.expect(std.mem.indexOf(u8, bodyOf(refused), "saved sessions are being moved to the shared directory; try again in a moment") != null);
    try fx.expectHealth(0);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, new_dir, .{}));
    for (files) |file| try std.testing.expectEqualStrings(file.bytes, try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(arena, &.{ old_dir, file.name }), arena, .limited(1 << 20)));

    pfs.close(lock);
    held = false;
    const opened = try fx.call("POST", "/sessions/create", request);
    defer a.free(opened);
    try expectStatus(opened, "201");
    try std.testing.expect(std.mem.indexOf(u8, bodyOf(opened), "\"messages\":1") != null);
    try std.Io.Dir.cwd().access(std.testing.io, new_dir, .{});
    for (files) |file| try std.testing.expectEqualStrings(file.bytes, try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(arena, &.{ old_dir, file.name }), arena, .limited(1 << 20)));
}

// ── access ──────────────────────────────────────────────────────────────────

test "#254 with a token the /sessions routes need it; a refused create builds nothing" {
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.{ .token = TOKEN });
    defer fx.deinit();

    const routes = [_]struct { method: []const u8, path: []const u8 }{
        .{ .method = "GET", .path = "/sessions" },
        .{ .method = "POST", .path = "/sessions/create" },
        .{ .method = "POST", .path = "/sessions/0123456789abcdef01234567/resume" },
        .{ .method = "POST", .path = "/sessions/0123456789abcdef01234567/destroy" },
    };
    for (routes) |route| {
        const response = try fx.callAs(null, route.method, route.path, "");
        defer a.free(response);
        try expectStatus(response, "401");
        const wrong = try fx.callAs("not-the-token", route.method, route.path, "");
        defer a.free(wrong);
        try expectStatus(wrong, "401");
    }
    try fx.expectHealth(0);

    // With it: the same routes work.
    const id = try fx.create("");
    try fx.expectHealth(1);
    var path_buffer: [96]u8 = undefined;
    try std.testing.expectEqual(@as(u16, 200), try fx.status("GET", "/sessions", ""));
    try std.testing.expectEqual(@as(u16, 200), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, id, "resume"), ""));
    try std.testing.expectEqual(@as(u16, 200), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, id, "destroy"), ""));
}

test "#254 without the multi-session daemon the /sessions routes are 404 (single-session serve)" {
    const a = std.testing.allocator;
    var journal = core.event_journal.EventJournal.init(a);
    defer journal.deinit();
    var wb = cc.web_backend.WebBackend.init(a, &journal);
    defer wb.deinit();
    var inbox = cc.web_submission.SubmissionQueue.init(a);
    defer inbox.deinit();
    var abort = core.util_abort.AbortSignal.init();
    const State = struct {
        fn snapshot(_: *anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
            return allocator.dupe(u8, "{}");
        }
    };
    var dummy: u8 = 0;
    const srv = try cc.web_server.WebServer.start(a, .{ .version = VERSION }, .{
        .journal = &journal,
        .web_backend = &wb,
        .inbox = &inbox,
        .abort = &abort,
        .state_ctx = @ptrCast(&dummy),
        .state_fn = &State.snapshot,
    });
    defer srv.stop();
    defer journal.close();

    for ([_][]const u8{
        "GET /sessions HTTP/1.1\r\n\r\n",
        "POST /sessions/create HTTP/1.1\r\nContent-Length: 0\r\n\r\n",
        "POST /sessions/0123456789abcdef01234567/destroy HTTP/1.1\r\nContent-Length: 0\r\n\r\n",
    }) |raw| {
        const response = try harness.clientRoundtrip(a, srv.port, raw, null);
        defer a.free(response);
        try expectStatus(response, "404");
    }
    // Positive control: the same server answers its own routes.
    const state = try harness.clientRoundtrip(a, srv.port, "GET /state HTTP/1.1\r\n\r\n", null);
    defer a.free(state);
    try expectStatus(state, "200");
}

// ── flags ───────────────────────────────────────────────────────────────────

test "#254 flags: --sessions N ≥ 0 and --max-sessions M ≥ 1 for serve only; N ≤ M; --max-sessions needs the multi-session daemon" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const Case = struct { argv: []const [*:0]const u8, ok: bool };
    const cases = [_]Case{
        .{ .argv = &.{ "metacodes", "serve", "--sessions", "0" }, .ok = true },
        .{ .argv = &.{ "metacodes", "serve", "--sessions", "2", "--max-sessions", "4" }, .ok = true },
        .{ .argv = &.{ "metacodes", "serve", "--sessions", "4", "--max-sessions", "4" }, .ok = true },
        .{ .argv = &.{ "metacodes", "serve", "--uds", "/tmp/x.sock", "--max-sessions", "3" }, .ok = true },
        .{ .argv = &.{ "metacodes", "serve", "--sessions", "-1" }, .ok = false },
        .{ .argv = &.{ "metacodes", "serve", "--sessions", "two" }, .ok = false },
        .{ .argv = &.{ "metacodes", "serve", "--sessions" }, .ok = false },
        .{ .argv = &.{ "metacodes", "serve", "--sessions", "5", "--max-sessions", "4" }, .ok = false },
        .{ .argv = &.{ "metacodes", "serve", "--sessions", "33" }, .ok = false }, // over the default cap
        .{ .argv = &.{ "metacodes", "serve", "--sessions", "1", "--max-sessions", "0" }, .ok = false },
        .{ .argv = &.{ "metacodes", "serve", "--max-sessions", "4" }, .ok = false }, // single-session serve has no cap
        .{ .argv = &.{ "metacodes", "--sessions", "2" }, .ok = false }, // not serving
        .{ .argv = &.{ "metacodes", "--uds", "/tmp/x.sock" }, .ok = false },
    };
    for (cases) |case| {
        const config = cli_args.parse(case.argv, allocator);
        if ((config.parse_error == null) != case.ok) {
            for (case.argv) |arg| std.debug.print("{s} ", .{arg});
            std.debug.print("→ {?s}\n", .{config.parse_error});
            return error.UnexpectedParse;
        }
    }
    const zero = cli_args.parse(&.{ "metacodes", "serve", "--sessions", "0", "--max-sessions", "3" }, allocator);
    try std.testing.expectEqual(@as(?usize, 0), zero.serve_sessions);
    try std.testing.expectEqual(@as(?usize, 3), zero.serve_max_sessions);
    const plain = cli_args.parse(&.{ "metacodes", "serve" }, allocator);
    try std.testing.expectEqual(@as(?usize, null), plain.serve_sessions);
}

const swarm_team = core.swarm_team;
const swarm_mailbox = core.swarm_mailbox;

const AddMemberCtx = struct { name: []const u8, agent_id: []const u8, session: []const u8, lease: []const u8 };
fn addMember(c: AddMemberCtx, tf: *swarm_team.TeamFile) anyerror!void {
    // addMember copies the strings.
    try tf.addMember(.{
        .agent_id = c.agent_id,
        .name = c.name,
        .session_id = c.session,
        .lease_id = c.lease,
        .backend_type = "process",
    });
}

test "ABI daemon: the configured state root holds the team's configuration" {
    var fx: Fixture = undefined;
    try fx.setup(.{
        .agent_teams = true,
        .responses = &.{
            toolUseSse("tu_team", "TeamCreate", "{\\\"name\\\":\\\"crew\\\"}"),
            textSse("team ready"),
        },
    });
    defer fx.deinit();
    const id = try fx.create("");
    const stream = try Stream.openSse(&fx, id);
    defer stream.destroy();
    try fx.message(id, "form a team");
    try stream.waitFor("team ready");
    try stream.waitFor("\"run_done\"");
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = swarm_team.configPath(fx.state_root, "crew", &path_buffer);
    const path_z = try std.testing.allocator.dupeZ(u8, path);
    defer std.testing.allocator.free(path_z);
    try std.testing.expect(pfs.exists(path_z.ptr));
}

test "#277 an idle daemon lead takes a teammate's reply as its next turn, without a new message" {
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.{
        .agent_teams = true,
        .responses = &.{
            toolUseSse("tu_team", "TeamCreate", "{\\\"name\\\":\\\"crew\\\"}"),
            textSse("team ready"),
            textSse("thanks solver"),
        },
    });
    defer fx.deinit();

    const id = try fx.create("");
    const sse = try Stream.openSse(&fx, id);
    defer sse.destroy();
    try fx.message(id, "form a team");
    try sse.waitFor("team ready");
    try sse.waitFor("\"run_done\"");
    try std.testing.expectEqual(@as(usize, 2), fx.provider.requestCount());

    // A teammate of this lead session answers into the lead's inbox (what
    // its SendMessage does), with the identity the roster records.
    var config_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const config_path = swarm_team.configPath(fx.state_root, "crew", &config_buffer);
    const lease = core.session_id.gen();
    try swarm_team.updateTeam(a, config_path, AddMemberCtx{
        .name = "solver",
        .agent_id = "solver@crew",
        .session = id.asSlice(),
        .lease = lease.asSlice(),
    }, addMember);
    var inbox_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const inbox = swarm_team.inboxPath(fx.state_root, "crew", swarm_team.TEAM_LEAD_NAME, &inbox_buffer);
    try swarm_mailbox.deliverWithIdentity(a, inbox, "solver", "the answer is 42", null, "done", id.asSlice(), lease.asSlice());

    // No message from the client: the idle driver delivers the mail itself.
    try sse.waitFor("thanks solver");
    const deadline = core.util_time.nowMs() + 5000;
    while (fx.provider.requestCount() < 3) {
        if (core.util_time.nowMs() >= deadline) return error.NoTurnForTheMail;
        core.util_time.sleepMs(20);
    }
    const third = (fx.provider.requestAt(2) orelse return error.MissingRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, third, "teammate_id=\\\"solver\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, third, "the answer is 42") != null);
    // Read once: the next idle poll finds nothing, so no fourth request.
    core.util_time.sleepMs(3 * swarm_lead_poll_ms);
    try std.testing.expectEqual(@as(usize, 3), fx.provider.requestCount());
}

const swarm_lead_poll_ms: u64 = core.session_host.lead_inbox_poll_ms;

test "ABI daemon --agent-teams: a Task with a name starts the teammate, and its answer is the lead's next turn" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Fixture = undefined;
    try fx.setup(.{
        .agent_teams = true,
        .responses = &.{
            toolUseSse("tu_team", "TeamCreate", "{\\\"name\\\":\\\"crew\\\"}"),
            toolUseSse("tu_task", "Task", "{\\\"name\\\":\\\"worker\\\",\\\"description\\\":\\\"solve\\\",\\\"prompt\\\":\\\"find the answer\\\"}"),
            textSse("delegated to worker"),
            textSse("the answer is 42"),
            textSse("thanks worker"),
        },
    });
    defer fx.deinit();

    const id = try fx.create("");
    const sse = try Stream.openSse(&fx, id);
    defer sse.destroy();
    try fx.message(id, "form a team and delegate");
    try sse.waitFor("thanks worker");
    try std.testing.expectEqual(@as(usize, 5), fx.provider.requestCount());
    const member = (fx.provider.requestAt(3) orelse return error.MissingRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, member, "find the answer") != null);
    const lead = (fx.provider.requestAt(4) orelse return error.MissingRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, lead, "teammate_id=\\\"worker\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lead, "the answer is 42") != null);
}

// ── an answer from before a restart never reaches a newer request ───────────

/// A provider turn that calls Write on `path` as `tool_id` (caller frees).
fn writeTurn(a: std.mem.Allocator, tool_id: []const u8, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":7,\"output_tokens\":0}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"Write\",\"input\":{{}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{{\\\"file_path\\\":\\\"{s}\\\",\\\"content\\\":\\\"written\\\"}}\"}}}}\n\n" ++
        "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
        "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":3}}}}\n\n" ++
        "data: {{\"type\":\"message_stop\"}}\n\n", .{ tool_id, path });
}

/// Where a Write of this test lands: a fresh file under the system temporary
/// directory, outside the repository, with forward slashes so it sits in JSON
/// as is. Caller frees.
fn writeTarget(a: std.mem.Allocator, name: []const u8) ![:0]u8 {
    var nonce: [6]u8 = undefined;
    if (!@import("platform").rng.randomBytes(&nonce)) return error.TestNoRandomness;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/mc-restart-{s}-{s}.txt", .{ std.mem.trimEnd(u8, ppaths.tempDir(), "/\\"), name, &std.fmt.bytesToHex(nonce, .lower) }, 0);
    for (path) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return path;
}

test "an answer to a request from before a daemon restart is refused: it never approves the restored session's newer request" {
    const a = std.testing.allocator;
    const first_path = try writeTarget(a, "first");
    defer a.free(first_path);
    defer pfs.unlinkPath(first_path.ptr) catch {};
    const second_path = try writeTarget(a, "second");
    defer a.free(second_path);
    defer pfs.unlinkPath(second_path.ptr) catch {};
    const first_turn = try writeTurn(a, "tu_first", first_path);
    defer a.free(first_turn);
    const second_turn = try writeTurn(a, "tu_second", second_path);
    defer a.free(second_turn);

    var fx: Fixture = undefined;
    try fx.setup(.{ .permission = "default", .responses = &.{ first_turn, textSse("first written"), second_turn, textSse("second declined") } });
    defer fx.deinit();
    const id = try fx.create("{}");
    var path_buffer: [96]u8 = undefined;
    const announce_key = "\"type\":\"ui_request\",\"id\":";

    // Before the restart: the Write asks, and alice allows it.
    var alice_buffer: [128]u8 = undefined;
    var alice: []const u8 = undefined;
    {
        const sse = try Stream.openSse(&fx, id);
        defer sse.destroy();
        try fx.message(id, "write the first file");
        try sse.waitFor(announce_key);
        alice = try std.fmt.bufPrint(&alice_buffer, "{{\"id\":{d},\"choice\":\"allow_once\",\"by\":\"alice@example.com\"}}", .{try sse.idAfter(announce_key)});
        try std.testing.expectEqual(@as(u16, 200), try fx.status("POST", Fixture.sessionPath(&path_buffer, id, "/respond"), alice));
        try sse.waitFor("\"run_done\"");
    }
    try std.testing.expect(pfs.exists(first_path.ptr));

    // The daemon restarts, and the session is restored.
    try fx.restartDaemon();
    var restore_buffer: [96]u8 = undefined;
    const restored = try fx.create(try std.fmt.bufPrint(&restore_buffer, "{{\"session_id\":\"{s}\",\"resume\":true}}", .{id.asSlice()}));
    try std.testing.expectEqualStrings(id.asSlice(), restored.asSlice());

    // Another Write asks. Alice's answer arrives again, as from a webhook
    // that retries or a client that reconnects: it is refused, and the new
    // request stays open.
    const sse = try Stream.openSse(&fx, id);
    defer sse.destroy();
    try fx.message(id, "write the second file");
    try sse.waitFor(announce_key);
    const second_id = try sse.idAfter(announce_key);
    {
        const response = try fx.call("POST", Fixture.sessionPath(&path_buffer, id, "/respond"), alice);
        defer a.free(response);
        try expectStatus(response, "409");
    }
    {
        const response = try fx.call("GET", Fixture.sessionPath(&path_buffer, id, "/state"), "");
        defer a.free(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, bodyOf(response), .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, @intCast(second_id)), parsed.value.object.get("pending_request_id").?.integer);
    }
    try std.testing.expect(!pfs.exists(second_path.ptr));

    // The request's own answer closes it; alice is recorded nowhere here.
    var deny_buffer: [64]u8 = undefined;
    const deny = try std.fmt.bufPrint(&deny_buffer, "{{\"id\":{d},\"choice\":\"deny_once\"}}", .{second_id});
    try std.testing.expectEqual(@as(u16, 200), try fx.status("POST", Fixture.sessionPath(&path_buffer, id, "/respond"), deny));
    try sse.waitFor("\"run_done\"");
    try std.testing.expect(!pfs.exists(second_path.ptr));
    try std.testing.expect(!sse.contains("alice@example.com"));
}

// ── the UDS binding answers UI requests and takes capability frames ──────────

test "uds respond: a pure-UDS frontend answers the pending ui_request; missing and stale ids are refused" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the UDS binding is POSIX-only
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.{ .uds = true, .responses = &.{ ASK_SSE, textSse("thanks-crimson") } });
    defer fx.deinit();
    const id = try fx.create("");
    const attach = try Stream.openAttach(fx.uds_path.?, id);
    defer attach.destroy();

    // The whole journey stays on the socket: the message goes in as a UDS op too.
    var line_buffer: [256]u8 = undefined;
    const msg = try std.fmt.bufPrint(&line_buffer, "{{\"op\":\"message\",\"session\":\"{s}\",\"text\":\"ask me\"}}\n", .{id.asSlice()});
    const accepted = try udsRequest(fx.uds_path.?, msg);
    defer a.free(accepted);
    try std.testing.expect(std.mem.indexOf(u8, accepted, "\"ok\":true") != null);

    const announce_key = "\"type\":\"ui_request\",\"id\":";
    try attach.waitFor(announce_key);
    const rid = try attach.idAfter(announce_key);

    // No id → refused before touching the slot.
    const no_id = try udsRequest(fx.uds_path.?, try std.fmt.bufPrint(&line_buffer, "{{\"op\":\"respond\",\"session\":\"{s}\",\"answers\":[\"Red\"]}}\n", .{id.asSlice()}));
    defer a.free(no_id);
    try std.testing.expect(std.mem.indexOf(u8, no_id, "missing id") != null);

    // A stale id is refused and the real request stays pending.
    const stale = try udsRequest(fx.uds_path.?, try std.fmt.bufPrint(&line_buffer, "{{\"op\":\"respond\",\"session\":\"{s}\",\"id\":{d},\"answers\":[\"Red\"]}}\n", .{ id.asSlice(), rid + 7 }));
    defer a.free(stale);
    try std.testing.expect(std.mem.indexOf(u8, stale, "no pending request with this id") != null);

    // The answer itself: the op line carries the same fields POST /respond takes.
    // "Crimson" is not one of the offered options: the provider's next request
    // replays the tool call with its options (Red, Blue), so only an answer from
    // outside them shows below that this line became the tool's result.
    const answered = try udsRequest(fx.uds_path.?, try std.fmt.bufPrint(&line_buffer, "{{\"op\":\"respond\",\"session\":\"{s}\",\"id\":{d},\"answers\":[\"Crimson\"]}}\n", .{ id.asSlice(), rid }));
    defer a.free(answered);
    try std.testing.expect(std.mem.indexOf(u8, answered, "\"ok\":true") != null);

    try attach.waitFor("\"type\":\"ui_request_closed\"");
    try attach.waitFor("\"outcome\":\"answered\"");
    try attach.waitFor("thanks-crimson");
    try attach.waitFor("\"run_done\"");
    // L2: the answer reached the provider as the tool's result.
    const follow_up = (fx.provider.requestAt(1) orelse return error.MissingFollowUpRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, follow_up, "Crimson") != null);
}

test "uds capabilities: a declaration over the socket is acknowledged, journaled, and routes the next ask unavailable" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the UDS binding is POSIX-only
    const a = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.setup(.{ .uds = true, .responses = &.{ ASK_SSE, textSse("fell back") } });
    defer fx.deinit();
    const id = try fx.create("");

    var line_buffer: [320]u8 = undefined;
    // A malformed frame is refused with the refusal line and installs nothing.
    const refused = try udsRequest(fx.uds_path.?, try std.fmt.bufPrint(&line_buffer, "{{\"op\":\"capabilities\",\"session\":\"{s}\",\"v\":1,\"type\":\"capabilities\",\"ui_requests\":[\"custom\"]}}\n", .{id.asSlice()}));
    defer a.free(refused);
    try std.testing.expect(std.mem.indexOf(u8, refused, "\"type\":\"capabilities_refused\"") != null);

    // The real declaration: this frontend renders nothing.
    const acked = try udsRequest(fx.uds_path.?, try std.fmt.bufPrint(&line_buffer, "{{\"op\":\"capabilities\",\"session\":\"{s}\",\"v\":1,\"type\":\"capabilities\",\"ui_requests\":[]}}\n", .{id.asSlice()}));
    defer a.free(acked);
    try std.testing.expect(std.mem.indexOf(u8, acked, "\"type\":\"capabilities_accepted\"") != null);

    const attach = try Stream.openAttach(fx.uds_path.?, id);
    defer attach.destroy();
    try attach.waitFor("\"type\":\"capabilities_accepted\""); // journaled for every reader

    const msg = try std.fmt.bufPrint(&line_buffer, "{{\"op\":\"message\",\"session\":\"{s}\",\"text\":\"ask me\"}}\n", .{id.asSlice()});
    const accepted = try udsRequest(fx.uds_path.?, msg);
    defer a.free(accepted);
    try std.testing.expect(std.mem.indexOf(u8, accepted, "\"ok\":true") != null);

    // The ask is not announced: it is journaled unavailable and the run falls back.
    try attach.waitFor("\"type\":\"ui_request_unavailable\"");
    try attach.waitFor("fell back");
    try attach.waitFor("\"run_done\"");
    try std.testing.expect(!attach.contains("\"type\":\"ui_request\",\"id\":"));
}

const QUEUE_FULL = "{\"error\":\"queue full\",\"max_queued\":64}";
const UDS_QUEUE_FULL = "{\"ok\":false,\"error\":\"queue full\",\"max_queued\":64}";

fn sessionState(fx: *Fixture, id: SessionId) !std.json.Parsed(std.json.Value) {
    var path_buffer: [64]u8 = undefined;
    const response = try fx.call("GET", Fixture.sessionPath(&path_buffer, id, "/state"), "");
    defer std.testing.allocator.free(response);
    try expectStatus(response, "200");
    return std.json.parseFromSlice(std.json.Value, std.testing.allocator, bodyOf(response), .{});
}

fn expectSessionQueued(fx: *Fixture, id: SessionId, queued: i64) !void {
    const state = try sessionState(fx, id);
    defer state.deinit();
    try std.testing.expectEqual(queued, state.value.object.get("queued").?.integer);
    try std.testing.expectEqual(@as(i64, 64), state.value.object.get("max_queued").?.integer);
}

fn waitSessionRequestOtherThan(fx: *Fixture, id: SessionId, previous: i64) !i64 {
    const deadline = core.util_time.nowMs() + 10_000;
    while (core.util_time.nowMs() <= deadline) {
        const state = try sessionState(fx, id);
        defer state.deinit();
        const pending = state.value.object.get("pending_request_id").?.integer;
        if (pending > 0 and pending != previous) return pending;
        core.util_time.sleepMs(20);
    }
    return error.RequestNeverPending;
}

fn expectSessionRefused(fx: *Fixture, id: SessionId, comptime route: []const u8, body: []const u8) !void {
    var path_buffer: [64]u8 = undefined;
    const response = try fx.call("POST", Fixture.sessionPath(&path_buffer, id, route), body);
    defer std.testing.allocator.free(response);
    try expectStatus(response, "429");
    try std.testing.expectEqualStrings(QUEUE_FULL, bodyOf(response));
}

fn expectUdsMessageReply(fx: *Fixture, id: SessionId, text: []const u8, want: []const u8) !void {
    var line_buffer: [160]u8 = undefined;
    const line = try std.fmt.bufPrint(&line_buffer, "{{\"op\":\"message\",\"session\":\"{s}\",\"text\":\"{s}\"}}\n", .{ id.asSlice(), text });
    const reply = try udsRequest(fx.uds_path.?, line);
    defer std.testing.allocator.free(reply);
    try std.testing.expectEqualStrings(want, std.mem.trimEnd(u8, reply, "\n"));
}

test "#447 serve --sessions: HTTP and UDS fill one session's 64-item queue; the next is 429 or queue full until its driver takes one; another session is not held to it" {
    const uds = builtin.os.tag != .windows;
    var fx: Fixture = undefined;
    try fx.setup(.{ .uds = uds, .responses = &.{ ASK_SSE, textSse("first answered"), ASK_SSE } });
    defer fx.deinit();
    const held = try fx.create("");
    const other = try fx.create("");

    try expectSessionQueued(&fx, held, 0);
    try fx.message(held, "hold the driver");
    const held_request = try waitSessionRequestOtherThan(&fx, held, 0);
    const requests_while_held = fx.provider.requestCount();

    var text_buffer: [32]u8 = undefined;
    for (1..63) |n| {
        const text = try std.fmt.bufPrint(&text_buffer, "queued {d}", .{n});
        if (uds and n % 2 == 0) {
            try expectUdsMessageReply(&fx, held, text, "{\"ok\":true}");
        } else {
            try fx.message(held, text);
        }
    }
    var path_buffer: [64]u8 = undefined;
    for (0..2) |_| {
        const queued_command = try fx.call("POST", Fixture.sessionPath(&path_buffer, held, "/command"), "{\"cmd\":\"/mode bypassPermissions\"}");
        defer std.testing.allocator.free(queued_command);
        try expectStatus(queued_command, "200");
    }
    try expectSessionQueued(&fx, held, 64);

    try expectSessionRefused(&fx, held, "/message", "{\"text\":\"one too many\"}");
    try expectSessionRefused(&fx, held, "/command", "{\"cmd\":\"/mode default\"}");
    if (uds) try expectUdsMessageReply(&fx, held, "one too many", UDS_QUEUE_FULL);
    try expectSessionQueued(&fx, held, 64);

    try expectSessionQueued(&fx, other, 0);
    const other_command = try fx.call("POST", Fixture.sessionPath(&path_buffer, other, "/command"), "{\"cmd\":\"/mode default\"}");
    defer std.testing.allocator.free(other_command);
    try expectStatus(other_command, "200");

    var answer_buffer: [64]u8 = undefined;
    const answered = try fx.call("POST", Fixture.sessionPath(&path_buffer, held, "/respond"), try std.fmt.bufPrint(&answer_buffer, "{{\"id\":{d},\"answers\":[\"Red\"]}}", .{held_request}));
    defer std.testing.allocator.free(answered);
    try expectStatus(answered, "200");
    _ = try waitSessionRequestOtherThan(&fx, held, held_request);
    try expectSessionQueued(&fx, held, 61);

    try fx.message(held, "taken over http");
    for ([_][]const u8{ "taken once the driver ran", "taken last" }) |text| {
        if (uds) {
            try expectUdsMessageReply(&fx, held, text, "{\"ok\":true}");
        } else {
            try fx.message(held, text);
        }
    }
    try expectSessionQueued(&fx, held, 64);
    try expectSessionRefused(&fx, held, "/message", "{\"text\":\"one too many again\"}");
    try expectSessionQueued(&fx, held, 64);
    try std.testing.expectEqual(requests_while_held + 2, fx.provider.requestCount());
}

test "serve completes a Run when legacy kernel env vars are set" {
    const paths = @import("platform").paths;
    const saved_formal = try paths.envOwnedZ(std.testing.allocator, "METACODES_FORMAL_KERNEL_PATH");
    defer {
        defer if (saved_formal) |v| std.testing.allocator.free(v);
        paths.setEnvUtf8("METACODES_FORMAL_KERNEL_PATH", saved_formal) catch {};
    }
    const saved_project = try paths.envOwnedZ(std.testing.allocator, "METACODES_PROJECT_KERNEL_PATH");
    defer {
        defer if (saved_project) |v| std.testing.allocator.free(v);
        paths.setEnvUtf8("METACODES_PROJECT_KERNEL_PATH", saved_project) catch {};
    }
    try paths.setEnvUtf8("METACODES_FORMAL_KERNEL_PATH", "/tmp/old-formal");
    try paths.setEnvUtf8("METACODES_PROJECT_KERNEL_PATH", "/tmp/old-project");

    var fx: Fixture = undefined;
    try fx.setup(.{});
    defer fx.deinit();
    const id = try fx.create("");
    const sse = try Stream.openSse(&fx, id);
    defer sse.destroy();
    try fx.message(id, "hello with legacy env");
    try sse.waitFor("hello from the provider");
    try sse.waitFor("\"run_done\"");
}

test "serve completes a Run when legacy kernel env vars are set and a promoted bundle sits in the state root's unread project-rules directory" {
    const resolved_kernel = (try core.formal_test_kernel.resolve(std.testing.io, .project)) orelse return error.SkipZigTest;
    const paths = @import("platform").paths;
    const a = std.testing.allocator;
    const kernel_config = core.project_harness_runtime.Config{
        .checker_path = resolved_kernel.path,
        .expected_sha256 = resolved_kernel.expected_sha256,
    };

    var fx: Fixture = undefined;
    try fx.setup(.{});
    defer fx.deinit();
    const arena = fx.arena.allocator();

    const evidence_dir = try std.fmt.allocPrint(arena, "{s}/evidence", .{fx.state_root});
    const rules_dir = try std.fmt.allocPrint(arena, "{s}/project-rules", .{fx.state_root});
    try core.util_fs.mkdirParents(evidence_dir);
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const project_root = @import("platform").fs.getCwd(&cwd_buf) orelse return error.FileNotFound;
    const project = core.project_rule_bundle.projectIdentity(project_root);

    const shaHex = struct {
        fn call(bytes: []const u8) [64]u8 {
            var d: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
            return std.fmt.bytesToHex(d, .lower);
        }
    }.call;

    const sid = core.session_id.SessionId.fromSlice("fedcba9876543210fedcba98").?;
    var journal = try core.tool_observation_journal.Journal.init(evidence_dir, sid);
    const sink = journal.sink();
    try std.testing.expect(sink.emit(.{ .dispatch_started = .{
        .id = "fixture-read",
        .requested_name = "Read",
        .dispatched_name = "Read",
        .origin = .authoritative,
        .agent_depth = 0,
        .input_bytes = 2,
        .input_sha256 = shaHex("{}"),
    } }));
    try std.testing.expect(sink.emit(.{ .dispatch_finished = .{
        .id = "fixture-read",
        .requested_name = "Read",
        .dispatched_name = "Read",
        .origin = .authoritative,
        .agent_depth = 0,
        .outcome = .succeeded,
        .error_code = null,
        .elapsed_ms = 1,
        .result_present = true,
        .result_bytes = 2,
        .result_sha256 = shaHex("ok"),
        .effect = null,
        .effect_valid = true,
    } }));
    try journal.finishRun("end_turn");
    const binding = try journal.runBinding();
    journal.deinit();

    const spec: core.project_rule_spec.Spec = .{
        .target = .{ .tool = "Write" },
        .deny_target = true,
        .max_input_bytes = 8192,
        .max_agent_depth = 4,
        .authoritative_only = true,
        .effect_requirement = .none,
    };
    const proposer = [_]u8{'b'} ** 64;
    const candidate = try core.rule_candidate.persist(evidence_dir, .{
        .project_sha256 = project,
        .proposer_sha256 = proposer,
        .invariant = "Successful target effects satisfy the project rule.",
        .rule_spec = spec,
        .lean_source = "def spec : RuleSpec := { targetTool := \"Write\", denyTarget := true, maxInputBytes := 8192, maxAgentDepth := 4, authoritativeOnly := true, effectRequirement := .none }; theorem spec_valid : valid spec = true := by rfl",
        .source = .{ .agent_reflection = .{
            .observation = binding,
            .reflector_sha256 = proposer,
            .falsifier = "A concrete dispatch violates the promoted rule.",
        } },
    });

    const source_dir = try std.fmt.allocPrint(arena, "{s}/build-source-{s}", .{ evidence_dir, candidate.candidate_id[0..] });
    try core.util_fs.mkdirParents(source_dir);
    var loaded_candidate = try core.rule_candidate.load(arena, evidence_dir, candidate.candidate_id);
    defer loaded_candidate.deinit();
    const spec_bytes = try core.project_rule_spec.renderCanonical(arena, loaded_candidate.rule_spec);
    const export_output = try std.fmt.allocPrint(arena, "{s}\n", .{spec_bytes});
    const audit = "'CandidateRule.spec_valid' does not depend on any axioms\n";
    const trusted_names = [_][]const u8{ "trusted-lake", "trusted-sdk.lean", "trusted-sdk.olean" };
    const trusted_contents = [_][]const u8{ "lake-binary", "sdk-source", "sdk-olean" };
    var owned_paths: [3][]const u8 = undefined;
    for (trusted_names, trusted_contents, 0..) |name, bytes, idx| {
        owned_paths[idx] = try std.fmt.allocPrint(arena, "{s}/{s}-{s}", .{ evidence_dir, name, candidate.candidate_id[0..] });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = owned_paths[idx], .data = bytes });
    }
    const authoritative_path = try std.fmt.allocPrint(arena, "{s}/{s}{s}.json", .{ evidence_dir, core.rule_candidate.FILE_PREFIX, candidate.candidate_id[0..] });
    const authoritative = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, authoritative_path, arena, .limited(1024 * 1024));
    const artifact_contents = [_][]const u8{ authoritative, spec_bytes, "olean-evidence", "", "", export_output, "", audit, "" };
    var artifact_hashes: [core.rule_build_bundle.ARTIFACT_NAMES.len][64]u8 = undefined;
    var records: [core.rule_build_bundle.ARTIFACT_NAMES.len]core.rule_build_bundle.FileRecord = undefined;
    for (core.rule_build_bundle.ARTIFACT_NAMES, artifact_contents, 0..) |name, bytes, idx| {
        const p = try std.fmt.allocPrint(arena, "{s}/{s}", .{ source_dir, name });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = p, .data = bytes });
        artifact_hashes[idx] = shaHex(bytes);
        records[idx] = .{ .name = name, .bytes = bytes.len, .sha256 = artifact_hashes[idx][0..] };
    }
    const manifest: core.rule_build_bundle.Manifest = .{
        .schema_version = core.rule_build_bundle.MANIFEST_SCHEMA,
        .candidate_id = candidate.candidate_id[0..],
        .project_sha256 = project[0..],
        .lean_source_sha256 = loaded_candidate.lean_source_sha256[0..],
        .rule_spec_sha256 = shaHex(spec_bytes)[0..],
        .compiled_artifact_sha256 = shaHex(artifact_contents[2])[0..],
        .compiled_artifact_bytes = artifact_contents[2].len,
        .toolchain_sha256 = shaHex(trusted_contents[0])[0..],
        .toolchain_bytes = trusted_contents[0].len,
        .sdk_sha256 = shaHex(trusted_contents[1])[0..],
        .sdk_bytes = trusted_contents[1].len,
        .sdk_olean_sha256 = shaHex(trusted_contents[2])[0..],
        .sdk_olean_bytes = trusted_contents[2].len,
        .axiom_policy = "empty",
        .forbidden_declaration_count = 0,
        .unexpected_axiom_count = 0,
        .network_disabled = true,
        .secrets_absent = true,
        .source_bounded = true,
        .output_bounded = true,
        .isolation_backend = "macos-seatbelt-v1",
        .compile_elapsed_ns = 1,
        .export_elapsed_ns = 1,
        .axiom_elapsed_ns = 1,
        .files = &records,
        .completion_marker = true,
    };
    const manifest_bytes = try std.json.Stringify.valueAlloc(arena, manifest, .{});
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/manifest.json", .{source_dir}), .data = manifest_bytes });
    const trusted: core.rule_build_bundle.TrustedFiles = .{
        .toolchain_path = owned_paths[0],
        .sdk_source_path = owned_paths[1],
        .sdk_olean_path = owned_paths[2],
    };
    const build = try core.rule_build_bundle.verifyAndRecord(arena, evidence_dir, source_dir, candidate.candidate_id, project, trusted, .{
        .builder_sha256 = .{'c'} ** 64,
        .build_checker_sha256 = .{'1'} ** 64,
        .auditor_sha256 = .{'d'} ** 64,
        .axiom_checker_sha256 = .{'2'} ** 64,
    });
    const replay_cases = [_]core.rule_evaluation.ReplayCase{
        .{ .case_id = "unrelated-read-admitted", .expected_admit = true, .signal = .{ .pre = .{ .tool = "Read", .input_bytes = 2, .agent_depth = 0, .authoritative = true } } },
        .{ .case_id = "target-negative", .expected_admit = false, .signal = .{ .pre = .{ .tool = "Write", .input_bytes = 2, .agent_depth = 0, .authoritative = true, .file_target_state = .regular_existing } } },
        .{ .case_id = "target-proven-missing", .expected_admit = false, .signal = .{ .pre = .{ .tool = "Write", .input_bytes = 2, .agent_depth = 0, .authoritative = true, .file_target_state = .missing } } },
    };
    const replay = try core.rule_evaluation.evaluateAndRecordReplay(arena, evidence_dir, evidence_dir, candidate.candidate_id, project, build.axiom_receipt_id, .{'e'} ** 64, kernel_config, &replay_cases);
    const shadow_decisions = [_]core.rule_evaluation.ShadowDecision{.{ .decision_id = "fixture-read-pre", .dispatch_id = "fixture-read", .observed_admit = true, .signal = .{ .pre = .{ .tool = "Read", .input_bytes = 2, .agent_depth = 0, .authoritative = true } } }};
    const shadow = try core.rule_evaluation.evaluateAndRecordShadow(arena, evidence_dir, evidence_dir, candidate.candidate_id, project, replay.receipt_id, .{'f'} ** 64, kernel_config, binding, &shadow_decisions);
    _ = try core.project_rule_bundle.promote(arena, .{
        .evidence_dir = evidence_dir,
        .project_rules_dir = rules_dir,
        .candidate_id = candidate.candidate_id,
        .project_sha256 = project,
        .shadow_receipt_id = shadow.receipt_id,
        .promoter_sha256 = .{'7'} ** 64,
        .trusted_build_files = trusted,
        .config = kernel_config,
    });
    try std.testing.expect(core.project_rule_bundle.hasActive(rules_dir));

    const saved_lean_path = try paths.envOwnedZ(a, "METACODES_LEAN_KERNEL_PATH");
    defer {
        defer if (saved_lean_path) |v| a.free(v);
        paths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", saved_lean_path) catch {};
    }
    const saved_lean_sha = try paths.envOwnedZ(a, "METACODES_LEAN_KERNEL_SHA256");
    defer {
        defer if (saved_lean_sha) |v| a.free(v);
        paths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", saved_lean_sha) catch {};
    }
    const saved_formal = try paths.envOwnedZ(a, "METACODES_FORMAL_KERNEL_PATH");
    defer {
        defer if (saved_formal) |v| a.free(v);
        paths.setEnvUtf8("METACODES_FORMAL_KERNEL_PATH", saved_formal) catch {};
    }
    const saved_project = try paths.envOwnedZ(a, "METACODES_PROJECT_KERNEL_PATH");
    defer {
        defer if (saved_project) |v| a.free(v);
        paths.setEnvUtf8("METACODES_PROJECT_KERNEL_PATH", saved_project) catch {};
    }
    try paths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", try arena.dupeZ(u8, resolved_kernel.path));
    try paths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", try arena.dupeZ(u8, &resolved_kernel.expected_sha256));
    try paths.setEnvUtf8("METACODES_FORMAL_KERNEL_PATH", "/tmp/old-formal");
    try paths.setEnvUtf8("METACODES_PROJECT_KERNEL_PATH", "/tmp/old-project");

    const id = try fx.create("");
    const sse = try Stream.openSse(&fx, id);
    defer sse.destroy();
    try fx.message(id, "hello with active bundle and legacy env");
    try sse.waitFor("hello from the provider");
    try sse.waitFor("\"run_done\"");
}

test "L2 rev 37 daemon fresh create and resume sessions make exactly one LLM request each without auto-title" {
    const a = std.testing.allocator;
    const saved_skip = try ppaths.envOwnedZ(a, "TTY_SKIP_MODEL");
    defer {
        defer if (saved_skip) |v| a.free(v);
        ppaths.setEnvUtf8("TTY_SKIP_MODEL", saved_skip) catch {};
    }
    const saved_auto = try ppaths.envOwnedZ(a, "METACODES_AUTO_TITLE");
    defer {
        defer if (saved_auto) |v| a.free(v);
        ppaths.setEnvUtf8("METACODES_AUTO_TITLE", saved_auto) catch {};
    }
    try ppaths.setEnvUtf8("TTY_SKIP_MODEL", null);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var fx: Fixture = undefined;
    try fx.setup(.{
        .responses = &.{ textSse("first daemon answer"), textSse("second daemon answer"), textSse("unexpected auto title") },
        .model = "claude-sonnet-4-6",
        .provider = "metask",
    });
    defer fx.deinit();

    const cfg_path = try std.fmt.allocPrintSentinel(fx.arena.allocator(), "{s}/config.json", .{fx.state_root}, 0);
    {
        const fd = pfs.open(cfg_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(fd >= 0);
        defer pfs.close(fd);
        try std.testing.expect(pfs.writeAll(fd, "{\"auto_title\":true}\n"));
    }

    const wanted = "00000000000000bb00000001";
    const id = try fx.create("{\"session_id\":\"" ++ wanted ++ "\"}");
    var path_buffer: [96]u8 = undefined;
    {
        const sse = try Stream.openSse(&fx, id);
        defer sse.destroy();
        try fx.message(id, "investigate daemon auto-title isolation");
        try sse.waitFor("first daemon answer");
        try sse.waitFor("\"run_done\"");
    }
    try std.testing.expectEqual(@as(usize, 1), fx.provider.requestCount());
    try std.testing.expectEqual(@as(u16, 200), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, id, "destroy"), ""));
    try fx.settle(id);
    try std.testing.expectEqual(@as(usize, 1), fx.provider.requestCount());

    {
        const response = try fx.call("POST", "/sessions/create", "{\"session_id\":\"" ++ wanted ++ "\",\"resume\":true}");
        defer a.free(response);
        try expectStatus(response, "201");
    }
    {
        const sse = try Stream.openSse(&fx, id);
        defer sse.destroy();
        try fx.message(id, "follow up after daemon resume");
        try sse.waitFor("second daemon answer");
        try sse.waitFor("\"run_done\"");
    }
    try std.testing.expectEqual(@as(usize, 2), fx.provider.requestCount());
    try std.testing.expectEqual(@as(u16, 200), try fx.status("POST", Fixture.lifecyclePath(&path_buffer, id, "destroy"), ""));
    try fx.settle(id);
    try std.testing.expectEqual(@as(usize, 2), fx.provider.requestCount());
}

fn callPort(port: u16, method: []const u8, path: []const u8, body: []const u8) ![]u8 {
    const a = std.testing.allocator;
    const raw = try std.fmt.allocPrint(a, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}", .{ method, path, body.len, body });
    defer a.free(raw);
    return harness.clientRoundtrip(a, port, raw, null);
}

fn createOnPort(port: u16, body: []const u8) !SessionId {
    const response = try callPort(port, "POST", "/sessions/create", body);
    defer std.testing.allocator.free(response);
    try expectStatus(response, "201");
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bodyOf(response), .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.BadSessionId;
    const field = parsed.value.object.get("session_id") orelse return error.BadSessionId;
    if (field != .string) return error.BadSessionId;
    return SessionId.fromSlice(field.string) orelse error.BadSessionId;
}

fn openSseOnPort(port: u16, id: SessionId) !*Stream {
    const conn = try pnet.connectLoopback(port);
    errdefer pnet.closeSocket(conn);
    var request_buffer: [256]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buffer, "GET /s/{s}/events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{id.asSlice()});
    try sendAll(conn, request);
    return Stream.start(conn);
}

fn messageOnPort(port: u16, id: SessionId, text: []const u8) !void {
    var path_buffer: [64]u8 = undefined;
    var body_buffer: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buffer, "{{\"text\":\"{s}\"}}", .{text});
    const response = try callPort(port, "POST", Fixture.sessionPath(&path_buffer, id, "/message"), body);
    defer std.testing.allocator.free(response);
    try expectStatus(response, "200");
}

fn settleDaemon(md: *MultiDaemon, id: SessionId) !void {
    const deadline = core.util_time.nowMs() + 5000;
    while ((md.leasesOf(id) orelse 0) != 0) {
        if (core.util_time.nowMs() >= deadline) return error.LeaseNeverReturned;
        core.util_time.sleepMs(10);
    }
    md.reap();
    if (md.leasesOf(id) != null) return error.NotReaped;
}

fn expectMessageModels(
    gateway: *harness.MockServer,
    expected_count: usize,
    expected_model_json: []const u8,
    forbidden_model: []const u8,
) !void {
    var seen: usize = 0;
    const total = gateway.requestCount();
    for (0..total) |i| {
        const req = gateway.requestAt(i) orelse return error.MissingRequest;
        if (!std.mem.startsWith(u8, req.raw, "POST /v1/messages ")) continue;
        seen += 1;
        const model = req.jsonField("model") orelse return error.MissingModelField;
        try std.testing.expectEqualStrings(expected_model_json, model);
        try std.testing.expect(std.mem.indexOf(u8, req.body(), forbidden_model) == null);
    }
    try std.testing.expectEqual(expected_count, seen);
}

test "serve multi-session syncs retired built-in Metask global_selection after first session closes" {
    const a = std.testing.allocator;
    const gpa = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.createDirPath(std.testing.io, "state");
    const state_root = try std.fmt.allocPrint(arena, "{s}/state", .{root});

    const saved_oauth_dir = try ppaths.envOwnedZ(a, "METACODES_OAUTH_DIR");
    defer {
        defer if (saved_oauth_dir) |v| a.free(v);
        ppaths.setEnvUtf8("METACODES_OAUTH_DIR", saved_oauth_dir) catch {};
    }
    const saved_skip = try ppaths.envOwnedZ(a, "TTY_SKIP_MODEL");
    defer {
        defer if (saved_skip) |v| a.free(v);
        ppaths.setEnvUtf8("TTY_SKIP_MODEL", saved_skip) catch {};
    }
    const saved_auto = try ppaths.envOwnedZ(a, "METACODES_AUTO_TITLE");
    defer {
        defer if (saved_auto) |v| a.free(v);
        ppaths.setEnvUtf8("METACODES_AUTO_TITLE", saved_auto) catch {};
    }
    try ppaths.setEnvUtf8("METACODES_OAUTH_DIR", null);
    try ppaths.setEnvUtf8("TTY_SKIP_MODEL", null);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var guards = [_]EnvGuard{
        try EnvGuard.set("HOME", (try arena.dupeZ(u8, root)).ptr),
        try EnvGuard.set("METACODES_NO_PROBE", "1"),
        try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
        try EnvGuard.set("METACODES_JEV_URL", "off"),
        try EnvGuard.set("METASK_SITE_URL", "http://127.0.0.1:9"),
    };
    defer {
        var i = guards.len;
        while (i > 0) {
            i -= 1;
            guards[i].restore();
        }
    }

    const live_models =
        "{\"object\":\"list\",\"data\":[{\"id\":\"claude-sonnet-4-20250929\"," ++
        "\"capabilities\":{\"reasoning\":{\"supported\":true,\"translated\":true,\"efforts\":[\"low\",\"medium\",\"high\"],\"default_effort\":\"medium\"}}}]}";
    var routes = [_]harness.MockServer.Route{
        .{ .needle = "GET /v1/models", .bodies = &.{live_models} },
    };
    var gateway = try harness.MockServer.startCassetteRouted(&.{textSse("second session answer")}, &routes);
    defer gateway.stop();

    const gw_origin = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{gateway.port});
    const messages_url = try std.fmt.allocPrint(arena, "{s}/v1/messages", .{gw_origin});
    const access_token = "at-serve-retired-first";
    var oauth_session = try core.provider_oauth.Session.initHome(a, state_root, core.provider_ids.Slug.lit("metask"));
    defer oauth_session.deinit();
    try oauth_session.importOutcome(.{
        .access_token = access_token,
        .refresh_token = "rt-serve-retired-first",
        .expires_in_seconds = 3600,
        .gateway_url = gw_origin,
    }, core.util_time.nowUnix());

    resetKernelProcess();
    try cc.kernel_runtime.start(.{
        .state_dir = state_root,
        .release_layout = false,
        .quiet_stderr = true,
        .builtin_tools = &cc.host_tools.builtin,
        .enable_teams = false,
    });
    defer stopKernel();

    var io_rt = @import("platform").signal.threadedIo(gpa, .{});
    defer io_rt.deinit();

    const base_cfg: core.types_mod.Config = .{
        .state_root = state_root,
        .sessions_root = state_root,
        .provider_profile = "metask",
        .resolved_provider_id = "metask",
        .metask_oauth_selected = true,
        .base_url = messages_url,
        .model = "claude-sonnet-4-20250514",
        .model_explicit = true,
        .reasoning_effort = .xhigh,
        .permission_mode = .bypass_permissions,
        .permission_mode_explicit = true,
        .mcp_connect = .disabled,
        .lsp_enabled = false,
    };

    const first = try app_mod.App.initWithOptions(gpa, io_rt.io(), base_cfg, access_token, .{
        .check_retired_stored_global = true,
        .cli_reasoning_effort_explicit = false,
    });
    var first_owned = true;
    errdefer if (first_owned) first.deinit();
    try std.testing.expectEqualStrings("claude-sonnet-4-20250929", first.activeModel());
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .medium), first.config.reasoning_effort);
    const first_id = first.session_id;

    first_owned = false;
    const pool = try app_mod.SessionFactory.takePool(gpa, .{
        .config = base_cfg,
        .api_key = access_token,
        .check_retired_stored_global = true,
        .cli_reasoning_effort_explicit = false,
    }, first, true);
    const md = try MultiDaemon.start(gpa, pool, .{
        .initial = 1,
        .max_sessions = 4,
        .surface = .{ .version = VERSION, .token = null },
    });
    defer {
        md.stop();
        md.destroy();
    }

    var path_buffer: [96]u8 = undefined;
    {
        const resp = try callPort(md.port(), "POST", Fixture.lifecyclePath(&path_buffer, first_id, "destroy"), "");
        defer a.free(resp);
        try expectStatus(resp, "200");
    }
    try settleDaemon(md, first_id);
    try std.testing.expectEqual(@as(usize, 1), md.stats().reaped);

    const second_id = try createOnPort(md.port(), "");
    {
        const held = md.resolve(second_id.asSlice()) orelse return error.NotResolvable;
        defer held.release();
        const state: *cc.web_session.StateSource = @ptrCast(@alignCast(held.view.state_ctx));
        const binding: *cc.web_session.SessionBinding = @fieldParentPtr("state", state);
        const app2: *app_mod.App = @alignCast(@fieldParentPtr("abort", binding.product.abort));
        try std.testing.expectEqualStrings("claude-sonnet-4-20250929", app2.activeModel());
        try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .medium), app2.config.reasoning_effort);
    }

    {
        const sse = try openSseOnPort(md.port(), second_id);
        defer sse.destroy();
        try messageOnPort(md.port(), second_id, "hello second session");
        try sse.waitFor("second session answer");
        try sse.waitFor("\"run_done\"");
    }
    try expectMessageModels(gateway, 1, "\"claude-sonnet-4-20250929\"", "claude-sonnet-4-20250514");
}

test "serve --sessions 0 syncs retired built-in Metask global_selection from first opened session and honors gates" {
    const a = std.testing.allocator;
    const gpa = std.heap.c_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.createDirPath(std.testing.io, "state");
    const state_root = try std.fmt.allocPrint(arena, "{s}/state", .{root});

    const saved_oauth_dir = try ppaths.envOwnedZ(a, "METACODES_OAUTH_DIR");
    defer {
        defer if (saved_oauth_dir) |v| a.free(v);
        ppaths.setEnvUtf8("METACODES_OAUTH_DIR", saved_oauth_dir) catch {};
    }
    const saved_skip = try ppaths.envOwnedZ(a, "TTY_SKIP_MODEL");
    defer {
        defer if (saved_skip) |v| a.free(v);
        ppaths.setEnvUtf8("TTY_SKIP_MODEL", saved_skip) catch {};
    }
    const saved_auto = try ppaths.envOwnedZ(a, "METACODES_AUTO_TITLE");
    defer {
        defer if (saved_auto) |v| a.free(v);
        ppaths.setEnvUtf8("METACODES_AUTO_TITLE", saved_auto) catch {};
    }
    try ppaths.setEnvUtf8("METACODES_OAUTH_DIR", null);
    try ppaths.setEnvUtf8("TTY_SKIP_MODEL", null);
    try ppaths.setEnvUtf8("METACODES_AUTO_TITLE", null);

    var guards = [_]EnvGuard{
        try EnvGuard.set("HOME", (try arena.dupeZ(u8, root)).ptr),
        try EnvGuard.set("METACODES_NO_PROBE", "1"),
        try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
        try EnvGuard.set("METACODES_JEV_URL", "off"),
        try EnvGuard.set("METASK_SITE_URL", "http://127.0.0.1:9"),
    };
    defer {
        var i = guards.len;
        while (i > 0) {
            i -= 1;
            guards[i].restore();
        }
    }

    const live_models =
        "{\"object\":\"list\",\"data\":[{\"id\":\"claude-sonnet-4-20250929\"," ++
        "\"capabilities\":{\"reasoning\":{\"supported\":true,\"translated\":true,\"efforts\":[\"low\",\"medium\",\"high\"],\"default_effort\":\"medium\"}}}]}";
    var routes = [_]harness.MockServer.Route{
        .{ .needle = "GET /v1/models", .bodies = &.{live_models} },
    };
    var gateway = try harness.MockServer.startCassetteRouted(&.{
        textSse("first opened answer"),
        textSse("second opened answer"),
    }, &routes);
    defer gateway.stop();

    const gw_origin = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{gateway.port});
    const messages_url = try std.fmt.allocPrint(arena, "{s}/v1/messages", .{gw_origin});
    const access_token = "at-serve-retired-zero";
    var oauth_session = try core.provider_oauth.Session.initHome(a, state_root, core.provider_ids.Slug.lit("metask"));
    defer oauth_session.deinit();
    try oauth_session.importOutcome(.{
        .access_token = access_token,
        .refresh_token = "rt-serve-retired-zero",
        .expires_in_seconds = 3600,
        .gateway_url = gw_origin,
    }, core.util_time.nowUnix());

    const base_cfg: core.types_mod.Config = .{
        .state_root = state_root,
        .sessions_root = state_root,
        .provider_profile = "metask",
        .resolved_provider_id = "metask",
        .metask_oauth_selected = true,
        .base_url = messages_url,
        .model = "claude-sonnet-4-20250514",
        .model_explicit = true,
        .reasoning_effort = .xhigh,
        .permission_mode = .bypass_permissions,
        .permission_mode_explicit = true,
        .mcp_connect = .disabled,
        .lsp_enabled = false,
    };

    resetKernelProcess();
    try cc.kernel_runtime.start(.{
        .state_dir = state_root,
        .release_layout = false,
        .quiet_stderr = true,
        .builtin_tools = &cc.host_tools.builtin,
        .enable_teams = false,
    });
    defer stopKernel();

    {
        const pool = try app_mod.SessionFactory.takePool(gpa, .{
            .config = base_cfg,
            .api_key = access_token,
            .check_retired_stored_global = true,
            .cli_reasoning_effort_explicit = false,
        }, null, false);
        const md = try MultiDaemon.start(gpa, pool, .{
            .initial = 0,
            .max_sessions = 4,
            .surface = .{ .version = VERSION, .token = null },
        });
        defer {
            md.stop();
            md.destroy();
        }

        const first_id = try createOnPort(md.port(), "");
        {
            const sse = try openSseOnPort(md.port(), first_id);
            defer sse.destroy();
            try messageOnPort(md.port(), first_id, "hello first opened session");
            try sse.waitFor("first opened answer");
            try sse.waitFor("\"run_done\"");
        }
        var path_buffer: [96]u8 = undefined;
        {
            const resp = try callPort(md.port(), "POST", Fixture.lifecyclePath(&path_buffer, first_id, "destroy"), "");
            defer a.free(resp);
            try expectStatus(resp, "200");
        }
        try settleDaemon(md, first_id);

        const second_id = try createOnPort(md.port(), "");
        {
            const held = md.resolve(second_id.asSlice()) orelse return error.NotResolvable;
            defer held.release();
            const state: *cc.web_session.StateSource = @ptrCast(@alignCast(held.view.state_ctx));
            const binding: *cc.web_session.SessionBinding = @fieldParentPtr("state", state);
            const app2: *app_mod.App = @alignCast(@fieldParentPtr("abort", binding.product.abort));
            try std.testing.expectEqualStrings("claude-sonnet-4-20250929", app2.activeModel());
            try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .medium), app2.config.reasoning_effort);
        }
        {
            const sse = try openSseOnPort(md.port(), second_id);
            defer sse.destroy();
            try messageOnPort(md.port(), second_id, "hello second opened session");
            try sse.waitFor("second opened answer");
            try sse.waitFor("\"run_done\"");
        }
        try expectMessageModels(gateway, 2, "\"claude-sonnet-4-20250929\"", "claude-sonnet-4-20250514");
    }

    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();

    var custom_factory = try app_mod.SessionFactory.take(a, .{
        .config = base_cfg,
        .api_key = access_token,
        .metask_custom_base_url = true,
        .check_retired_stored_global = true,
        .cli_reasoning_effort_explicit = false,
    }, null, false);
    defer custom_factory.deinit(a);
    const custom_id = core.session_id.gen();
    const custom_app = try custom_factory.open(a, io_rt.io(), &custom_id, false);
    defer custom_app.deinit();
    try std.testing.expectEqualStrings("claude-sonnet-4-20250514", custom_app.activeModel());
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .xhigh), custom_app.config.reasoning_effort);

    var explicit_factory = try app_mod.SessionFactory.take(a, .{
        .config = base_cfg,
        .api_key = access_token,
        .metask_custom_base_url = false,
        .check_retired_stored_global = true,
        .cli_reasoning_effort_explicit = true,
    }, null, false);
    defer explicit_factory.deinit(a);
    {
        const explicit_id_1 = core.session_id.gen();
        const explicit_app_1 = try explicit_factory.open(a, io_rt.io(), &explicit_id_1, false);
        defer explicit_app_1.deinit();
        try std.testing.expectEqualStrings("claude-sonnet-4-20250929", explicit_app_1.activeModel());
        try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .xhigh), explicit_app_1.config.reasoning_effort);
    }

    const explicit_id_2 = core.session_id.gen();
    const explicit_app_2 = try explicit_factory.open(a, io_rt.io(), &explicit_id_2, false);
    defer explicit_app_2.deinit();
    try std.testing.expectEqualStrings("claude-sonnet-4-20250929", explicit_app_2.activeModel());
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .xhigh), explicit_app_2.config.reasoning_effort);
}
