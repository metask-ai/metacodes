const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const app_mod = @import("metacodes-runner").app_root;
const core = @import("test_core");
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;
const psync = @import("platform").sync;

const REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const MOCK_MCP = "zig-out/bin/mock_mcp_server";
const GATE_TOOL = "mcp__gate__echo";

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

    fn gateEntry(self: *const Workspace, a: std.mem.Allocator, name: []const u8) ![]u8 {
        var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = pfs.getCwd(&cwd_buffer) orelse return error.NoCwd;
        return std.fmt.allocPrint(
            a,
            "\"{s}\":{{\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo $$ >> '{s}/server.pid'; while [ ! -e '{s}/gate' ]; do sleep 0.01; done; exec '{s}/{s}'\"]}}",
            .{ name, self.root, self.root, cwd, MOCK_MCP },
        );
    }

    fn writeGateServer(self: *Workspace, name: []const u8) !void {
        const a = std.testing.allocator;
        const entry = try self.gateEntry(a, name);
        defer a.free(entry);
        const servers = try std.fmt.allocPrint(a, "{{{s}}}", .{entry});
        defer a.free(servers);
        try self.writeConfig(servers);
    }

    fn openGate(self: *Workspace) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "gate", .data = "" });
    }

    fn readPid(self: *Workspace) ?i32 {
        var pids: [8]i32 = undefined;
        const found = self.readPids(&pids);
        return if (found.len > 0) found[found.len - 1] else null;
    }

    fn readPids(self: *Workspace, out: []i32) []i32 {
        var buffer: [256]u8 = undefined;
        const bytes = self.tmp.dir.readFile(std.testing.io, "server.pid", &buffer) catch return out[0..0];
        var count: usize = 0;
        var lines = std.mem.tokenizeAny(u8, bytes, " \n");
        while (lines.next()) |line| {
            if (count == out.len) break;
            out[count] = std.fmt.parseInt(i32, line, 10) catch continue;
            count += 1;
        }
        return out[0..count];
    }

    fn clearPid(self: *Workspace) void {
        self.tmp.dir.deleteFile(std.testing.io, "server.pid") catch {};
    }
};

const Session = struct {
    arena: std.heap.ArenaAllocator,
    io_rt: std.Io.Threaded,
    app: *app_mod.App,

    fn init(self: *Session, base_url: []const u8) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const url = try a.dupeZ(u8, base_url);
        var config = cli_args.parse(&.{ "metacodes", "--permission", "bypassPermissions", "--base-url", url.ptr }, a);
        try std.testing.expect(config.parse_error == null);
        config.mcp_connect = .first_request;
        self.io_rt = @import("platform").signal.threadedIo(a, .{});
        errdefer self.io_rt.deinit();
        self.app = try app_mod.App.init(a, self.io_rt.io(), config, "test-key");
    }

    fn deinit(self: *Session) void {
        self.app.deinit();
        self.io_rt.deinit();
        self.arena.deinit();
    }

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

    fn waitSettled(self: *Session) !void {
        var waited: usize = 0;
        while (!self.app.mcpStartupSettled() and waited < 1000) : (waited += 1) psync.sleepMs(10);
        try std.testing.expect(self.app.mcpStartupSettled());
    }
};

fn surface(a: std.mem.Allocator, body: []const u8) ![2][]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    var out: [2][]u8 = undefined;
    for ([_][]const u8{ "system", "tools" }, 0..) |key, i| {
        const value = parsed.value.object.get(key) orelse return error.MissingField;
        out[i] = try std.json.Stringify.valueAlloc(a, value, .{});
    }
    return out;
}

fn waitForPid(ws: *Workspace) !i32 {
    var waited: usize = 0;
    while (waited < 500) : (waited += 1) {
        if (ws.readPid()) |pid| return pid;
        psync.sleepMs(10);
    }
    return error.ServerNeverStarted;
}

