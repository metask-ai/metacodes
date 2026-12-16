//! L2: MCP servers connect in the background of the interactive REPL without
//! changing a single byte a provider sees (`Config.mcp_connect`).
//!
//!   - REPL (`.first_request`): App.init returns while a server is still
//!     connecting; the REPL joins it before it assembles its first request,
//!     and that request is the one a synchronous start sends (system prompt,
//!     tools and messages byte for byte), with the server's tools in it.
//!   - Every other frontend (`.app_init`: headless, daemon, web, teammate,
//!     dumps) still has every server registered when App.init returns.
//!   - A `/model` switch made before the join is what the prompt names, as it
//!     is after a synchronous start.
//!   - Leaving while a server connects interrupts the handshake and reaps the
//!     server process.
//!   - A server that answers 401 is reported as needing authentication.
//!
//! The mock MCP server starts behind a shell that waits for a gate file and
//! then `exec`s it (same pid), so "still connecting" is a state the test
//! controls, not a timing guess. (The mock itself is a pinned evaluation
//! fixture; the wrapper keeps it unchanged.)

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const App = @import("metacodes-runner").app_root.App;
const startup = @import("metacodes-runner").startup;
const headless = @import("metacodes-runner").headless;
const core = @import("test_core");
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;
const psync = @import("platform").sync;
const process = @import("platform").process;

const REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const MOCK_MCP = "zig-out/bin/mock_mcp_server";
/// A tool the mock lists; it reaches the provider as `mcp__gate__echo`.
const GATE_TOOL = "mcp__gate__echo";
const PROMPT = "hello from the prompt\n";

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try std.testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            std.testing.allocator.free(previous);
        } else ppaths.unsetEnv(self.name);
    }
};

/// A temporary HOME with the environment a test session needs (no catalog
/// probe, no TinyKG service, no host Codex configuration). Initialized in
/// place: the guards restore the environment in `deinit`.
const Workspace = struct {
    tmp: std.testing.TmpDir,
    root_buffer: [std.fs.max_path_bytes]u8,
    root: []const u8,
    guards: [4]EnvGuard,

    fn init(self: *Workspace) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const len = try self.tmp.dir.realPath(std.testing.io, &self.root_buffer);
        self.root = self.root_buffer[0..len];
        try self.tmp.dir.createDirPath(std.testing.io, ".metacodes");
        const home_z = try std.testing.allocator.dupeZ(u8, self.root);
        defer std.testing.allocator.free(home_z);
        self.guards = .{
            try EnvGuard.set("HOME", home_z.ptr),
            try EnvGuard.set("METACODES_NO_PROBE", "1"),
            try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
            try EnvGuard.set("CODEX_HOME", null),
        };
    }

    fn deinit(self: *Workspace) void {
        var i = self.guards.len;
        while (i > 0) {
            i -= 1;
            self.guards[i].restore();
        }
        self.tmp.cleanup();
    }

    fn path(self: *const Workspace, a: std.mem.Allocator, name: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ self.root, name }, 0);
    }

    fn writeConfig(self: *Workspace, servers_json: []const u8) !void {
        const a = std.testing.allocator;
        const config = try std.fmt.allocPrint(a, "{{\"mcpServers\":{s}}}", .{servers_json});
        defer a.free(config);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".metacodes/config.json", .data = config });
    }

    /// One stdio server, `gate`: a shell that writes its pid to `server.pid`,
    /// waits until `gate` exists in the workspace, then becomes the mock.
    fn writeGateServer(self: *Workspace) !void {
        const a = std.testing.allocator;
        var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = pfs.getCwd(&cwd_buffer) orelse return error.NoCwd;
        const servers = try std.fmt.allocPrint(
            a,
            "{{\"gate\":{{\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo $$ > '{s}/server.pid'; while [ ! -e '{s}/gate' ]; do sleep 0.01; done; exec '{s}/{s}'\"]}}}}",
            .{ self.root, self.root, cwd, MOCK_MCP },
        );
        defer a.free(servers);
        try self.writeConfig(servers);
    }

    fn openGate(self: *Workspace) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "gate", .data = "" });
    }
};

