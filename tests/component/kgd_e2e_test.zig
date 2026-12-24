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
const core = @import("test_core");
const platform = @import("platform");
const pfs = platform.fs;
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

test "Kgd: the Metacodes client reaches the Metacodes service and reads the store" {
    const a = std.testing.allocator;
    var harness = (try Harness.start(a, TEST_KEY)) orelse return error.SkipZigTest;
    defer harness.deinit();

    var transport = try harness.connect(a, TEST_KEY);
    defer transport.deinit();

    // store-info is the client's own readiness preflight, envelope and all.
    const info = try transport.run("store-info", &.{}, false);
    defer info.deinit(a);
    try std.testing.expectEqual(@as(i32, 0), info.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, info.stdout, "storage_format_version=3") != null);
    try std.testing.expect(std.mem.indexOf(u8, info.stdout, "schema_version=3") != null);

    const readiness = try transport.ready();
    try std.testing.expect(readiness.ok and readiness.ready and !readiness.degraded);
    try std.testing.expect(readiness.supported);
}

test "Kgd: a write commits and the generation advances" {
    const a = std.testing.allocator;
    var harness = (try Harness.start(a, TEST_KEY)) orelse return error.SkipZigTest;
    defer harness.deinit();

    var transport = try harness.connect(a, TEST_KEY);
    defer transport.deinit();

    const before = try transport.run("store-info", &.{}, false);
    defer before.deinit(a);

    const created = try transport.run("ensure-node", &.{ "observation", "kgd end-to-end probe" }, true);
    defer created.deinit(a);
    try std.testing.expectEqual(@as(i32, 0), created.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, created.stdout, "node ") != null);
    // A durable mutation must be reported as committed, and the client rejects
    // a committed write that did not advance the daemon's generation.
    try std.testing.expectEqual(core.kg_transport.Result.CommitState.committed, created.commit_state);
    try std.testing.expect(created.generation > before.generation);

    // The node is visible to a subsequent read through the same service.
    const found = try transport.run("search", &.{"probe"}, false);
    defer found.deinit(a);
    try std.testing.expectEqual(@as(i32, 0), found.exit_code);
}

test "Kgd: an agent retrieval after a write is served from a rebuilt index" {
    const a = std.testing.allocator;
    var harness = (try Harness.start(a, TEST_KEY)) orelse return error.SkipZigTest;
    defer harness.deinit();

    var transport = try harness.connect(a, TEST_KEY);
    defer transport.deinit();

    // Every committed write leaves the engine's full-text index stale. On a
    // stale index the JSON (agent retrieval) form of `search` plans over an
    // in-memory scan of the whole store, and that scan refuses any node whose
    // text has no tokens (TinyKG text/in_memory_index.zig `doc_len <= 0` ->
    // Unsupported). One such node — punctuation, an empty placeholder — and
    // KgRecall failed after every write until the service rebuilt the index
    // itself. Twice, so a write after a rebuild is covered as well.
    const tokenless = try transport.run("ensure-node", &.{ "observation", "---" }, true);
    defer tokenless.deinit(a);
    try std.testing.expectEqual(core.kg_transport.Result.CommitState.committed, tokenless.commit_state);
    for ([_][]const u8{ "kilo retrieval probe", "lima retrieval probe" }, [_][]const u8{ "kilo", "lima" }) |text, term| {
        const created = try transport.run("ensure-node", &.{ "observation", text }, true);
        defer created.deinit(a);
        try std.testing.expectEqual(core.kg_transport.Result.CommitState.committed, created.commit_state);

        const found = try transport.run("search", &.{ term, "--profile", "agent-memory", "--format", "json", "--include-text", "--limit", "3" }, false);
        defer found.deinit(a);
        try std.testing.expectEqual(@as(i32, 0), found.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, found.stdout, "tinykg-agent-retrieval-v1") != null);
        try std.testing.expect(std.mem.indexOf(u8, found.stdout, text) != null);
    }
}