test "L2 a stopped reconnect is canceled: the server is reaped and reported, and the tool surface stays as it was" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeConfig("{}");

    var session: Session = undefined;
    try session.init("http://127.0.0.1:1/v1/messages");
    defer session.deinit();
    const app = session.app;
    try std.testing.expect(app.toolSurfaceReady());
    const defs = app.tool_defs.ptr;
    const prompt = app.system_prompt.?.ptr;

    try ws.writeGateServer("gate");
    const begun = try app.beginMcpReconnect(.unconnected);
    try std.testing.expectEqual(@as(usize, 1), begun.connecting.len);
    try std.testing.expectEqualStrings("gate", begun.connecting[0]);
    try std.testing.expect(app.toolSurfaceReady());
    try std.testing.expectEqual(defs, app.tool_defs.ptr);
    try std.testing.expectEqual(.connecting, app.mcp_report.servers[0].state);
    const pid = try waitForPid(&ws);

    try app.cancelMcpReconnect();
    try std.testing.expect(app.toolSurfaceReady());
    try std.testing.expectEqual(defs, app.tool_defs.ptr);
    try std.testing.expectEqual(prompt, app.system_prompt.?.ptr);
    try std.testing.expectEqual(.failed, app.mcp_report.servers[0].state);
    try std.testing.expectEqualStrings("connection canceled", app.mcp_report.servers[0].detail);
    try std.testing.expect(std.c.kill(pid, @enumFromInt(0)) != 0);
}

test "L2 /tools lists a reconnected tool as soon as it settles without delaying an already usable session" {
    if (builtin.os.tag == .windows or !pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeConfig("{}");
    var session: Session = undefined;
    try session.init("http://127.0.0.1:1/v1/messages");
    defer session.deinit();
    const tools = session.app.sessionInteraction().local_tools;
    const Listing = struct {
        var matches: usize = 0;
        fn visit(event: @import("metacodes-base").app.session_host.LocalTools.Event) void {
            if (event == .dynamic and std.mem.eql(u8, event.dynamic.name, GATE_TOOL)) matches += 1;
        }
    };
    try ws.writeGateServer("gate");
    _ = try session.app.beginMcpReconnect(.unconnected);
    _ = try waitForPid(&ws);
    try std.testing.expect(!tools.pending(tools.ctx));
    try tools.prepare(tools.ctx);
    Listing.matches = 0;
    tools.list(tools.ctx, Listing.visit);
    try std.testing.expectEqual(0, Listing.matches);
    try ws.openGate();
    try session.waitSettled();
    tools.list(tools.ctx, Listing.visit);
    try std.testing.expectEqual(1, Listing.matches);
}

test "L2 /mcp reconnect of a name no session connects says why and changes nothing" {
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeConfig("{\"off\":{\"enabled\":false}}");

    var session: Session = undefined;
    try session.init("http://127.0.0.1:1/v1/messages");
    defer session.deinit();
    const app = session.app;
    try std.testing.expect(app.toolSurfaceReady());
    const defs = app.tool_defs.ptr;
    const Start = app_mod.McpReconnectStart;
    try std.testing.expectEqual(Start{ .not_configured = .disabled }, try app.beginMcpReconnect(.{ .server = "off" }));
    try std.testing.expectEqual(Start{ .not_configured = .unknown }, try app.beginMcpReconnect(.{ .server = "nobody" }));
    try std.testing.expect(app.toolSurfaceReady());
    try std.testing.expectEqual(defs, app.tool_defs.ptr);
}

fn plainEntry(a: std.mem.Allocator, name: []const u8) ![]u8 {
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = pfs.getCwd(&cwd_buffer) orelse return error.NoCwd;
    return std.fmt.allocPrint(a, "\"{s}\":{{\"command\":\"{s}/{s}\"}}", .{ name, cwd, MOCK_MCP });
}

const AUTH_MOCK = "tests/_harness/mock_mcp_auth_server.py";

pub const AuthMock = struct {
    child: @import("platform").process.PipeChild,
    port: u16,

    pub fn start() ?AuthMock {
        if (builtin.os.tag == .windows) return null;
        if (std.c.access(AUTH_MOCK, 1) != 0) return null;
        const argv = [_]?[*:0]const u8{ AUTH_MOCK, null };
        const child = @import("platform").process.spawnPipes(&argv, true, null) catch return null;
        var buffer: [16]u8 = undefined;
        var length: usize = 0;
        while (length < buffer.len) {
            var byte: [1]u8 = undefined;
            if (!child.pollReadable(5000) or child.read(&byte) != 1 or byte[0] == '\n') break;
            buffer[length] = byte[0];
            length += 1;
        }
        const port = std.fmt.parseInt(u16, buffer[0..length], 10) catch {
            var dead = child;
            dead.closeStdin();
            dead.closeStdout();
            dead.terminate();
            return null;
        };
        return .{ .child = child, .port = port };
    }

    pub fn stop(self: *AuthMock) void {
        self.child.closeStdin();
        self.child.closeStdout();
        self.child.terminate();
    }
};

pub const Browser = struct {
    thread: ?std.Thread = null,
    url: ?[]u8 = null,

    fn open(ctx: *anyopaque, url: []const u8) void {
        const self: *Browser = @ptrCast(@alignCast(ctx));
        self.url = std.testing.allocator.dupe(u8, url) catch return;
        self.thread = std.Thread.spawn(.{}, visit, .{self.url.?}) catch null;
    }

    fn visit(url: []const u8) void {
        var client: std.http.Client = .{ .allocator = std.heap.c_allocator, .io = std.testing.io };
        defer client.deinit();
        const uri = std.Uri.parse(url) catch return;
        var request = client.request(.GET, uri, .{ .redirect_behavior = .unhandled }) catch return;
        defer request.deinit();
        request.sendBodiless() catch return;
        var redirect: [4096]u8 = undefined;
        const response = request.receiveHead(&redirect) catch return;
        var location_buffer: [2048]u8 = undefined;
        var headers = response.head.iterateHeaders();
        const location = while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "location") and header.value.len <= location_buffer.len) {
                @memcpy(location_buffer[0..header.value.len], header.value);
                break location_buffer[0..header.value.len];
            }
        } else return;
        var callback_buffer: [2048]u8 = undefined;
        const size = std.mem.replacementSize(u8, location, "//localhost:", "//127.0.0.1:");
        _ = std.mem.replace(u8, location, "//localhost:", "//127.0.0.1:", callback_buffer[0..size]);
        var body: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
        defer body.deinit();
        _ = client.fetch(.{ .location = .{ .url = callback_buffer[0..size] }, .response_writer = &body.writer }) catch {};
    }

    pub fn finish(self: *Browser) void {
        if (self.thread) |thread| thread.join();
        if (self.url) |url| std.testing.allocator.free(url);
        self.* = .{};
    }

    pub fn opener(self: *Browser) core.mcp_oauth.OpenUrl {
        return .{ .ctx = self, .open = open };
    }
};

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