/// An App as main.zig builds it, against `base_url`. Arena-backed, as the
/// REPL fixtures elsewhere: App-lifetime strings are not freed one by one.
const Session = struct {
    arena: std.heap.ArenaAllocator,
    io_rt: std.Io.Threaded,
    app: *App,

    fn init(self: *Session, base_url: []const u8, mode: core.types_mod.McpConnect, model: ?[]const u8) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const url = try a.dupeZ(u8, base_url);
        var argv_buffer: [8][*:0]const u8 = undefined;
        var argv: std.ArrayList([*:0]const u8) = .initBuffer(&argv_buffer);
        argv.appendSliceAssumeCapacity(&.{ "metacodes", "--permission", "bypassPermissions", "--base-url", url.ptr });
        if (model) |m| argv.appendSliceAssumeCapacity(&.{ "--model", (try a.dupeZ(u8, m)).ptr });
        var config = cli_args.parse(argv.items, a);
        try std.testing.expect(config.parse_error == null);
        config.mcp_connect = mode;
        self.io_rt = @import("platform").signal.threadedIo(a, .{});
        errdefer self.io_rt.deinit();
        self.app = try App.init(a, self.io_rt.io(), config, "test-key");
    }

    fn deinit(self: *Session) void {
        self.app.deinit();
        self.io_rt.deinit();
        self.arena.deinit();
    }

    /// Drive the real REPL loop with `text` as its (non-tty) input.
    fn repl(self: *Session, ws: *Workspace, text: []const u8) !void {
        const a = self.arena.allocator();
        const input_path = try ws.path(a, "repl-input");
        {
            const fd = pfs.open(input_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
            if (fd < 0) return error.InputFile;
            defer _ = pfs.close(fd);
            if (pfs.write(fd, text) != @as(isize, @intCast(text.len))) return error.InputFile;
        }
        const fd = pfs.open(input_path.ptr, .{ .ACCMODE = .RDONLY }, 0);
        if (fd < 0) return error.InputFile;
        defer _ = pfs.close(fd);
        try cc.repl_loop.run(self.app.terminalSession(), a, .{ .input_fd = fd });
    }
};

fn readPid(ws: *Workspace) !?i32 {
    var buffer: [32]u8 = undefined;
    const bytes = ws.tmp.dir.readFile(std.testing.io, "server.pid", &buffer) catch return null;
    return std.fmt.parseInt(i32, std.mem.trim(u8, bytes, " \n"), 10) catch null;
}

/// The request's `system`, `tools` and `messages`, each re-serialized.
fn providerView(a: std.mem.Allocator, body: []const u8) ![3][]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    var out: [3][]u8 = undefined;
    const keys = [_][]const u8{ "system", "tools", "messages" };
    for (keys, 0..) |key, i| {
        const value = parsed.value.object.get(key) orelse return error.MissingField;
        out[i] = try std.json.Stringify.valueAlloc(a, value, .{});
    }
    return out;
}

fn openGateLater(ws: *Workspace) void {
    psync.sleepMs(150);
    ws.openGate() catch {};
}

fn resetKernelProcess() void {
    @import("agentcore-abi").runtime_settings.resetForTest();
    @import("metacodes-base").util.state_root.resetForTest();
    @import("metacodes-base").util.toolchain.resetLayoutForTest();
    @import("metacodes-internal").core.context_caps.configureStateRoot("");
}

fn stopKernel() void {
    cc.kernel_runtime.stop();
    process.stopSharingSpawnLockForTest();
    resetKernelProcess();
}