test "Kgd: declaring a custom type's scope does not fence the session's later writes" {
    const a = std.testing.allocator;
    var harness = (try Harness.start(a, TEST_KEY)) orelse return error.SkipZigTest;
    defer harness.deinit();
    const endpoint = try harness.url(a);
    defer a.free(endpoint);

    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try harness.tmp.dir.realPath(std.testing.io, &root_buffer)];
    var kg = try core.kg_client.KgClient.init(a, .{
        .state_root = root,
        .domain = "scope-probe-project",
        .io = harness.io_runtime.io(),
        .daemon_url = endpoint,
        .daemon_api_key = TEST_KEY,
        .daemon_expected_build_id = harness.supervisor.identity.buildId(),
    });
    defer kg.deinit();
    kg.ensureReady();
    try std.testing.expect(kg.ready);

    // A custom type in project scope makes the client declare that type's
    // scope (`schema-scope --if-absent`). tinykgd answers it with no commit
    // receipt even when it creates the scope node; sent as a fenced write,
    // that read as "may have committed" and refused every later write of the
    // session (`auto-scope custom type ... failed: AmbiguousCommit`).
    _ = try kg.remember(.observation, "first note of a custom type", "scope_probe_type", false);
    try std.testing.expect(kg.transport.daemon.ambiguousRequestId() == null);
    _ = try kg.remember(.observation, "second note after the scope declaration", "scope_probe_type", false);
    _ = try kg.remember(.observation, "a base-type note", "observation", false);
}

test "Kgd: editing a task's text and dependencies does not fence the session's later writes" {
    const a = std.testing.allocator;
    var harness = (try Harness.start(a, TEST_KEY)) orelse return error.SkipZigTest;
    defer harness.deinit();
    const endpoint = try harness.url(a);
    defer a.free(endpoint);

    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try harness.tmp.dir.realPath(std.testing.io, &root_buffer)];
    var kg = try core.kg_client.KgClient.init(a, .{
        .state_root = root,
        .domain = "task-edit-project",
        .io = harness.io_runtime.io(),
        .daemon_url = endpoint,
        .daemon_api_key = TEST_KEY,
        .daemon_expected_build_id = harness.supervisor.identity.buildId(),
    });
    defer kg.deinit();
    kg.ensureReady();
    try std.testing.expect(kg.ready);

    var tasks = core.core_task_store.TaskStore.init(a);
    defer tasks.deinit();
    const ctx = core.tool_context.ToolContext{ .allocator = a, .tasks = &tasks, .kg = &kg, .kg_projects_dir = root };
    var ids: [2]u64 = undefined;
    for (&ids, [_][]const u8{ "first", "second" }) |*id, subject| {
        const args = try std.fmt.allocPrint(a, "{{\"subject\":\"{s}\",\"description\":\"before\"}}", .{subject});
        defer a.free(args);
        const created = try core.task_tools.executeCreate(&ctx, args);
        defer a.free(created);
        const start = (std.mem.indexOf(u8, created, "kg-") orelse return error.NotPersisted) + 3;
        id.* = try std.fmt.parseInt(u64, created[start..std.mem.indexOfScalarPos(u8, created, start, '"').?], 10);
    }
    const service_can_rewrite_text = @import("builtin").os.tag != .windows;
    const rewording = try std.fmt.allocPrint(a, "{{\"taskId\":\"kg-{d}\",\"description\":\"after\"}}", .{ids[1]});
    defer a.free(rewording);
    if (core.task_tools.executeUpdate(&ctx, rewording)) |updated| {
        defer a.free(updated);
        try std.testing.expect(service_can_rewrite_text);
    } else |err| {
        errdefer std.debug.print("task edit refused by the service: {s}\n", .{kg.detail()});
        try std.testing.expect(!service_can_rewrite_text);
        try std.testing.expectEqual(error.KgUpdateFailed, err);
    }
    try std.testing.expect(kg.transport.daemon.ambiguousRequestId() == null);
    const text = try kg.fetchNodeText(ids[1]);
    defer a.free(text);
    try std.testing.expectEqualStrings(if (service_can_rewrite_text) "second\nafter" else "second\nbefore", text);

    const blocking = try std.fmt.allocPrint(a, "{{\"taskId\":\"kg-{d}\",\"addBlockedBy\":[\"kg-{d}\"]}}", .{ ids[1], ids[0] });
    defer a.free(blocking);
    const blocked = try core.task_tools.executeUpdate(&ctx, blocking);
    defer a.free(blocked);
    try std.testing.expect(kg.transport.daemon.ambiguousRequestId() == null);
    try std.testing.expect(try kg.taskReadiness(ids[1]) != .ready);
    try kg.closeTask(ids[0], "done");
    try std.testing.expectEqual(.ready, try kg.taskReadiness(ids[1]));
}