const mcp = cc.repl_loop.mcp_status;

/// The REPL as it runs: the kernel connects the configured MCP servers (the
/// App connects none, as `startup.zig` sets it), and the test feeds its
/// input line by line through a pipe, so it can change the configuration or
/// store a login between two requests of one session.
const KernelRepl = struct {
    arena: std.heap.ArenaAllocator,
    io_rt: std.Io.Threaded,
    app: *app_mod.App,
    input: [2]c_int,
    thread: std.Thread,
    outcome: anyerror!void = {},
    running: bool = false,

    fn start(self: *KernelRepl, ws: *Workspace, base_url: []const u8) !void {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        resetKernelProcess();
        try cc.kernel_runtime.start(.{ .state_dir = try std.fs.path.join(a, &.{ ws.root, ".metacodes" }), .release_layout = false, .quiet_stderr = true, .builtin_tools = &cc.host_tools.live });
        errdefer stopKernel();
        const url = try a.dupeZ(u8, base_url);
        var config = cli_args.parse(&.{ "metacodes", "--permission", "bypassPermissions", "--base-url", url.ptr }, a);
        try std.testing.expect(config.parse_error == null);
        config.mcp_connect = .disabled;
        self.io_rt = @import("platform").signal.threadedIo(a, .{});
        errdefer self.io_rt.deinit();
        self.app = try app_mod.App.init(a, self.io_rt.io(), config, "test-key");
        errdefer self.app.deinit();
        if (std.c.pipe(&self.input) != 0) return error.Pipe;
        for (self.input) |fd| if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) != 0) return error.Pipe;
        self.outcome = {};
        self.thread = try std.Thread.spawn(.{}, runRepl, .{self});
        self.running = true;
    }

    fn runRepl(self: *KernelRepl) void {
        self.outcome = cc.repl_loop.run(self.app.terminalSession(), self.arena.allocator(), .{ .input_fd = self.input[0] });
    }

    fn send(self: *KernelRepl, text: []const u8) !void {
        if (pfs.write(self.input[1], text) != @as(isize, @intCast(text.len))) return error.InputFile;
    }

    fn finish(self: *KernelRepl) !void {
        if (!self.running) return;
        self.running = false;
        _ = pfs.close(self.input[1]);
        self.thread.join();
        _ = pfs.close(self.input[0]);
        try self.outcome;
    }

    fn deinit(self: *KernelRepl) void {
        self.finish() catch {};
        self.app.deinit();
        stopKernel();
        self.io_rt.deinit();
        self.arena.deinit();
    }

    fn status(self: *KernelRepl) !mcp.Status {
        const kernel = cc.kernel_runtime.started() orelse return error.RuntimeNotStarted;
        const project = self.app.project_dir_or_empty();
        var client: mcp.Client = .{ .api = kernel.api, .runtime = kernel.runtime, .workspace_root = if (project.len > 0) project else self.app.cwdAbs() };
        return client.read(std.testing.allocator);
    }

    fn server(self: *KernelRepl, name: []const u8) !mcp.Server {
        var current = try self.status();
        defer current.deinit();
        for (current.configured.servers) |entry| if (std.mem.eql(u8, entry.name, name)) return .{ .name = name, .state = entry.state, .tool_count = entry.tool_count };
        return error.ServerNotReported;
    }
};