/// The REPL as it runs: the kernel connects the configured MCP servers and
/// the App connects none of its own (`startup.zig` disables it).
const KernelRepl = struct {
    session: Session,
    state: []const u8,

    fn init(self: *KernelRepl, ws: *Workspace, base_url: []const u8) !void {
        self.state = try std.fs.path.join(std.testing.allocator, &.{ ws.root, ".metacodes" });
        errdefer std.testing.allocator.free(self.state);
        resetKernelProcess();
        try cc.kernel_runtime.start(.{ .state_dir = self.state, .release_layout = false, .quiet_stderr = true, .builtin_tools = &cc.host_tools.live });
        errdefer stopKernel();
        try self.session.init(base_url, .disabled, null);
    }

    fn deinit(self: *KernelRepl) void {
        self.session.deinit();
        stopKernel();
        std.testing.allocator.free(self.state);
    }

    fn serverState(self: *KernelRepl, name: []const u8) !cc.repl_loop.mcp_status.ServerState {
        const kernel = cc.kernel_runtime.started() orelse return error.RuntimeNotStarted;
        const app = self.session.app;
        const project = app.project_dir_or_empty();
        var client: cc.repl_loop.mcp_status.Client = .{ .api = kernel.api, .runtime = kernel.runtime, .workspace_root = if (project.len > 0) project else app.cwdAbs() };
        var status = try client.read(std.testing.allocator);
        defer status.deinit();
        for (status.configured.servers) |server| if (std.mem.eql(u8, server.name, name)) return server.state;
        return error.ServerNotReported;
    }
};

test "REPL: the prompt does not wait for an MCP server; the first request has its tools, byte for byte as when the server was ready first" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // /bin/sh gate, fd input
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeGateServer();

    var background_body: []u8 = undefined;
    {
        var srv = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var repl: KernelRepl = undefined;
        try repl.init(&ws, url);
        defer repl.deinit();

        // The server becomes ready only after the prompt has been submitted:
        // the REPL waits for it, then sends.
        const opener = try std.Thread.spawn(.{}, openGateLater, .{&ws});
        try repl.session.repl(&ws, PROMPT);
        opener.join();

        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        const request = srv.lastRequest().?;
        try std.testing.expect(std.mem.indexOf(u8, request.body(), GATE_TOOL) != null);
        try std.testing.expect(std.mem.indexOf(u8, request.body(), "\"ToolSearch\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, request.body(), "\"ScheduleWakeup\"") != null);
        try std.testing.expectEqual(.connected, try repl.serverState("gate"));
        background_body = try a.dupe(u8, request.body());
    }
    defer a.free(background_body);

    // The same session with the server ready before the prompt.
    {
        var srv = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var repl: KernelRepl = undefined;
        try repl.init(&ws, url);
        defer repl.deinit();
        try repl.session.repl(&ws, PROMPT);
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        const ready_first = try providerView(a, srv.lastRequest().?.body());
        defer for (ready_first) |part| a.free(part);
        const background = try providerView(a, background_body);
        defer for (background) |part| a.free(part);
        for (ready_first, background) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    }
}

test "REPL: the first request's system prompt names the command the REPL was run by, as the CLI's does" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    var srv = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var repl: KernelRepl = undefined;
    try repl.init(&ws, url);
    defer repl.deinit();
    repl.session.app.command_name = "metacodes-dev";
    try repl.session.repl(&ws, PROMPT);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    const body = srv.lastRequest().?.body();
    try std.testing.expect(std.mem.indexOf(u8, body, "Your command is `metacodes-dev`: use it for anything about yourself (`metacodes-dev --help`).") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "`metacodes-dev mcp add <name> <url>`") != null);
}

test "headless and every other frontend: App.init returns with every MCP server registered" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // /bin/sh gate
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeGateServer();
    try ws.openGate();

    var srv = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var session: Session = undefined;
    try session.init(url, .app_init, null);
    defer session.deinit();
    const app = session.app;
    try std.testing.expect(app.toolSurfaceReady());
    try std.testing.expectEqual(.connected, app.mcp_report.servers[0].state);

    const code = try headless.run(app, session.arena.allocator(), "hello headless", null, false, null);
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, srv.lastRequest().?.body(), GATE_TOOL) != null);
}