/// Test stand-in for the host's `KgClient.Autostart`: brings the harness's
/// service back on the port the client is configured with.
const Restarter = struct {
    harness: *Harness,
    port: u16,
    calls: u32 = 0,
    /// `util_time.nowMs()` when the client first asked.
    first_call_ms: i64 = 0,

    fn hook(self: *Restarter) core.kg_client.KgClient.Autostart {
        return .{ .ctx = self, .start = start };
    }

    fn start(ctx: *anyopaque, reason: core.kg_client.KgClient.StartReason) bool {
        _ = reason;
        const self: *Restarter = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.first_call_ms == 0) self.first_call_ms = core.util_time.nowMs();
        const h = self.harness;
        const supervisor = Supervisor.start(h.allocator, .{
            .store_path = h.store,
            .cli_path = h.cli,
            .daemon_path = h.daemon,
            .api_key = TEST_KEY,
            .port = self.port,
            .staging_dir = h.staging,
        }) catch return false;
        const thread = std.Thread.spawn(.{}, Supervisor.serveForever, .{supervisor}) catch {
            supervisor.deinit();
            return false;
        };
        h.supervisor = supervisor;
        h.thread = thread;
        h.stopped = false;
        return true;
    }
};

test "Kgd: a session that finds its service down has the host start it, then works" {
    const a = std.testing.allocator;
    var harness = (try Harness.start(a, TEST_KEY)) orelse return error.SkipZigTest;
    defer harness.deinit();
    const endpoint = try harness.url(a);
    defer a.free(endpoint);
    var build_id_buf: [80]u8 = undefined;
    const build_id = try std.fmt.bufPrint(&build_id_buf, "{s}", .{harness.supervisor.identity.buildId()});
    const port = harness.supervisor.port();
    // Configured, but nothing listens: a reboot, or a first session.
    harness.stopService();

    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try harness.tmp.dir.realPath(std.testing.io, &root_buffer)];
    var restarter = Restarter{ .harness = &harness, .port = port };
    var kg = try core.kg_client.KgClient.init(a, .{
        .state_root = root,
        .domain = "autostart-probe-project",
        .io = harness.io_runtime.io(),
        .daemon_url = endpoint,
        .daemon_api_key = TEST_KEY,
        .daemon_expected_build_id = build_id,
        .autostart = restarter.hook(),
    });
    defer kg.deinit();
    const began_ms = core.util_time.nowMs();
    kg.ensureReady();
    try std.testing.expectEqual(@as(u32, 1), restarter.calls);
    // The host is asked before the client spends anything on a service that
    // is not there. On Windows a refused loopback connect takes ~2 s and a
    // read is tried twice, so asking only after store-info failed cost 4 s.
    try std.testing.expect(restarter.first_call_ms - began_ms < 1_000);
    try std.testing.expect(kg.ready);
    const task = try kg.createTask("autostart probe task", "task");
    _ = try kg.taskStatus(task);
    try std.testing.expectEqual(@as(u32, 1), restarter.calls); // up: no second start

    // Without a host hook the same situation degrades, as before.
    var bare = try core.kg_client.KgClient.init(a, .{
        .state_root = root,
        .domain = "autostart-probe-project",
        .io = harness.io_runtime.io(),
        .daemon_url = "http://127.0.0.1:1",
        .daemon_api_key = TEST_KEY,
        .daemon_expected_build_id = build_id,
    });
    defer bare.deinit();
    bare.ensureReady();
    try std.testing.expect(!bare.ready);
    try std.testing.expectEqual(core.kg_client.DegradedKind.daemon_unreachable, bare.degradedKind().?);
}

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

test "Kgd: a service that cannot read its store fails to start without leaking" {
    // The failure path autostart's launcher meets when tinykgd cannot serve the
    // store: the supervisor must stop the bridge it moved into itself, read
    // buffer included (std.testing.allocator reports the leak otherwise).
    const a = std.testing.allocator;
    const cli = tinykg_binary.find(a) orelse return error.SkipZigTest;
    defer a.free(cli);
    const daemon = daemonPath(a) orelse return error.SkipZigTest;
    defer a.free(daemon);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    // A directory that is not a store: tinykgd starts and answers store-info
    // with a failure, so the bridge has read a response before start gives up.
    const store = try std.fmt.allocPrint(a, "{s}/not-a-store.kg.v2", .{root});
    defer a.free(store);
    try tmp.dir.createDirPath(std.testing.io, "not-a-store.kg.v2");
    const staging = try std.fmt.allocPrint(a, "{s}/kg/import", .{root});
    defer a.free(staging);
    const started = Supervisor.start(a, .{
        .store_path = store,
        .cli_path = cli,
        .daemon_path = daemon,
        .api_key = TEST_KEY,
        .port = 0,
        .staging_dir = staging,
    });
    if (started) |supervisor| {
        supervisor.deinit();
        return error.TestExpectedStartFailure;
    } else |_| {}
}