fn waitForRequests(srv: *harness.MockServer, count: usize) !void {
    var waited: usize = 0;
    while (srv.requestCount() < count) : (waited += 1) {
        if (waited >= 1500) return error.RequestNeverSent;
        psync.sleepMs(10);
    }
}

fn configServers(a: std.mem.Allocator, entries: []const []const u8) ![]u8 {
    const joined = try std.mem.join(a, ",", entries);
    defer a.free(joined);
    return std.fmt.allocPrint(a, "{{{s}}}", .{joined});
}

fn storeLogin(a: std.mem.Allocator, app: *app_mod.App, server_url: []const u8) !void {
    var browser: Browser = .{};
    var result = core.mcp_oauth.login(a, std.testing.io, app.stateRoot(), .{
        .name = "authd",
        .target = .{ .url = server_url, .wire = .streamable },
    }, .{ .open_browser = false, .open_url = browser.opener() }) catch |err| {
        browser.finish();
        return err;
    };
    browser.finish();
    result.deinit(a);
}

test "L2 a server added mid-session inside the working directories waits for /mcp reconnect: the requests before it have no such tool, the one after has it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeConfig("{}");
    try ws.openGate();
    var srv = try harness.MockServer.startCassette(&.{ REPLY_SSE, REPLY_SSE, REPLY_SSE }, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var repl: KernelRepl = undefined;
    try repl.start(&ws, url);
    defer repl.deinit();

    try repl.send("hello\n");
    try waitForRequests(srv, 1);
    try ws.writeGateServer("gate");
    try repl.send("hello again\n/mcp reconnect\nand once more\n");
    try repl.finish();

    try std.testing.expectEqual(@as(usize, 3), srv.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, srv.requestAt(0).?.body(), GATE_TOOL) == null);
    try std.testing.expect(std.mem.indexOf(u8, srv.requestAt(1).?.body(), GATE_TOOL) == null);
    try std.testing.expect(std.mem.indexOf(u8, srv.requestAt(2).?.body(), GATE_TOOL) != null);
    try std.testing.expectEqual(.connected, (try repl.server("gate")).state);
}

test "L2 /mcp reconnect with every server connected changes nothing a provider sees" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeGateServer("gate");
    try ws.openGate();
    var srv = try harness.MockServer.startCassette(&.{ REPLY_SSE, REPLY_SSE }, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var repl: KernelRepl = undefined;
    try repl.start(&ws, url);
    defer repl.deinit();

    try repl.send("hello\n/mcp reconnect\nhello again\n");
    try repl.finish();

    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    const before = try surface(a, srv.requestAt(0).?.body());
    defer for (before) |part| a.free(part);
    const after = try surface(a, srv.requestAt(1).?.body());
    defer for (after) |part| a.free(part);
    for (before, after) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    try std.testing.expect(std.mem.indexOf(u8, srv.requestAt(1).?.body(), GATE_TOOL) != null);
    try std.testing.expectEqual(.connected, (try repl.server("gate")).state);
}