test "only the interactive REPL defers the MCP join" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const repl = cli_args.parse(&.{"metacodes"}, arena.allocator());
    try std.testing.expect(startup.interactiveRepl(repl));
    // Default: App.init connects (tests, library hosts, every other frontend).
    try std.testing.expectEqual(core.types_mod.McpConnect.app_init, repl.mcp_connect);
    const others = [_][]const [*:0]const u8{
        &.{ "metacodes", "-p", "hi" },
        &.{ "metacodes", "--web", "0" },
        &.{ "metacodes", "serve", "0" },
        &.{ "metacodes", "--dump-prompt" },
        &.{ "metacodes", "--agent-teams", "--agent-name", "x", "--team-name", "t" },
    };
    for (others) |argv| {
        const config = cli_args.parse(argv, arena.allocator());
        try std.testing.expect(!startup.interactiveRepl(config));
    }
}

test "a /model switch before the join is what the system prompt names, as after a synchronous start" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // /bin/sh gate
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeGateServer();
    const switched = "claude-opus-4-1-20250805";

    var background: Session = undefined;
    try background.init("http://127.0.0.1:1/v1/messages", .first_request, null);
    defer background.deinit();
    try std.testing.expect(!background.app.toolSurfaceReady());
    try background.app.switchModel(switched);
    try ws.openGate();
    try background.app.publishMcpServers();
    const deferred_prompt = background.app.system_prompt orelse return error.NoSystemPrompt;
    try std.testing.expect(std.mem.indexOf(u8, deferred_prompt, switched) != null);

    var synchronous: Session = undefined;
    try synchronous.init("http://127.0.0.1:1/v1/messages", .app_init, null);
    defer synchronous.deinit();
    try synchronous.app.switchModel(switched);
    try std.testing.expectEqualStrings(synchronous.app.system_prompt.?, deferred_prompt);
    try std.testing.expectEqual(synchronous.app.tool_defs.len, background.app.tool_defs.len);
}

test "leaving while an MCP server connects interrupts the handshake and reaps the server" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // kill(pid, 0)
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeGateServer(); // the gate never opens: the server never answers

    var session: Session = undefined;
    try session.init("http://127.0.0.1:1/v1/messages", .first_request, null);
    var waited: usize = 0;
    const pid = while (waited < 500) : (waited += 1) {
        if (try readPid(&ws)) |pid| break pid;
        psync.sleepMs(10);
    } else return error.ServerNeverStarted;
    try std.testing.expect(!session.app.mcpStartupSettled());

    const started = core.util_time.nowMs();
    session.deinit();
    const elapsed_ms = core.util_time.nowMs() - started;
    // The handshake polls its interrupt every 100 ms; without it the join
    // would wait out the 10 s probe bound and then the startup timeout.
    try std.testing.expect(elapsed_ms < 5_000);
    // Reaped, not orphaned.
    try std.testing.expect(std.c.kill(pid, @enumFromInt(0)) != 0);
}

test "an MCP server that answers 401 is reported as needing authentication" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // shebang mock
    const MOCK_HTTP = "tests/_harness/mock_mcp_http_server.py";
    if (std.c.access(MOCK_HTTP, 1) != 0) return error.SkipZigTest;
    const argv = [_]?[*:0]const u8{ MOCK_HTTP, null };
    var child = process.spawnPipes(&argv, true, null) catch return error.SkipZigTest;
    defer {
        child.closeStdin();
        child.closeStdout();
        child.terminate();
    }
    var port_buffer: [16]u8 = undefined;
    var length: usize = 0;
    while (length < port_buffer.len) {
        var byte: [1]u8 = undefined;
        if (!child.pollReadable(5000) or child.read(&byte) != 1 or byte[0] == '\n') break;
        port_buffer[length] = byte[0];
        length += 1;
    }
    const port = std.fmt.parseInt(u16, port_buffer[0..length], 10) catch return error.SkipZigTest;

    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    var servers_buffer: [160]u8 = undefined;
    try ws.writeConfig(try std.fmt.bufPrint(&servers_buffer, "{{\"locked\":{{\"type\":\"http\",\"url\":\"http://127.0.0.1:{d}/auth\"}}}}", .{port}));

    var session: Session = undefined;
    try session.init("http://127.0.0.1:1/v1/messages", .first_request, null);
    defer session.deinit();
    const app = session.app;
    var waited: usize = 0;
    while (!app.mcpStartupSettled() and waited < 1000) : (waited += 1) psync.sleepMs(10);
    try std.testing.expect(app.mcpStartupSettled());
    // The footer counts it before anything is published.
    var notice_buffer: [96]u8 = undefined;
    const snapshot = app.mcp_status.snapshot();
    var progress: McpProgress = .{
        .total = snapshot.total,
        .settled = snapshot.settled,
        .failed = snapshot.failed,
        .needs_auth = snapshot.needs_auth,
        .ready = snapshot.published,
    };
    const notice = footer.mcpNotice(progress, null, &notice_buffer).?;
    try std.testing.expectEqualStrings("1 MCP server needs auth · /mcp", notice.text);
    try app.publishMcpServers();
    try std.testing.expectEqual(.needs_auth, app.mcp_report.servers[0].state);
    progress.ready = app.mcp_status.snapshot().published;
    var ui: cc.tui_ui_state.UiState = .{};
    ui.viewMcp(progress);
    try std.testing.expect(footer.mcpNotice(progress, ui.mcp_viewed, &notice_buffer) == null);
}