test "Kgd: a client that connects and closes without a request does not stall the next" {
    // Autostart's readiness probe does exactly this. On Windows the service
    // missed that close and held its single thread for the whole 30 s request
    // deadline, so a session that started the service waited that long for its
    // first answer. `ready` gives up after 2 s.
    const a = std.testing.allocator;
    var harness = (try Harness.start(a, TEST_KEY)) orelse return error.SkipZigTest;
    defer harness.deinit();
    const probe = try platform.net.connectLoopback(harness.supervisor.port());
    platform.net.closeSocket(probe);

    var transport = try harness.connect(a, TEST_KEY);
    defer transport.deinit();
    const readiness = try transport.ready();
    try std.testing.expect(readiness.ready);
}

test "Kgd: the service refuses a wrong key and an undeclared capability" {
    const a = std.testing.allocator;
    var harness = (try Harness.start(a, TEST_KEY)) orelse return error.SkipZigTest;
    defer harness.deinit();

    var wrong = try harness.connect(a, "f" ** 64);
    defer wrong.deinit();
    try std.testing.expectError(error.AuthenticationFailed, wrong.run("store-info", &.{}, false));

    // `ontology-rule-snapshot` requires a capability this engine build does not
    // declare; the service must refuse rather than answer without it.
    var transport = try harness.connect(a, TEST_KEY);
    defer transport.deinit();
    if (harness.supervisor.identity.declares("tinykg-ontology-rule-snapshot-v1")) return;
    try std.testing.expectError(error.InvalidResponse, transport.run("ontology-rule-snapshot", &.{}, false));
}

test "Kgd: a planted symlink cannot capture a markdown import" {
    // The attack plants a POSIX symlink (`std.c.symlink`); Windows has no such
    // call, and creating a symbolic link there needs a privilege a test runner
    // cannot assume.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var harness = (try Harness.start(a, TEST_KEY)) orelse return error.SkipZigTest;
    defer harness.deinit();

    // The staging name is the client's sourceKey, which is predictable, and a
    // store can live in a shared directory. Someone leaves a link there first.
    const staging_dir = try a.dupe(u8, harness.staging);
    defer a.free(staging_dir);
    try core.util_fs.mkdirParents(staging_dir);
    const victim = try std.fmt.allocPrintSentinel(a, "{s}/victim", .{staging_dir}, 0);
    defer a.free(victim);
    const planted = try std.fmt.allocPrintSentinel(a, "{s}/0123456789abcdef.md", .{staging_dir}, 0);
    defer a.free(planted);
    {
        const fd = pfs.open(victim.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(fd >= 0);
        try std.testing.expectEqual(@as(isize, 9), pfs.write(fd, "untouched"));
        _ = pfs.close(fd);
    }
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(victim.ptr, planted.ptr));

    var transport = try harness.connect(a, TEST_KEY);
    defer transport.deinit();
    // The import itself may fail on the engine side; what must not happen is
    // the victim file being written through the link.
    const result = transport.importMarkdown("# imported\n", 0x0123456789abcdef, null);
    if (result) |ok| {
        var owned = ok;
        owned.deinit(a);
    } else |_| {}

    const after = @import("test_core").swarm_team.readFileAlloc(a, std.mem.span(victim.ptr)).?;
    defer a.free(after);
    try std.testing.expectEqualStrings("untouched", after);
}

