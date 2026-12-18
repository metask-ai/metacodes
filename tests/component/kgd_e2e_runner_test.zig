//! L2: the Metacodes-owned TinyKG service is reachable by the Metacodes client.
//!
//! Every test runs on Windows too, except where a test says why not (#222:
//! these were skipped there wholesale, and a Windows-only service stall hid in
//! that gap).
//!
//! The two halves are written against the same contract but never met until
//! here: `packages/coding/src/kg/kgd/` synthesizes the envelope and `packages/coding/src/kg/transport.zig`
//! validates it field by field. This drives a real `tinykgd`, over a real
//! socket, with the real client, so a contract drift on either side fails here
//! rather than in a degraded session.

const std = @import("std");
const cc = @import("test_runner");
const core = @import("test_core");
const platform = @import("platform");
const tinykg_binary = @import("tinykg_binary.zig");

const Supervisor = core.kgd_server.Supervisor;
const WebTransport = core.kg_transport.WebTransport;

const Harness = struct {
    tmp: std.testing.TmpDir,
    allocator: std.mem.Allocator,
    cli: []u8,
    daemon: []u8,
    store: []u8,
    staging: []u8,
    supervisor: *Supervisor,
    thread: std.Thread,
    io_runtime: *std.Io.Threaded,
    /// The service was stopped by the test and not started again.
    stopped: bool = false,

    /// Null when the staged TinyKG bundle is absent: a developer checkout
    /// without `zig build tinykg:stage` skips instead of failing.
    fn start(allocator: std.mem.Allocator, api_key: []const u8) !?Harness {
        const cli = tinykg_binary.find(allocator) orelse return null;
        errdefer allocator.free(cli);
        const daemon = daemonPath(allocator) orelse {
            allocator.free(cli);
            return null;
        };
        errdefer allocator.free(daemon);

        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        const store = try std.fmt.allocPrint(allocator, "{s}/store.kg.v2", .{root});
        errdefer allocator.free(store);
        try initStore(allocator, cli, store);

        const io_runtime = try allocator.create(std.Io.Threaded);
        errdefer allocator.destroy(io_runtime);
        io_runtime.* = @import("platform").signal.threadedIo(allocator, .{});

        // Staging is required and validated against a trusted root, exactly as
        // the service supplies it; a harness that omitted it would exercise a
        // path production never takes.
        const staging = try std.fmt.allocPrint(allocator, "{s}/kg/import", .{root});
        errdefer allocator.free(staging);
        const supervisor = Supervisor.start(allocator, .{
            .store_path = store,
            .cli_path = cli,
            .daemon_path = daemon,
            .api_key = api_key,
            .port = 0, // the kernel picks; nothing else may claim a fixed port in a test
            .staging_dir = staging,
        }) catch |err| {
            io_runtime.deinit();
            allocator.destroy(io_runtime);
            return err;
        };
        const thread = try std.Thread.spawn(.{}, Supervisor.serveForever, .{supervisor});
        return .{
            .tmp = tmp,
            .allocator = allocator,
            .cli = cli,
            .daemon = daemon,
            .store = store,
            .staging = staging,
            .supervisor = supervisor,
            .thread = thread,
            .io_runtime = io_runtime,
        };
    }

    /// Take the service down, as a crash or reboot would.
    fn stopService(self: *Harness) void {
        self.supervisor.stop();
        self.thread.join();
        self.supervisor.deinit();
        self.stopped = true;
    }

    fn deinit(self: *Harness) void {
        if (!self.stopped) {
            self.supervisor.stop();
            self.thread.join();
            self.supervisor.deinit();
        }
        self.io_runtime.deinit();
        self.allocator.destroy(self.io_runtime);
        self.allocator.free(self.cli);
        self.allocator.free(self.daemon);
        self.allocator.free(self.store);
        self.allocator.free(self.staging);
        self.tmp.cleanup();
    }

    fn url(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{self.supervisor.port()});
    }

    fn connect(self: *const Harness, allocator: std.mem.Allocator, api_key: []const u8) !WebTransport {
        const endpoint = try self.url(allocator);
        defer allocator.free(endpoint);
        return WebTransport.init(allocator, .{
            .io = self.io_runtime.io(),
            .url = endpoint,
            .api_key = api_key,
            .expected_build_id = self.supervisor.identity.buildId(),
            .expected_schema_digest = "",
        });
    }
};