const McpProgress = cc.repl_loop.mcp_status.Progress;
const footer = cc.repl_foreground.footer.widget;

test "viewing MCP status only dismisses the failures that were shown" {
    var ui: cc.tui_ui_state.UiState = .{};
    var buf: [96]u8 = undefined;
    var status: cc.repl_loop.mcp_status.Status = .{
        .arena = .init(std.testing.allocator),
        .configured = .{ .state = .connecting, .total = 1, .settled = 0, .failed = 0, .needs_auth = 0, .servers = &.{} },
    };
    defer status.deinit();
    ui.viewMcp(status.progress());
    status.configured = .{
        .state = .ready,
        .total = 1,
        .settled = 1,
        .failed = 1,
        .needs_auth = 0,
        .servers = &.{.{ .name = "first", .state = .failed }},
    };
    try std.testing.expect(footer.mcpNotice(status.progress(), ui.mcp_viewed, &buf) != null);
    ui.viewMcp(status.progress());
    try std.testing.expect(footer.mcpNotice(status.progress(), ui.mcp_viewed, &buf) == null);
    status.configured.servers = &.{.{ .name = "second", .state = .failed }};
    try std.testing.expect(footer.mcpNotice(status.progress(), ui.mcp_viewed, &buf) != null);
}

fn testNotice(total: u64, settled: u64, failed: u64, needs_auth: u64, seen: bool, buf: []u8) ?footer.Notice {
    const progress: McpProgress = .{ .total = total, .settled = settled, .failed = failed, .needs_auth = needs_auth, .ready = settled == total };
    return footer.mcpNotice(progress, if (seen) progress else null, buf);
}

test "notice: progress while servers connect, nothing without servers" {
    var buf: [96]u8 = undefined;
    try std.testing.expect(testNotice(0, 0, 0, 0, false, &buf) == null);
    const n = testNotice(4, 1, 1, 0, false, &buf).?;
    try std.testing.expectEqualStrings("connecting to MCP servers (1/4)", n.text);
    try std.testing.expectEqual(.progress, n.tone);
    try std.testing.expectEqual(.progress, testNotice(4, 3, 2, 1, true, &buf).?.tone);
}

test "notice: failures until acknowledged, auth told apart" {
    var buf: [96]u8 = undefined;
    try std.testing.expect(testNotice(3, 3, 0, 0, false, &buf) == null);
    const auth_only = testNotice(2, 2, 1, 1, false, &buf).?;
    try std.testing.expectEqualStrings("1 MCP server needs auth · /mcp", auth_only.text);
    try std.testing.expectEqual(.warning, auth_only.tone);
    const both = testNotice(5, 5, 3, 1, false, &buf).?;
    try std.testing.expectEqualStrings("2 MCP servers failed, 1 MCP server needs auth · /mcp", both.text);
    try std.testing.expectEqual(.failure, both.tone);
    try std.testing.expect(testNotice(5, 5, 3, 1, true, &buf) == null);
}