test "Kgd: install writes a configuration this service can be started from" {
    const a = std.testing.allocator;
    const cli = tinykg_binary.find(a) orelse return error.SkipZigTest;
    defer a.free(cli);
    const daemon = daemonPath(a) orelse return error.SkipZigTest;
    defer a.free(daemon);
    // `kg install` resolves the executables the way a real installation does.
    // A test binary has no staged bundle beside it, so point the documented
    // overrides at the ones the build staged for the suite.
    const cli_z = try a.dupeZ(u8, cli);
    defer a.free(cli_z);
    const daemon_z = try a.dupeZ(u8, daemon);
    defer a.free(daemon_z);
    platform.paths.setEnv("METACODES_KG_BIN", cli_z.ptr);
    defer platform.paths.unsetEnv("METACODES_KG_BIN");
    platform.paths.setEnv("METACODES_KGD_BIN", daemon_z.ptr);
    defer platform.paths.unsetEnv("METACODES_KGD_BIN");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const home = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];

    // No --port: the configuration's own preferred port when it is free, not
    // one fixed default every state root on the machine would reach for.
    const config_path = try core.kg_client.KgClient.resolveDaemonConfigPath(a, home);
    defer a.free(config_path);
    const preferred = core.kgd_install.preferredPort(config_path);
    const preferred_free = if (platform.net.listenLoopback(preferred, 1)) |probe| blk: {
        platform.net.closeSocket(probe.sock);
        break :blk true;
    } else |_| false;
    var outcome = try core.kgd_install.run(a, home, .{});
    defer outcome.deinit(a);
    if (preferred_free) try std.testing.expectEqual(preferred, core.kgd_install.portOfUrl(outcome.url).?);
    try std.testing.expect(outcome.created_store);
    try std.testing.expect(!outcome.reused_api_key);
    try std.testing.expect(std.mem.startsWith(u8, &outcome.build_id, "sha256:"));

    // The store the install created is a real one, and the build id it wrote is
    // the one the service computes from the same executables.
    const store_z = try a.dupeZ(u8, outcome.store_path);
    defer a.free(store_z);
    try std.testing.expect(pfs.exists(store_z.ptr));

    // A second install keeps the key so sessions holding it keep working.
    var again = try core.kgd_install.run(a, home, .{});
    defer again.deinit(a);
    try std.testing.expect(again.reused_api_key);
    try std.testing.expect(!again.created_store);
    try std.testing.expectEqualStrings(&outcome.build_id, &again.build_id);
    // and, with no --port, keeps the port it was installed with.
    try std.testing.expectEqualStrings(outcome.url, again.url);
}

test "Kgd: what install wrote is what the service starts from" {
    const a = std.testing.allocator;
    const cli = tinykg_binary.find(a) orelse return error.SkipZigTest;
    defer a.free(cli);
    const daemon = daemonPath(a) orelse return error.SkipZigTest;
    defer a.free(daemon);
    const cli_z = try a.dupeZ(u8, cli);
    defer a.free(cli_z);
    const daemon_z = try a.dupeZ(u8, daemon);
    defer a.free(daemon_z);
    platform.paths.setEnv("METACODES_KG_BIN", cli_z.ptr);
    defer platform.paths.unsetEnv("METACODES_KG_BIN");
    platform.paths.setEnv("METACODES_KGD_BIN", daemon_z.ptr);
    defer platform.paths.unsetEnv("METACODES_KGD_BIN");
    platform.paths.unsetEnv("METACODES_KG_CONFIG");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const home = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];

    // An isolated second world: its own configuration, store and port, with
    // nothing under the default path touched.
    const config_path = try std.fmt.allocPrint(a, "{s}/isolated.json", .{home});
    defer a.free(config_path);
    const store_path = try std.fmt.allocPrint(a, "{s}/isolated.kg.v2", .{home});
    defer a.free(store_path);
    var outcome = try core.kgd_install.run(a, home, .{
        .config_path = config_path,
        .store_path = store_path,
        .port = 8912,
    });
    defer outcome.deinit(a);

    // The handoff: `metacodes kgd` must resolve exactly what install wrote,
    // including the store, which no other file records.
    var config = try core.kgd_runtime_exports.loadConfig(a, home, .{ .config_path = config_path });
    defer config.deinit(a);
    try std.testing.expectEqualStrings(store_path, config.store_path);
    try std.testing.expectEqualStrings(config_path, config.config_path);
    try std.testing.expectEqual(@as(u16, 8912), config.port);
    try std.testing.expectEqual(@as(usize, 64), config.api_key.len);

    // METACODES_KG_CONFIG selects the same file for the service as for a session.
    const config_z = try a.dupeZ(u8, config_path);
    defer a.free(config_z);
    platform.paths.setEnv("METACODES_KG_CONFIG", config_z.ptr);
    defer platform.paths.unsetEnv("METACODES_KG_CONFIG");
    var from_env = try core.kgd_runtime_exports.loadConfig(a, home, .{});
    defer from_env.deinit(a);
    try std.testing.expectEqualStrings(store_path, from_env.store_path);
    try std.testing.expectEqual(@as(u16, 8912), from_env.port);

    // A --store flag still wins for one run.
    var overridden = try core.kgd_runtime_exports.loadConfig(a, home, .{ .store_override = "/tmp/other-store" });
    defer overridden.deinit(a);
    try std.testing.expectEqualStrings("/tmp/other-store", overridden.store_path);

    // The handoff is only real if a service actually starts from it: the store
    // install created, the key it generated, the executables it resolved.
    const handoff_staging = try std.fmt.allocPrint(a, "{s}/.metacodes/kg/import", .{home});
    defer a.free(handoff_staging);
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const supervisor = try Supervisor.start(a, .{
        .store_path = config.store_path,
        .cli_path = config.cli_path,
        .daemon_path = config.daemon_path,
        .api_key = config.api_key,
        // The configured port is asserted above; binding zero here keeps the
        // test from fighting whatever else is listening on this machine.
        .port = 0,
        // Staging is anchored under this test's home, the way the service
        // anchors it under the user's.
        .staging_dir = handoff_staging,
    });
    const thread = try std.Thread.spawn(.{}, Supervisor.serveForever, .{supervisor});
    defer {
        supervisor.stop();
        thread.join();
        supervisor.deinit();
    }
    const endpoint = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{supervisor.port()});
    defer a.free(endpoint);
    var transport = try WebTransport.init(a, .{
        .io = io_runtime.io(),
        .url = endpoint,
        .api_key = config.api_key,
        .expected_build_id = &outcome.build_id,
        .expected_schema_digest = "",
    });
    defer transport.deinit();
    // The build id install wrote is the one the service reports, which is what
    // a session pins; a mismatch here is what every degraded session looked like.
    const info = try transport.run("store-info", &.{}, false);
    defer info.deinit(a);
    try std.testing.expectEqual(@as(i32, 0), info.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, info.stdout, "storage_format_version=3") != null);

    // A configuration the client would refuse must not start a service either.
    // Group/other mode bits are what make it unsafe, and the client checks them
    // on POSIX only (`KgClient.readDaemonConfig`): Windows files have none.
    if (@import("builtin").os.tag == .windows) return;
    const config_c = try a.dupeZ(u8, config_path);
    defer a.free(config_c);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(config_c.ptr, 0o644));
    try std.testing.expectError(error.ConfigUnsafe, core.kgd_runtime_exports.loadConfig(a, home, .{ .config_path = config_path }));
}