fn daemonPath(allocator: std.mem.Allocator) ?[]u8 {
    const raw = std.c.getenv("METACODES_TEST_TINYKGD_BIN") orelse return null;
    const value = std.mem.span(raw);
    if (value.len == 0) return null;
    return allocator.dupe(u8, value) catch null;
}

fn initStore(allocator: std.mem.Allocator, cli: []const u8, store: []const u8) !void {
    const cli_z = try allocator.dupeZ(u8, cli);
    defer allocator.free(cli_z);
    const store_z = try allocator.dupeZ(u8, store);
    defer allocator.free(store_z);
    const argv = [_]?[*:0]const u8{ cli_z.ptr, "init", store_z.ptr, null };
    const stdout = try core.tools_common.spawnCaptureStdoutAbortableTimed(&argv, allocator, null, 60_000);
    allocator.free(stdout);
}

const TEST_KEY = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// `metacodes kgd` run in-process: the same configuration load and supervisor
/// the CLI uses, stopped by the test so that no service outlives it.
const InProcessService = struct {
    allocator: std.mem.Allocator,
    config: ?core.kgd_runtime_exports.Config = null,
    staging: ?[]u8 = null,
    supervisor: ?*Supervisor = null,
    thread: ?std.Thread = null,
    launches: u32 = 0,
    /// Why the last launch failed, for the test's own failure message.
    last_error: ?anyerror = null,
    watch_interval_ms: ?u32 = null,
    service_executable: ?[]const u8 = null,
    watched: ?core.kgd_runtime_exports.ServiceWatch = null,
    finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn launcher(self: *InProcessService) core.kg_autostart.Autostart.Launcher {
        return .{ .ctx = self, .launch = launch };
    }

    fn launch(ctx: *anyopaque, state_root: []const u8, config_path: ?[]const u8) anyerror!void {
        const self: *InProcessService = @ptrCast(@alignCast(ctx));
        self.launches += 1;
        self.start(state_root, config_path) catch |err| {
            self.last_error = err;
            return err;
        };
    }

    fn start(self: *InProcessService, state_root: []const u8, config_path: ?[]const u8) anyerror!void {
        var config = try core.kgd_runtime_exports.loadConfig(self.allocator, state_root, .{ .config_path = config_path });
        errdefer config.deinit(self.allocator);
        const staging = try core.kgd_runtime_exports.stagingDir(self.allocator, state_root);
        errdefer self.allocator.free(staging);
        if (self.watch_interval_ms != null) self.watched = core.kgd_runtime_exports.watchOf(&config, self.service_executable);
        const supervisor = try Supervisor.start(self.allocator, .{
            .store_path = config.store_path,
            .cli_path = config.cli_path,
            .daemon_path = config.daemon_path,
            .api_key = config.api_key,
            .port = config.port,
            .staging_dir = staging,
            .watch = if (self.watched) |*watched| watched.watch(self.watch_interval_ms.?) else .{},
        });
        errdefer supervisor.deinit();
        self.thread = try std.Thread.spawn(.{}, serveAndSignal, .{ supervisor, &self.finished });
        self.supervisor = supervisor;
        self.config = config;
        self.staging = staging;
    }

    fn serveAndSignal(supervisor: *Supervisor, finished: *std.atomic.Value(bool)) void {
        supervisor.serveForever();
        finished.store(true, .release);
    }

    fn exitedWithin(self: *InProcessService, limit_ms: i64) bool {
        const deadline = core.util_time.nowMs() + limit_ms;
        while (core.util_time.nowMs() < deadline) {
            if (self.finished.load(.acquire)) return true;
            platform.sync.sleepMs(20);
        }
        return self.finished.load(.acquire);
    }

    fn deinit(self: *InProcessService) void {
        if (self.supervisor) |supervisor| {
            supervisor.stop();
            self.thread.?.join();
            supervisor.deinit();
        }
        if (self.config) |*config| config.deinit(self.allocator);
        if (self.staging) |staging| self.allocator.free(staging);
    }
};