test "L2 /mcp reconnect <name> restarts a connected server: a new process, the old one reaped, its tools kept; the other server is untouched" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    {
        const gate = try ws.gateEntry(a, "gate");
        defer a.free(gate);
        const other = try plainEntry(a, "other");
        defer a.free(other);
        const config = try configServers(a, &.{ other, gate });
        defer a.free(config);
        try ws.writeConfig(config);
    }
    try ws.openGate();
    var srv = try harness.MockServer.startCassette(&.{ REPLY_SSE, REPLY_SSE }, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var repl: KernelRepl = undefined;
    try repl.start(&ws, url);
    defer repl.deinit();

    try repl.send("hello\n");
    try waitForRequests(srv, 1);
    const other_before = try repl.server("other");
    try repl.send("/mcp reconnect gate\nhello again\n");
    try repl.finish();

    var pid_buffer: [8]i32 = undefined;
    const pids = ws.readPids(&pid_buffer);
    try std.testing.expectEqual(@as(usize, 2), pids.len);
    try std.testing.expect(pids[0] != pids[1]);
    try std.testing.expect(std.c.kill(pids[0], @enumFromInt(0)) != 0);
    const other_after = try repl.server("other");
    try std.testing.expectEqual(.connected, other_after.state);
    try std.testing.expectEqual(other_before.tool_count, other_after.tool_count);
    const gate = try repl.server("gate");
    try std.testing.expectEqual(.connected, gate.state);
    try std.testing.expect(gate.tool_count > 0);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    const body = srv.lastRequest().?.body();
    try std.testing.expect(std.mem.indexOf(u8, body, GATE_TOOL) != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "mcp__other__echo") != null);
}

test "L2 a server that failed at startup connects on /mcp reconnect once fixed; /mcp and the next request follow" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeConfig("{\"gate\":{\"command\":\"/nonexistent/metacodes-test-mcp-server\"}}");
    try ws.openGate();
    var srv = try harness.MockServer.startCassette(&.{ REPLY_SSE, REPLY_SSE }, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var repl: KernelRepl = undefined;
    try repl.start(&ws, url);
    defer repl.deinit();

    try repl.send("hello\n");
    try waitForRequests(srv, 1);
    try std.testing.expectEqual(.failed, (try repl.server("gate")).state);
    try ws.writeGateServer("gate");
    try repl.send("/mcp reconnect\nhello again\n");
    try repl.finish();

    try std.testing.expect(std.mem.indexOf(u8, srv.requestAt(0).?.body(), GATE_TOOL) == null);
    try std.testing.expect(std.mem.indexOf(u8, srv.lastRequest().?.body(), GATE_TOOL) != null);
    var current = try repl.status();
    defer current.deinit();
    try std.testing.expectEqual(@as(u64, 0), current.configured.failed);
    try std.testing.expectEqual(@as(usize, 1), current.configured.servers.len);
    try std.testing.expectEqual(.connected, current.configured.servers[0].state);
}

test "L2 /mcp reconnect disconnects a server whose entry was removed and connects the one added in its place" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    {
        const old = try plainEntry(a, "old");
        defer a.free(old);
        const config = try configServers(a, &.{old});
        defer a.free(config);
        try ws.writeConfig(config);
    }
    var srv = try harness.MockServer.startCassette(&.{ REPLY_SSE, REPLY_SSE }, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var repl: KernelRepl = undefined;
    try repl.start(&ws, url);
    defer repl.deinit();

    try repl.send("hello\n");
    try waitForRequests(srv, 1);
    {
        const new = try plainEntry(a, "new");
        defer a.free(new);
        const config = try configServers(a, &.{new});
        defer a.free(config);
        try ws.writeConfig(config);
    }
    try repl.send("/mcp reconnect\nhello again\n");
    try repl.finish();

    var current = try repl.status();
    defer current.deinit();
    try std.testing.expectEqual(@as(usize, 1), current.configured.servers.len);
    try std.testing.expectEqualStrings("new", current.configured.servers[0].name);
    try std.testing.expectEqual(.connected, current.configured.servers[0].state);
    const body = srv.lastRequest().?.body();
    try std.testing.expect(std.mem.indexOf(u8, body, "mcp__new__echo") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "mcp__old__echo") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "- mcp__new__echo — echo back input") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "'old' was removed from the configuration; its tools are gone.") != null);
}