// ── a stale pin (doc/TINYKG_INTEGRATION.md "A stale pin") ─────────────────────

/// The pin an earlier TinyKG bundle would have left in `daemon.json`: the
/// file is rewritten in place (its mode, 0600, stays).
const stale_build_id = "sha256:" ++ ("0" ** 64);

test "Kgd: a client given its service explicitly keeps it when the pin is stale" {
    // Its options are not retained, so re-reading configuration would swap
    // the caller's service for whatever the environment and files name.
    const a = std.testing.allocator;
    var harness = (try Harness.start(a, TEST_KEY)) orelse return error.SkipZigTest;
    defer harness.deinit();
    const endpoint = try harness.url(a);
    defer a.free(endpoint);
    var env = [_]EnvRestore{
        try EnvRestore.set(a, "METACODES_KG_CONFIG", null),
        try EnvRestore.set(a, "METACODES_KG_URL", null),
        try EnvRestore.set(a, "METACODES_KG_API_KEY", null),
        try EnvRestore.set(a, "METACODES_KG_EXPECTED_BUILD_ID", null),
    };
    defer for (&env) |*entry| entry.restore(a);
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try harness.tmp.dir.realPath(std.testing.io, &root_buffer)];
    var kg = try core.kg_client.KgClient.init(a, .{
        .state_root = root,
        .domain = "explicit-stale-pin",
        .io = harness.io_runtime.io(),
        .daemon_url = endpoint,
        .daemon_api_key = TEST_KEY,
        .daemon_expected_build_id = stale_build_id,
    });
    defer kg.deinit();
    kg.ensureReady();
    try std.testing.expect(!kg.ready);
    try std.testing.expectEqual(core.kg_client.DegradedKind.pin_mismatch, kg.degradedKind().?);
    try std.testing.expect(kg.retryReadyNow() == false);
    try std.testing.expectEqual(core.kg_client.DegradedKind.pin_mismatch, kg.degradedKind().?);
}