/// Sets an environment variable for the test and puts the old value back.
const EnvRestore = struct {
    name: [*:0]const u8,
    old: ?[]u8,

    fn set(allocator: std.mem.Allocator, name: [*:0]const u8, value: ?[*:0]const u8) !EnvRestore {
        const old = if (std.c.getenv(name)) |raw| try allocator.dupe(u8, std.mem.span(raw)) else null;
        if (value) |v| platform.paths.setEnv(name, v) else platform.paths.unsetEnv(name);
        return .{ .name = name, .old = old };
    }

    fn restore(self: *EnvRestore, allocator: std.mem.Allocator) void {
        if (self.old) |old| {
            const z = allocator.dupeZ(u8, old) catch return;
            defer allocator.free(z);
            platform.paths.setEnv(self.name, z.ptr);
            allocator.free(old);
        } else platform.paths.unsetEnv(self.name);
    }
};

test "Kgd: a service of another state root on this install's port is never taken for ours" {
    const a = std.testing.allocator;
    // Another state root's service, on a port this install's configuration
    // also pins: what two state roots provisioned while both services were
    // down used to get, both on 8799.
    var other = (try Harness.start(a, TEST_KEY)) orelse return error.SkipZigTest;
    defer other.deinit();
    const squatted = other.supervisor.port();

    const cli_z = try a.dupeZ(u8, other.cli);
    defer a.free(cli_z);
    const daemon_z = try a.dupeZ(u8, other.daemon);
    defer a.free(daemon_z);
    var env = [_]EnvRestore{
        try EnvRestore.set(a, "METACODES_KG_BIN", cli_z.ptr),
        try EnvRestore.set(a, "METACODES_KGD_BIN", daemon_z.ptr),
        try EnvRestore.set(a, "METACODES_KG_AUTOSTART", null),
        try EnvRestore.set(a, "METACODES_KG_CONFIG", null),
    };
    defer for (&env) |*entry| entry.restore(a);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var installed = try core.kgd_install.run(a, root, .{ .port = squatted });
    defer installed.deinit(a);
    var before = try core.kg_client.KgClient.loadDaemonConfig(a, installed.config_path);
    defer before.deinit();

    // Without a host, the session meets the other service and stops at its key.
    {
        var bare = try core.kg_client.KgClient.init(a, .{ .state_root = root, .domain = "squat-probe", .io = other.io_runtime.io() });
        defer bare.deinit();
        bare.ensureReady();
        try std.testing.expect(!bare.ready);
        try std.testing.expectEqual(core.kg_client.DegradedKind.auth_failed, bare.degradedKind().?);
    }

    // With it, this install moves to a free port with a new key (the old one
    // was presented to the other service) and the same store, and starts its
    // own service there.
    var service = InProcessService{ .allocator = a };
    defer service.deinit();
    const autostart = core.kg_autostart.Autostart.create(a, root) orelse return error.SkipZigTest;
    defer autostart.destroy();
    autostart.launcher = service.launcher();
    var kg = try core.kg_client.KgClient.init(a, .{
        .state_root = root,
        .domain = "squat-probe",
        .io = other.io_runtime.io(),
        .autostart = autostart.hook(),
    });
    defer kg.deinit();
    kg.ensureReady();
    if (!kg.ready) {
        // Name the cause in the CI log: which step gave up, and why.
        std.debug.print("squat test: not ready; launches={d} launch_error={?} degraded={?} detail={s}\n", .{
            service.launches, service.last_error, kg.degradedKind(), kg.detail(),
        });
        return error.TestExpectedReady;
    }
    try std.testing.expectEqual(@as(u32, 1), service.launches);

    var after = try core.kg_client.KgClient.loadDaemonConfig(a, installed.config_path);
    defer after.deinit();
    const moved = core.kgd_install.portOfUrl(after.value.url) orelse return error.TestExpectedPort;
    try std.testing.expect(moved != squatted);
    try std.testing.expectEqual(moved, service.supervisor.?.port());
    try std.testing.expect(!std.mem.eql(u8, before.value.api_key, after.value.api_key));
    try std.testing.expectEqualStrings(before.value.store.?, after.value.store.?);
    try std.testing.expectEqualStrings(before.value.expected_build_id.?, after.value.expected_build_id.?);

    // This install's writes reach its own store; the other service still
    // serves its own key on its own port.
    const task = try kg.createTask("squat probe task", "task");
    _ = try kg.taskStatus(task);
    var other_transport = try other.connect(a, TEST_KEY);
    defer other_transport.deinit();
    try std.testing.expect((try other_transport.ready()).ready);
    // The key the other service saw does not open this install's service.
    const moved_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{moved});
    defer a.free(moved_url);
    var stale = try WebTransport.init(a, .{
        .io = other.io_runtime.io(),
        .url = moved_url,
        .api_key = before.value.api_key,
        .expected_build_id = after.value.expected_build_id.?,
        .expected_schema_digest = "",
    });
    defer stale.deinit();
    try std.testing.expectError(error.AuthenticationFailed, stale.run("store-info", &.{}, false));
}

