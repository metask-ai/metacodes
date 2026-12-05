const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const runner = @import("test_runner");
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
const LEAVE_BOUND_MS: i64 = 5_000;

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

    fn writeGateServer(self: *Workspace) !void {
        const a = std.testing.allocator;
        var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = pfs.getCwd(&cwd_buffer) orelse return error.NoCwd;
        const config = try std.fmt.allocPrint(
            a,
            "{{\"mcpServers\":{{\"gate\":{{\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo $$ > '{s}/server.pid'; while [ ! -e '{s}/gate' ]; do sleep 0.01; done; exec '{s}/{s}'\"]}}}}}}",
            .{ self.root, self.root, cwd, MOCK_MCP },
        );
        defer a.free(config);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".metacodes/config.json", .data = config });
    }

    fn openGate(self: *Workspace) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "gate", .data = "" });
    }

    fn serverPid(self: *Workspace) !i32 {
        var waited: usize = 0;
        while (waited < 500) : (waited += 1) {
            var buffer: [32]u8 = undefined;
            if (self.tmp.dir.readFile(std.testing.io, "server.pid", &buffer)) |bytes| {
                if (std.fmt.parseInt(i32, std.mem.trim(u8, bytes, " \n"), 10)) |pid| return pid else |_| {}
            } else |_| {}
            psync.sleepMs(10);
        }
        return error.ServerNeverStarted;
    }
};

const Session = struct {
    arena: std.heap.ArenaAllocator,
    io_rt: std.Io.Threaded,
    app: *runner.app_module.App,

    fn init(self: *Session, base_url: []const u8, mode: core.types_mod.McpConnect) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const url = try a.dupeZ(u8, base_url);
        var config = runner.startup.parseArgsForTest(&.{ "metacodes", "--permission", "bypassPermissions", "--base-url", url.ptr }, a, noHelp);
        try std.testing.expect(config.parse_error == null);
        config.mcp_connect = mode;
        self.io_rt = @import("platform").signal.threadedIo(a, .{});
        errdefer self.io_rt.deinit();
        self.app = try runner.app_module.App.init(a, self.io_rt.io(), config, "test-key");
    }

    fn deinit(self: *Session) void {
        self.app.deinit();
        self.io_rt.deinit();
        self.arena.deinit();
    }

    fn ask(self: *Session) !void {
        const code = try runner.repl_headless.run(self.app, self.arena.allocator(), "hello", null, false, null);
        try std.testing.expectEqual(@as(u8, 0), code);
    }
};

fn noHelp() void {}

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

test "L2 runner App: a deferred MCP join builds nothing before the server answers, then the first request lists its tools byte for byte as a synchronous start" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeGateServer();

    var deferred_body: []u8 = undefined;
    {
        var srv = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
        defer srv.stop();
        const url = try srv.urlOwned(a);
        defer a.free(url);
        var session: Session = undefined;
        try session.init(url, .first_request);
        defer session.deinit();
        const app = session.app;
        try std.testing.expect(!app.mcpStartupSettled());
        try std.testing.expect(!app.toolSurfaceReady());
        try std.testing.expectEqual(@as(usize, 0), app.tool_defs.len);
        try std.testing.expect(app.system_prompt == null);

        const opener = try std.Thread.spawn(.{}, openGateLater, .{&ws});
        try app.publishMcpServers();
        opener.join();
        try std.testing.expect(app.toolSurfaceReady());
        try std.testing.expectEqual(.connected, app.mcp_report.servers[0].state);
        try std.testing.expectEqual(@as(usize, 0), srv.requestCount());

        try session.ask();
        try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
        const body = srv.lastRequest().?.body();
        try std.testing.expect(std.mem.indexOf(u8, body, GATE_TOOL) != null);
        deferred_body = try a.dupe(u8, body);
    }
    defer a.free(deferred_body);

    var srv = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var session: Session = undefined;
    try session.init(url, .app_init);
    defer session.deinit();
    try std.testing.expect(session.app.toolSurfaceReady());
    try session.ask();
    try std.testing.expectEqual(@as(usize, 1), srv.requestCount());
    const synchronous = try providerView(a, srv.lastRequest().?.body());
    defer for (synchronous) |part| a.free(part);
    const deferred = try providerView(a, deferred_body);
    defer for (deferred) |part| a.free(part);
    for (synchronous, deferred) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
}

test "L2 runner App: a model switch made before the deferred MCP join is what the published system prompt names" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeGateServer();
    const switched = "claude-opus-4-1-20250805";

    var deferred: Session = undefined;
    try deferred.init("http://127.0.0.1:1/v1/messages", .first_request);
    defer deferred.deinit();
    try std.testing.expect(!deferred.app.toolSurfaceReady());
    try deferred.app.switchModel(switched);
    try ws.openGate();
    try deferred.app.publishMcpServers();
    const deferred_prompt = deferred.app.system_prompt orelse return error.NoSystemPrompt;
    try std.testing.expect(std.mem.indexOf(u8, deferred_prompt, switched) != null);

    var synchronous: Session = undefined;
    try synchronous.init("http://127.0.0.1:1/v1/messages", .app_init);
    defer synchronous.deinit();
    try synchronous.app.switchModel(switched);
    try std.testing.expectEqualStrings(synchronous.app.system_prompt.?, deferred_prompt);
    try std.testing.expectEqual(synchronous.app.tool_defs.len, deferred.app.tool_defs.len);
}

test "L2 runner App: leaving while an MCP server is still starting returns promptly, sends no provider request and reaps the server" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!pfs.exists(MOCK_MCP)) return error.SkipZigTest;
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try ws.writeGateServer();

    var srv = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    var session: Session = undefined;
    try session.init(url, .first_request);
    const pid = try ws.serverPid();
    try std.testing.expect(!session.app.mcpStartupSettled());

    const started = core.util_time.nowMs();
    session.deinit();
    const elapsed_ms = core.util_time.nowMs() - started;
    try std.testing.expect(elapsed_ms < LEAVE_BOUND_MS);
    try std.testing.expectEqual(@as(usize, 0), srv.requestCount());
    try std.testing.expect(std.c.kill(pid, @enumFromInt(0)) != 0);
}