const WatchedService = struct {
    tmp: std.testing.TmpDir,
    allocator: std.mem.Allocator,
    cli: []u8,
    daemon: []u8,
    store: []u8,
    staging: []u8,
    config: []u8,
    executable: []u8,
    guarded: [:0]u8,
    required_paths: [][]const u8,
    executables: [][]const u8,
    supervisor: *Supervisor,
    daemon_pid: if (@import("builtin").os.tag == .windows) void else std.c.pid_t,
    thread: std.Thread,
    finished: *std.atomic.Value(bool),
    torn_down: bool = false,

    fn serve(supervisor: *Supervisor, finished: *std.atomic.Value(bool)) void {
        supervisor.serveForever();
        finished.store(true, .release);
    }

    fn start(allocator: std.mem.Allocator, interval_ms: u32, guarded_at_start: bool) !?*WatchedService {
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
        const staging = try std.fmt.allocPrint(allocator, "{s}/kg/import", .{root});
        errdefer allocator.free(staging);
        try tmp.dir.createDirPath(std.testing.io, "guarded");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "guarded/daemon.json", .data = "{}\n" });
        const config = try std.fmt.allocPrint(allocator, "{s}/guarded/daemon.json", .{root});
        errdefer allocator.free(config);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "guarded/service-exe", .data = "first build\n" });
        const executable = try std.fmt.allocPrint(allocator, "{s}/guarded/service-exe", .{root});
        errdefer allocator.free(executable);
        const guarded = try std.fmt.allocPrintSentinel(allocator, "{s}/guarded", .{root}, 0);
        errdefer allocator.free(guarded);
        if (guarded_at_start) _ = pfs.chmod(guarded.ptr, 0);
        errdefer _ = pfs.chmod(guarded.ptr, 0o700);

        const required_paths = try allocator.alloc([]const u8, 2);
        errdefer allocator.free(required_paths);
        required_paths[0] = config;
        required_paths[1] = store;
        const executables = try allocator.alloc([]const u8, 1);
        errdefer allocator.free(executables);
        executables[0] = executable;
        const finished = try allocator.create(std.atomic.Value(bool));
        errdefer allocator.destroy(finished);
        finished.* = std.atomic.Value(bool).init(false);

        const supervisor = try Supervisor.start(allocator, .{
            .store_path = store,
            .cli_path = cli,
            .daemon_path = daemon,
            .api_key = TEST_KEY,
            .port = 0,
            .staging_dir = staging,
            .watch = .{ .required_paths = required_paths, .executables = executables, .interval_ms = interval_ms },
        });
        errdefer supervisor.deinit();
        const thread = try std.Thread.spawn(.{}, serve, .{ supervisor, finished });
        const self = try allocator.create(WatchedService);
        self.* = .{
            .tmp = tmp,
            .allocator = allocator,
            .cli = cli,
            .daemon = daemon,
            .store = store,
            .staging = staging,
            .config = config,
            .executable = executable,
            .guarded = guarded,
            .required_paths = required_paths,
            .executables = executables,
            .supervisor = supervisor,
            .daemon_pid = if (@import("builtin").os.tag == .windows) {} else supervisor.bridge.transport.child.proc,
            .thread = thread,
            .finished = finished,
        };
        return self;
    }

    fn exitedWithin(self: *WatchedService, limit_ms: i64) bool {
        const deadline = core.util_time.nowMs() + limit_ms;
        while (core.util_time.nowMs() < deadline) {
            if (self.finished.load(.acquire)) return true;
            platform.sync.sleepMs(20);
        }
        return self.finished.load(.acquire);
    }

    fn tearDown(self: *WatchedService) void {
        if (self.torn_down) return;
        self.supervisor.stop();
        self.thread.join();
        self.supervisor.deinit();
        self.torn_down = true;
    }

    fn daemonGone(self: *const WatchedService) bool {
        if (@import("builtin").os.tag == .windows) return true;
        return !platform.process_scan.alive(@intCast(self.daemon_pid));
    }

    fn setGuarded(self: *WatchedService, readable: bool) !void {
        if (pfs.chmod(self.guarded.ptr, if (readable) 0o700 else 0) != 0) return error.ChmodFailed;
    }

    fn deinit(self: *WatchedService) void {
        self.tearDown();
        _ = pfs.chmod(self.guarded.ptr, 0o700);
        const allocator = self.allocator;
        allocator.free(self.guarded);
        allocator.destroy(self.finished);
        allocator.free(self.executables);
        allocator.free(self.required_paths);
        allocator.free(self.executable);
        allocator.free(self.config);
        allocator.free(self.staging);
        allocator.free(self.store);
        allocator.free(self.daemon);
        allocator.free(self.cli);
        self.tmp.cleanup();
        allocator.destroy(self);
    }
};