/// The pin an earlier TinyKG bundle would have left in `daemon.json`: the
/// file is rewritten in place (its mode, 0600, stays).
const stale_build_id = "sha256:" ++ ("0" ** 64);

fn writeStalePin(a: std.mem.Allocator, config_path: []const u8, current: []const u8) !void {
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, config_path, a, .limited(64 << 10));
    defer a.free(text);
    const stale = try std.mem.replaceOwned(u8, a, text, current, stale_build_id);
    defer a.free(stale);
    try std.testing.expect(!std.mem.eql(u8, text, stale));
    var file = try std.Io.Dir.cwd().openFile(std.testing.io, config_path, .{ .mode = .write_only });
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, stale, 0);
    try file.setLength(std.testing.io, stale.len);
}

/// The TinyKG executables the suite staged, as this install's, and nothing in
/// the environment that would make a session leave autostart alone.
fn staleEnv(a: std.mem.Allocator, cli_z: [*:0]const u8, daemon_z: [*:0]const u8) ![7]EnvRestore {
    return .{
        try EnvRestore.set(a, "METACODES_KG_BIN", cli_z),
        try EnvRestore.set(a, "METACODES_KGD_BIN", daemon_z),
        try EnvRestore.set(a, "METACODES_KG_AUTOSTART", null),
        try EnvRestore.set(a, "METACODES_KG_CONFIG", null),
        try EnvRestore.set(a, "METACODES_KG_URL", null),
        try EnvRestore.set(a, "METACODES_KG_API_KEY", null),
        try EnvRestore.set(a, "METACODES_KG_EXPECTED_BUILD_ID", null),
    };
}

test "Kgd: a session holding a stale pin has the host repin this install's service, keeping the key" {
    const a = std.testing.allocator;
    const cli = tinykg_binary.find(a) orelse return error.SkipZigTest;
    defer a.free(cli);
    const daemon = daemonPath(a) orelse return error.SkipZigTest;
    defer a.free(daemon);
    const cli_z = try a.dupeZ(u8, cli);
    defer a.free(cli_z);
    const daemon_z = try a.dupeZ(u8, daemon);
    defer a.free(daemon_z);
    var env = try staleEnv(a, cli_z.ptr, daemon_z.ptr);
    defer for (&env) |*entry| entry.restore(a);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var installed = try core.kgd_install.run(a, root, .{});
    defer installed.deinit(a);
    try writeStalePin(a, installed.config_path, &installed.build_id);
    var before = try core.kg_client.KgClient.loadDaemonConfig(a, installed.config_path);
    defer before.deinit();

    // This install's service, started from the installed binaries.
    var service = InProcessService{ .allocator = a };
    defer service.deinit();
    try service.start(root, null);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();

    // It refuses the stale pin with the error that names this case...
    {
        var stale = try WebTransport.init(a, .{ .io = io_runtime.io(), .url = installed.url, .api_key = before.value.api_key, .expected_build_id = stale_build_id, .expected_schema_digest = "" });
        defer stale.deinit();
        try std.testing.expectError(error.BuildMismatch, stale.run("store-info", &.{}, false));
    }
    // ...and without a host nothing recovers it.
    var bare = try core.kg_client.KgClient.init(a, .{ .state_root = root, .domain = "stale-pin-probe", .io = io_runtime.io() });
    defer bare.deinit();
    bare.ensureReady();
    try std.testing.expect(!bare.ready);
    try std.testing.expectEqual(core.kg_client.DegradedKind.pin_mismatch, bare.degradedKind().?);

    // With the host, the session gets the service repinned to the installed
    // binaries, and nothing else changes: no second service, same key, port
    // and store.
    var unused = InProcessService{ .allocator = a };
    defer unused.deinit();
    const autostart = core.kg_autostart.Autostart.create(a, root) orelse return error.SkipZigTest;
    defer autostart.destroy();
    autostart.launcher = unused.launcher();
    var kg = try core.kg_client.KgClient.init(a, .{ .state_root = root, .domain = "stale-pin-probe", .io = io_runtime.io(), .autostart = autostart.hook() });
    defer kg.deinit();
    kg.ensureReady();
    if (!kg.ready) {
        std.debug.print("stale pin test: not ready; degraded={?} detail={s}\n", .{ kg.degradedKind(), kg.detail() });
        return error.TestExpectedReady;
    }
    try std.testing.expectEqual(@as(u32, 0), unused.launches);
    var after = try core.kg_client.KgClient.loadDaemonConfig(a, installed.config_path);
    defer after.deinit();
    try std.testing.expectEqualStrings(service.supervisor.?.identity.buildId(), after.value.expected_build_id.?);
    try std.testing.expectEqualStrings(before.value.api_key, after.value.api_key);
    try std.testing.expectEqualStrings(before.value.url, after.value.url);
    try std.testing.expectEqualStrings(before.value.store.?, after.value.store.?);
    const task = try kg.createTask("stale pin probe task", "task");
    _ = try kg.taskStatus(task);

    // The session that degraded before the repin, still holding the old pin,
    // recovers on its next probe: it reads the repinned file, no host needed.
    try std.testing.expect(bare.retryReadyNow());
    _ = try bare.taskStatus(task);
}