test "L2 a server that needed a login connects on /mcp reconnect once `mcp login` has stored one" {
    var mock = AuthMock.start() orelse return error.SkipZigTest;
    defer mock.stop();
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    var url_buffer: [96]u8 = undefined;
    const server_url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/oauth-mcp", .{mock.port});
    {
        const config = try std.fmt.allocPrint(a, "{{\"authd\":{{\"type\":\"http\",\"url\":\"{s}\"}}}}", .{server_url});
        defer a.free(config);
        try ws.writeConfig(config);
    }
    var srv = try harness.MockServer.startCassette(&.{ REPLY_SSE, REPLY_SSE }, 0);
    defer srv.stop();
    const provider_url = try srv.urlOwned(a);
    defer a.free(provider_url);
    var repl: KernelRepl = undefined;
    try repl.start(&ws, provider_url);
    defer repl.deinit();

    try repl.send("hello\n");
    try waitForRequests(srv, 1);
    try std.testing.expectEqual(.needs_auth, (try repl.server("authd")).state);
    try storeLogin(a, repl.app, server_url);
    try repl.send("/mcp reconnect authd\nhello again\n");
    try repl.finish();

    try std.testing.expectEqual(.connected, (try repl.server("authd")).state);
    try std.testing.expect(std.mem.indexOf(u8, srv.requestAt(0).?.body(), "mcp__authd__whoami") == null);
    try std.testing.expect(std.mem.indexOf(u8, srv.lastRequest().?.body(), "mcp__authd__whoami") != null);
}

test "L2 a server that needed a login connects before the next request once `mcp login` has stored one, without /mcp reconnect" {
    var mock = AuthMock.start() orelse return error.SkipZigTest;
    defer mock.stop();
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    var url_buffer: [96]u8 = undefined;
    const server_url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/oauth-mcp", .{mock.port});
    {
        const config = try std.fmt.allocPrint(a, "{{\"authd\":{{\"type\":\"http\",\"url\":\"{s}\"}}}}", .{server_url});
        defer a.free(config);
        try ws.writeConfig(config);
    }
    var srv = try harness.MockServer.startCassette(&.{ REPLY_SSE, REPLY_SSE }, 0);
    defer srv.stop();
    const provider_url = try srv.urlOwned(a);
    defer a.free(provider_url);
    var repl: KernelRepl = undefined;
    try repl.start(&ws, provider_url);
    defer repl.deinit();

    try repl.send("hello\n");
    try waitForRequests(srv, 1);
    try std.testing.expectEqual(.needs_auth, (try repl.server("authd")).state);
    try storeLogin(a, repl.app, server_url);
    try repl.send("hello again\n");
    try repl.finish();

    try std.testing.expectEqual(.connected, (try repl.server("authd")).state);
    const body = srv.lastRequest().?.body();
    try std.testing.expect(std.mem.indexOf(u8, body, "- mcp__authd__whoami") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "'authd' connected (") != null);
}

test "L2 a connected server whose entry changes inside the working directories keeps its connection until /mcp reconnect" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeGateServer("kept");
    try ws.openGate();
    var srv = try harness.MockServer.startCassette(&.{ REPLY_SSE, REPLY_SSE }, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var repl: KernelRepl = undefined;
    try repl.start(&ws, url);
    defer repl.deinit();

    try repl.send("hello\n");
    try waitForRequests(srv, 1);
    {
        var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = pfs.getCwd(&cwd_buffer) orelse return error.NoCwd;
        const config = try std.fmt.allocPrint(a, "{{\"kept\":{{\"command\":\"{s}/{s}\",\"args\":[\"--paginate\"]}}}}", .{ cwd, MOCK_MCP });
        defer a.free(config);
        try ws.writeConfig(config);
    }
    try repl.send("hello again\n");
    try repl.finish();

    var pid_buffer: [8]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 1), ws.readPids(&pid_buffer).len);
    try std.testing.expectEqual(.connected, (try repl.server("kept")).state);
    const body = srv.lastRequest().?.body();
    try std.testing.expect(std.mem.indexOf(u8, body, "'kept' was changed in ") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "the user loads it with `/mcp reconnect kept`") != null);
}
