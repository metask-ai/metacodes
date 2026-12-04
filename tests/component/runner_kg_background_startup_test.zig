const std = @import("std");
const harness = @import("harness");
const runner = @import("test_runner");
const core = @import("test_core");
const platform = @import("platform");

const net = platform.net;
const ppaths = platform.paths;
const psync = platform.sync;

const REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const PROMPT_BOUND_MS: i64 = 5_000;
const LEAVE_BOUND_MS: i64 = 5_000;
const STILL_WAITING_MS: u64 = 400;
const MAX_HELD = 32;

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try std.testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            std.testing.allocator.free(previous);
        } else ppaths.unsetEnv(self.name);
    }
};

const SilentKgService = struct {
    listener: net.Listener,
    thread: std.Thread,
    held: [MAX_HELD]net.Socket = undefined,
    held_count: usize = 0,
    accepted: std.atomic.Value(usize) = .init(0),
    hang_up: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),
    mutex: psync.Mutex = .{},

    fn start(self: *SilentKgService) !void {
        self.* = .{ .listener = try net.listenLoopback(0, 16), .thread = undefined };
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn serve(self: *SilentKgService) void {
        while (!self.stopping.load(.acquire)) {
            if (!net.pollReadable(self.listener.sock, 20)) continue;
            const conn = net.acceptConn(self.listener.sock) orelse continue;
            _ = self.accepted.fetchAdd(1, .acq_rel);
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.hang_up.load(.acquire) or self.held_count == MAX_HELD) {
                net.closeSocket(conn);
                continue;
            }
            self.held[self.held_count] = conn;
            self.held_count += 1;
        }
    }

    fn hangUp(self: *SilentKgService) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.hang_up.store(true, .release);
        for (self.held[0..self.held_count]) |conn| net.closeSocket(conn);
        self.held_count = 0;
    }

    fn stop(self: *SilentKgService) void {
        self.stopping.store(true, .release);
        self.thread.join();
        self.hangUp();
        net.closeSocket(self.listener.sock);
    }

    fn waitForProbe(self: *SilentKgService) !void {
        var waited: usize = 0;
        while (self.accepted.load(.acquire) == 0) : (waited += 1) {
            if (waited >= 500) return error.TinyKgNeverProbed;
            psync.sleepMs(10);
        }
    }
};

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    kg: SilentKgService,
    server: *harness.MockServer,
    guards: [7]EnvGuard,
    io_rt: std.Io.Threaded,
    app: ?*runner.app_module.App = null,
    init_ms: i64 = 0,

    fn start(self: *Fixture) !void {
        self.arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena_state.deinit();
        const arena = self.arena_state.allocator();
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const root = try arena.dupe(u8, root_buffer[0..try self.tmp.dir.realPath(std.testing.io, &root_buffer)]);
        try self.tmp.dir.createDirPath(std.testing.io, ".metacodes");
        try self.kg.start();
        errdefer self.kg.stop();
        self.server = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
        errdefer self.server.stop();

        const kg_url = try std.fmt.allocPrintSentinel(arena, "http://127.0.0.1:{d}", .{self.kg.listener.port}, 0);
        self.guards = .{
            try EnvGuard.set("HOME", (try arena.dupeZ(u8, root)).ptr),
            try EnvGuard.set("METACODES_NO_PROBE", "1"),
            try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
            try EnvGuard.set("CODEX_HOME", null),
            try EnvGuard.set("METACODES_KG_URL", kg_url.ptr),
            try EnvGuard.set("METACODES_KG_API_KEY", "silent-kg-key"),
            try EnvGuard.set("METACODES_KG_EXPECTED_BUILD_ID", "sha256:" ++ "0" ** 64),
        };

        const url = try arena.dupeZ(u8, try self.server.urlOwned(arena));
        var config = runner.startup.parseArgsForTest(&.{ "metacodes", "--permission", "bypassPermissions", "--base-url", url.ptr }, arena, noHelp);
        try std.testing.expect(config.parse_error == null);
        config.state_root = try std.fs.path.join(arena, &.{ root, ".metacodes" });
        config.kg_connect = .first_request;
        self.io_rt = platform.signal.threadedIo(arena, .{});
        const started = core.util_time.nowMs();
        self.app = try runner.app_module.App.init(arena, self.io_rt.io(), config, "test-key");
        self.init_ms = core.util_time.nowMs() - started;
    }

    fn leave(self: *Fixture) void {
        if (self.app) |app| app.deinit();
        self.app = null;
    }

    fn stop(self: *Fixture) void {
        self.leave();
        self.io_rt.deinit();
        for (self.guards) |guard| guard.restore();
        self.server.stop();
        self.kg.stop();
        self.tmp.cleanup();
        self.arena_state.deinit();
    }
};

fn noHelp() void {}

const Publish = struct {
    app: *runner.app_module.App,
    done: std.atomic.Value(bool) = .init(false),
    failed: ?anyerror = null,

    fn run(self: *Publish) void {
        self.app.publishMcpServers() catch |err| {
            self.failed = err;
        };
        self.done.store(true, .release);
    }
};

test "L2 runner App: TinyKG that accepts and never answers leaves init prompt and unsettled, and leaving does not wait for it" {
    var fx: Fixture = undefined;
    try fx.start();
    defer fx.stop();
    const app = fx.app.?;
    try std.testing.expect(fx.init_ms < PROMPT_BOUND_MS);
    try fx.kg.waitForProbe();
    try std.testing.expect(!app.kgStartupSettled());
    try std.testing.expect(!app.startupSettled());
    try std.testing.expect(!app.toolSurfaceReady());
    try std.testing.expect(app.system_prompt == null);

    const started = core.util_time.nowMs();
    fx.leave();
    try std.testing.expect(core.util_time.nowMs() - started < LEAVE_BOUND_MS);
    try std.testing.expectEqual(@as(usize, 0), fx.server.requestCount());
}

test "L2 runner App: the provider-visible surface is built only once the TinyKG startup settles, so nothing reaches the provider before it" {
    var fx: Fixture = undefined;
    try fx.start();
    defer fx.stop();
    const app = fx.app.?;
    try fx.kg.waitForProbe();

    try std.testing.expect(!app.kgStartupSettled());
    var publish: Publish = .{ .app = app };
    const publisher = try std.Thread.spawn(.{}, Publish.run, .{&publish});
    core.util_time.sleepMs(STILL_WAITING_MS);
    const waited_for_kg = !publish.done.load(.acquire);
    fx.kg.hangUp();
    publisher.join();
    try std.testing.expect(waited_for_kg);
    try std.testing.expectEqual(@as(usize, 0), fx.server.requestCount());
    if (publish.failed) |err| return err;
    try std.testing.expect(app.toolSurfaceReady());
    try std.testing.expect(app.kgStartupSettled());
    try std.testing.expectEqual(@as(usize, 0), fx.server.requestCount());

    const code = try runner.repl_headless.run(app, fx.arena_state.allocator(), "hello", null, false, null);
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqual(@as(usize, 1), fx.server.requestCount());
}