test "Kgd: the host pins the installed binaries before it starts the service, so a session never meets the stale pin" {
    const a = std.testing.allocator;
    const cli = tinykg_binary.find(a) orelse return error.SkipZigTest;
    defer a.free(cli);
    const daemon = daemonPath(a) orelse return error.SkipZigTest;
    defer a.free(daemon);
    const cli_z = try a.dupeZ(u8, cli);
    defer a.free(cli_z);
    const daemon_z = try a.dupeZ(u8, daemon);
    defer a.free(daemon_z);
    var env = try staleEnv(a, cli_z.ptr, daemon_z.ptr);
    defer for (&env) |*entry| entry.restore(a);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var installed = try core.kgd_install.run(a, root, .{});
    defer installed.deinit(a);
    // An update changed the binaries, then the machine restarted: a stale
    // pin, and nothing listening.
    try writeStalePin(a, installed.config_path, &installed.build_id);
    var before = try core.kg_client.KgClient.loadDaemonConfig(a, installed.config_path);
    defer before.deinit();

    var service = InProcessService{ .allocator = a };
    defer service.deinit();
    const autostart = core.kg_autostart.Autostart.create(a, root) orelse return error.SkipZigTest;
    defer autostart.destroy();
    autostart.launcher = service.launcher();
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var kg = try core.kg_client.KgClient.init(a, .{ .state_root = root, .domain = "stale-pin-start", .io = io_runtime.io(), .autostart = autostart.hook() });
    defer kg.deinit();
    kg.ensureReady();
    if (!kg.ready) {
        std.debug.print("stale pin start test: not ready; launches={d} launch_error={?} degraded={?} detail={s}\n", .{ service.launches, service.last_error, kg.degradedKind(), kg.detail() });
        return error.TestExpectedReady;
    }
    try std.testing.expectEqual(@as(u32, 1), service.launches);
    var after = try core.kg_client.KgClient.loadDaemonConfig(a, installed.config_path);
    defer after.deinit();
    try std.testing.expectEqualStrings(service.supervisor.?.identity.buildId(), after.value.expected_build_id.?);
    try std.testing.expectEqualStrings(before.value.api_key, after.value.api_key);
    try std.testing.expectEqualStrings(before.value.url, after.value.url);
}