const WATCH_TEST_INTERVAL_MS: u32 = 100;
const WATCH_TEST_LIMIT_MS: i64 = 5_000;

fn expectWorldChange(service: *WatchedService, expected: core.kgd_server.WorldChange) !void {
    if (!service.exitedWithin(WATCH_TEST_LIMIT_MS)) return error.TestExpectedServiceExit;
    try std.testing.expectEqual(@as(?core.kgd_server.WorldChange, expected), service.supervisor.worldChanged());
    try std.testing.expect(!service.supervisor.daemonWedged());
    service.tearDown();
    try std.testing.expect(service.daemonGone());
}

test "Kgd: the service exits within its check interval once its configuration is gone, and takes tinykgd with it" {
    const service = (try WatchedService.start(std.testing.allocator, WATCH_TEST_INTERVAL_MS, false)) orelse return error.SkipZigTest;
    defer service.deinit();
    try service.tmp.dir.deleteFile(std.testing.io, "guarded/daemon.json");
    try expectWorldChange(service, .path_gone);
}

test "Kgd: the service exits within its check interval once its store is gone" {
    const service = (try WatchedService.start(std.testing.allocator, WATCH_TEST_INTERVAL_MS, false)) orelse return error.SkipZigTest;
    defer service.deinit();
    service.tmp.dir.deleteTree(std.testing.io, "store.kg.v2") catch |err| {
        if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
        return err;
    };
    try expectWorldChange(service, .path_gone);
}

test "Kgd: the service exits within its check interval once its executable is replaced" {
    const service = (try WatchedService.start(std.testing.allocator, WATCH_TEST_INTERVAL_MS, false)) orelse return error.SkipZigTest;
    defer service.deinit();
    try service.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "guarded/service-exe.next", .data = "second build\n" });
    try service.tmp.dir.rename("guarded/service-exe.next", service.tmp.dir, "guarded/service-exe", std.testing.io);
    try expectWorldChange(service, .executable_changed);
}

test "Kgd: the service exits within its check interval once its executable is deleted" {
    const service = (try WatchedService.start(std.testing.allocator, WATCH_TEST_INTERVAL_MS, false)) orelse return error.SkipZigTest;
    defer service.deinit();
    try service.tmp.dir.deleteFile(std.testing.io, "guarded/service-exe");
    try expectWorldChange(service, .executable_changed);
}

test "Kgd: a service whose files stay in place keeps serving across many checks" {
    const a = std.testing.allocator;
    const service = (try WatchedService.start(a, 20, false)) orelse return error.SkipZigTest;
    defer service.deinit();
    try std.testing.expect(!service.exitedWithin(1_000));

    var io_runtime = platform.signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const endpoint = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{service.supervisor.port()});
    defer a.free(endpoint);
    var transport = try WebTransport.init(a, .{
        .io = io_runtime.io(),
        .url = endpoint,
        .api_key = TEST_KEY,
        .expected_build_id = service.supervisor.identity.buildId(),
        .expected_schema_digest = "",
    });
    defer transport.deinit();
    const created = try transport.run("ensure-node", &.{ "observation", "watched service probe" }, true);
    defer created.deinit(a);
    try std.testing.expectEqual(@as(i32, 0), created.exit_code);
    try std.testing.expect(!service.finished.load(.acquire));
}

test "Kgd: a service that cannot look at its files keeps serving, and notices a replaced executable once it can again" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const service = (try WatchedService.start(std.testing.allocator, WATCH_TEST_INTERVAL_MS, true)) orelse return error.SkipZigTest;
    defer service.deinit();
    try std.testing.expect(!service.exitedWithin(10 * WATCH_TEST_INTERVAL_MS));

    try service.setGuarded(true);
    try std.testing.expect(!service.exitedWithin(5 * WATCH_TEST_INTERVAL_MS));
    try service.setGuarded(false);
    try std.testing.expect(!service.exitedWithin(5 * WATCH_TEST_INTERVAL_MS));
    try service.setGuarded(true);

    try service.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "guarded/service-exe.next", .data = "second build\n" });
    try service.tmp.dir.rename("guarded/service-exe.next", service.tmp.dir, "guarded/service-exe", std.testing.io);
    try expectWorldChange(service, .executable_changed);
}