test "Kgd: a stale pin in a METACODES_KG_CONFIG file is reported, never rewritten" {
    const a = std.testing.allocator;
    const cli = tinykg_binary.find(a) orelse return error.SkipZigTest;
    defer a.free(cli);
    const daemon = daemonPath(a) orelse return error.SkipZigTest;
    defer a.free(daemon);
    const cli_z = try a.dupeZ(u8, cli);
    defer a.free(cli_z);
    const daemon_z = try a.dupeZ(u8, daemon);
    defer a.free(daemon_z);
    var env = try staleEnv(a, cli_z.ptr, daemon_z.ptr);
    defer for (&env) |*entry| entry.restore(a);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const config_path = try std.fmt.allocPrint(a, "{s}/operator.json", .{root});
    defer a.free(config_path);
    var installed = try core.kgd_install.run(a, root, .{ .config_path = config_path });
    defer installed.deinit(a);
    try writeStalePin(a, config_path, &installed.build_id);
    const config_z = try a.dupeZ(u8, config_path);
    defer a.free(config_z);
    var named = try EnvRestore.set(a, "METACODES_KG_CONFIG", config_z.ptr);
    defer named.restore(a);
    const written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, config_path, a, .limited(64 << 10));
    defer a.free(written);

    var service = InProcessService{ .allocator = a };
    defer service.deinit();
    try service.start(root, config_path);
    var unused = InProcessService{ .allocator = a };
    defer unused.deinit();
    const autostart = core.kg_autostart.Autostart.create(a, root) orelse return error.SkipZigTest;
    defer autostart.destroy();
    autostart.launcher = unused.launcher();
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var kg = try core.kg_client.KgClient.init(a, .{ .state_root = root, .domain = "stale-pin-named", .io = io_runtime.io(), .autostart = autostart.hook() });
    defer kg.deinit();
    kg.ensureReady();
    try std.testing.expect(!kg.ready);
    try std.testing.expectEqual(core.kg_client.DegradedKind.pin_mismatch, kg.degradedKind().?);
    try std.testing.expectEqual(@as(u32, 0), unused.launches);
    const now = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, config_path, a, .limited(64 << 10));
    defer a.free(now);
    try std.testing.expectEqualStrings(written, now);
}

const WatchedChange = enum { configuration, store, tinykg, service_executable };

fn expectServiceNotices(change: WatchedChange) !void {
    const a = std.testing.allocator;
    const cli = tinykg_binary.find(a) orelse return error.SkipZigTest;
    defer a.free(cli);
    const daemon = daemonPath(a) orelse return error.SkipZigTest;
    defer a.free(daemon);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const exe_suffix = if (@import("builtin").os.tag == .windows) ".exe" else "";
    try std.Io.Dir.cwd().copyFile(cli, tmp.dir, "tinykg" ++ exe_suffix, std.testing.io, .{});
    const cli_copy = try std.fmt.allocPrintSentinel(a, "{s}/tinykg{s}", .{ root, exe_suffix }, 0);
    defer a.free(cli_copy);
    const daemon_z = try a.dupeZ(u8, daemon);
    defer a.free(daemon_z);
    var env = try staleEnv(a, cli_copy.ptr, daemon_z.ptr);
    defer for (&env) |*entry| entry.restore(a);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "service-exe", .data = "first build\n" });
    const service_exe = try std.fmt.allocPrint(a, "{s}/service-exe", .{root});
    defer a.free(service_exe);

    var installed = try core.kgd_install.run(a, root, .{});
    defer installed.deinit(a);
    var service = InProcessService{ .allocator = a, .watch_interval_ms = 100, .service_executable = service_exe };
    defer service.deinit();
    try service.start(root, null);
    try std.testing.expect(!service.exitedWithin(300));

    const expected: core.kgd_server.WorldChange = switch (change) {
        .configuration => blk: {
            try std.Io.Dir.cwd().deleteFile(std.testing.io, installed.config_path);
            break :blk .path_gone;
        },
        .store => blk: {
            std.Io.Dir.cwd().deleteTree(std.testing.io, service.config.?.store_path) catch |err| {
                if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
                return err;
            };
            break :blk .path_gone;
        },
        .tinykg => blk: {
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "tinykg.next", .data = "another build\n" });
            try tmp.dir.rename("tinykg.next", tmp.dir, "tinykg" ++ exe_suffix, std.testing.io);
            break :blk .executable_changed;
        },
        .service_executable => blk: {
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "service-exe.next", .data = "second build\n" });
            try tmp.dir.rename("service-exe.next", tmp.dir, "service-exe", std.testing.io);
            break :blk .executable_changed;
        },
    };
    if (!service.exitedWithin(5_000)) return error.TestExpectedServiceExit;
    try std.testing.expectEqual(@as(?core.kgd_server.WorldChange, expected), service.supervisor.?.worldChanged());
}

test "Kgd: `metacodes kgd` stops once the daemon.json it serves is gone" {
    try expectServiceNotices(.configuration);
}

test "Kgd: `metacodes kgd` stops once the store it serves is gone" {
    try expectServiceNotices(.store);
}

test "Kgd: `metacodes kgd` stops once the TinyKG binaries it runs are replaced" {
    try expectServiceNotices(.tinykg);
}

test "Kgd: `metacodes kgd` stops once its own executable is replaced" {
    try expectServiceNotices(.service_executable);
}
