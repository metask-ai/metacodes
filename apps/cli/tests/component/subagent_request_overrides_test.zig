const std = @import("std");
const harness = @import("harness");
const runner = @import("metacodes-runner");
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;
const state_root = @import("metacodes-base").util.state_root;
const time = @import("metacodes-base").util.time;

const FINAL_SSE =
    "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"\"}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{\"content\":\"done\"}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

const PLAIN_AGENT = "---\nname: plain\ndescription: Fixture agent.\n---\nAnswer briefly.\n";
const COOL_AGENT = "---\nname: cool\ndescription: Fixture agent.\ntemperature: 0.25\n---\nAnswer briefly.\n";

fn taskSse(comptime arguments: []const u8) []const u8 {
    return "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"Task\",\"arguments\":\"" ++ arguments ++ "\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";
}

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

const SCRUBBED = [_][*:0]const u8{
    "CODEX_HOME",                     "METACODES_BASE_URL",     "METACODES_CONFIG_FILE", "METACODES_AUTH_FILE",
    "METACODES_PROVIDER",             "METACODES_MODEL",        "ANTHROPIC_BASE_URL",    "ANTHROPIC_API_KEY",
    "METASK_GATEWAY_URL",             "METACODES_KG_TRANSPORT", "METACODES_KG_BIN",      "METACODES_KG_STORE",
    "CLAUDE_CODE_DISABLE_CLAUDE_MDS", "OPENAI_API_KEY",         "OPENAI_BASE_URL",
};

const Workspace = struct {
    tmp: std.testing.TmpDir,
    root_buffer: [std.fs.max_path_bytes]u8,
    root: []const u8,
    old_cwd: [std.fs.max_path_bytes]u8,
    old_cwd_len: usize,
    guards: [SCRUBBED.len + 3]EnvGuard,

    fn init(self: *Workspace) !void {
        state_root.resetForTest();
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const len = try self.tmp.dir.realPath(std.testing.io, &self.root_buffer);
        self.root = self.root_buffer[0..len];
        try self.tmp.dir.createDirPath(std.testing.io, ".metacodes");
        try self.tmp.dir.createDirPath(std.testing.io, ".claude/agents");
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".claude/agents/plain.md", .data = PLAIN_AGENT });
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".claude/agents/cool.md", .data = COOL_AGENT });
        const home_z = try std.testing.allocator.dupeZ(u8, self.root);
        defer std.testing.allocator.free(home_z);
        self.guards[0] = try EnvGuard.set("HOME", home_z.ptr);
        self.guards[1] = try EnvGuard.set("METACODES_NO_PROBE", "1");
        self.guards[2] = try EnvGuard.set("METACODES_KG_AUTOSTART", "0");
        for (SCRUBBED, 3..) |name, index| self.guards[index] = try EnvGuard.set(name, null);
        const cwd = pfs.getCwd(&self.old_cwd) orelse return error.NoCwd;
        self.old_cwd_len = cwd.len;
        const root_z = try std.testing.allocator.dupeZ(u8, self.root);
        defer std.testing.allocator.free(root_z);
        if (pfs.chdir(root_z.ptr) != 0) return error.ChdirFailed;
    }

    fn deinit(self: *Workspace) void {
        state_root.resetForTest();
        self.old_cwd[self.old_cwd_len] = 0;
        _ = pfs.chdir(@ptrCast(&self.old_cwd));
        var i = self.guards.len;
        while (i > 0) {
            i -= 1;
            self.guards[i].restore();
        }
        self.tmp.cleanup();
    }
};

fn noHelp() void {}

fn waitForAgentJobs(app: *runner.app_root.App) !void {
    const jobs = &(app.agent_jobs orelse return error.NoAgentJobs);
    const started = time.nowMs();
    while (jobs.runningCount() != 0) {
        if (time.nowMs() - started >= 20_000) return error.BackgroundDidNotFinish;
        time.sleepMs(10);
    }
}

const Sampling = struct { temperature: []const u8, top_p: []const u8 };

fn expectSampling(body: []const u8, expected: Sampling) !void {
    if (std.mem.indexOf(u8, body, expected.temperature) == null or std.mem.indexOf(u8, body, expected.top_p) == null) {
        std.debug.print("expected {s} and {s} in: {s}\n", .{ expected.temperature, expected.top_p, body });
        return error.TestUnexpectedResult;
    }
}

fn expectSubAgentSampling(comptime task_arguments: []const u8, child: Sampling) !void {
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    var server = try harness.MockServer.startCassette(&.{ taskSse(task_arguments), FINAL_SSE }, 0);
    defer server.stop();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const url = try server.urlOwned(aa);
    const base_url = try std.fmt.allocPrintSentinel(aa, "{s}/v1/chat/completions", .{url}, 0);
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "--permission", "bypassPermissions", "--model", "test-model", "--base-url", base_url.ptr, "--temperature", "0.7", "--top-p", "0.8" }, aa, noHelp);
    try std.testing.expect(config.parse_error == null);
    config.provider_kind = .openai;
    config.openai_protocol = .chat_completions;
    var io_rt = @import("platform").signal.threadedIo(aa, .{});
    defer io_rt.deinit();
    const app = try runner.app_root.App.init(aa, io_rt.io(), config, "test-key");
    defer app.deinit();

    try std.testing.expectEqual(@as(u8, 0), try runner.headless.run(app, aa, "PARENT delegate", null, false, null));
    try waitForAgentJobs(app);

    var parents: usize = 0;
    var children: usize = 0;
    for (0..server.requestCount()) |index| {
        const body = (server.requestAt(index) orelse return error.NoRequestCaptured).body();
        if (std.mem.indexOf(u8, body, "PARENT") != null) {
            parents += 1;
            try expectSampling(body, .{ .temperature = "\"temperature\":0.7", .top_p = "\"top_p\":0.8" });
        } else if (std.mem.indexOf(u8, body, "CHILD") != null) {
            children += 1;
            try expectSampling(body, child);
        }
    }
    try std.testing.expect(parents >= 2);
    try std.testing.expectEqual(@as(usize, 1), children);
}

const SESSION_SAMPLING = Sampling{ .temperature = "\"temperature\":0.7", .top_p = "\"top_p\":0.8" };
const COOL_SAMPLING = Sampling{ .temperature = "\"temperature\":0.25", .top_p = "\"top_p\":0.8" };

test "L2 CLI sub-agent request overrides: a foreground Task sends the --temperature and --top-p the CLI was started with (#1569)" {
    try expectSubAgentSampling("{\\\"description\\\":\\\"child\\\",\\\"prompt\\\":\\\"CHILD\\\",\\\"subagent_type\\\":\\\"plain\\\"}", SESSION_SAMPLING);
}

test "L2 CLI sub-agent request overrides: a background Task sends the --temperature and --top-p the CLI was started with (#1569)" {
    try expectSubAgentSampling("{\\\"description\\\":\\\"child\\\",\\\"prompt\\\":\\\"CHILD\\\",\\\"subagent_type\\\":\\\"plain\\\",\\\"run_in_background\\\":true}", SESSION_SAMPLING);
}

test "L2 CLI sub-agent request overrides: a foreground Task's agent definition temperature lies on top of the CLI's, which keeps its top_p (#1569)" {
    try expectSubAgentSampling("{\\\"description\\\":\\\"child\\\",\\\"prompt\\\":\\\"CHILD\\\",\\\"subagent_type\\\":\\\"cool\\\"}", COOL_SAMPLING);
}

test "L2 CLI sub-agent request overrides: a background Task's agent definition temperature lies on top of the CLI's, which keeps its top_p (#1569)" {
    try expectSubAgentSampling("{\\\"description\\\":\\\"child\\\",\\\"prompt\\\":\\\"CHILD\\\",\\\"subagent_type\\\":\\\"cool\\\",\\\"run_in_background\\\":true}", COOL_SAMPLING);
}

fn expectSubAgentDropsResponseFormat(comptime task_arguments: []const u8) !void {
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    var server = try harness.MockServer.startCassette(&.{ taskSse(task_arguments), FINAL_SSE }, 0);
    defer server.stop();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const url = try server.urlOwned(aa);
    const base_url = try std.fmt.allocPrintSentinel(aa, "{s}/v1/chat/completions", .{url}, 0);
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "--permission", "bypassPermissions", "--model", "test-model", "--base-url", base_url.ptr, "--temperature", "0.7", "--response-format", "json_object", "-p", "hi" }, aa, noHelp);
    try std.testing.expect(config.parse_error == null);
    config.provider_kind = .openai;
    config.openai_protocol = .chat_completions;
    var io_rt = @import("platform").signal.threadedIo(aa, .{});
    defer io_rt.deinit();
    const app = try runner.app_root.App.init(aa, io_rt.io(), config, "test-key");
    defer app.deinit();

    try std.testing.expectEqual(@as(u8, 0), try runner.headless.run(app, aa, "PARENT delegate", null, false, null));
    try waitForAgentJobs(app);

    var parents: usize = 0;
    var children: usize = 0;
    for (0..server.requestCount()) |index| {
        const body = (server.requestAt(index) orelse return error.NoRequestCaptured).body();
        if (std.mem.indexOf(u8, body, "PARENT") != null) {
            parents += 1;
            try std.testing.expect(std.mem.indexOf(u8, body, "\"response_format\":{\"type\":\"json_object\"}") != null);
        } else if (std.mem.indexOf(u8, body, "CHILD") != null) {
            children += 1;
            try std.testing.expect(std.mem.indexOf(u8, body, "\"temperature\":0.7") != null);
            try std.testing.expect(std.mem.indexOf(u8, body, "response_format") == null);
        }
    }
    try std.testing.expect(parents >= 2);
    try std.testing.expectEqual(@as(usize, 1), children);
}

test "L2 CLI sub-agent request overrides: a foreground Task keeps --temperature but not the --response-format the CLI was started with" {
    try expectSubAgentDropsResponseFormat("{\\\"description\\\":\\\"child\\\",\\\"prompt\\\":\\\"CHILD\\\",\\\"subagent_type\\\":\\\"plain\\\"}");
}

test "L2 CLI sub-agent request overrides: a background Task keeps --temperature but not the --response-format the CLI was started with" {
    try expectSubAgentDropsResponseFormat("{\\\"description\\\":\\\"child\\\",\\\"prompt\\\":\\\"CHILD\\\",\\\"subagent_type\\\":\\\"plain\\\",\\\"run_in_background\\\":true}");
}

const core = @import("test_core");

fn teammateContext(app: *runner.app_root.App) core.tool_context.ToolContext {
    return .{
        .allocator = app.allocator,
        .session_id = app.session_id.asSlice(),
        .session = app.session_id,
        .api_client = &app.api_client,
        .provider = app.provider(),
        .tool_defs = app.tool_defs,
        .permission_ctx = &app.permission_ctx,
        .agents = &app.agents,
        .agent_jobs = &app.agent_jobs.?,
        .swarm = &app.swarm,
        .parent_model = app.config.model,
        .cwd_abs = app.cwdAbs(),
        .project_dir = app.cwdAbs(),
        .home_dir = app.homeDir(),
        .state_root = app.stateRoot(),
    };
}

test "L2 CLI in-process teammate request overrides: a teammate sends the --temperature and --top-p the CLI was started with (#1580)" {
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    var server = try harness.MockServer.startCassette(&.{FINAL_SSE}, 0);
    defer server.stop();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const url = try server.urlOwned(aa);
    const base_url = try std.fmt.allocPrintSentinel(aa, "{s}/v1/chat/completions", .{url}, 0);
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "--permission", "bypassPermissions", "--model", "test-model", "--base-url", base_url.ptr, "--temperature", "0.7", "--top-p", "0.8" }, aa, noHelp);
    try std.testing.expect(config.parse_error == null);
    config.provider_kind = .openai;
    config.openai_protocol = .chat_completions;
    var io_rt = @import("platform").signal.threadedIo(aa, .{});
    defer io_rt.deinit();
    const app = try runner.app_root.App.init(aa, io_rt.io(), config, "test-key");
    defer app.deinit();

    var ctx = teammateContext(app);
    app.allocator.free(try core.swarm_tools.executeTeamCreate(&ctx, "{\"name\":\"sampling\"}"));
    app.allocator.free(try core.agent_tool.execute(&ctx, "{\"subagent_type\":\"general-purpose\",\"prompt\":\"MEMBER\",\"name\":\"helper\"}"));
    const started = time.nowMs();
    while (server.requestCount() == 0) {
        if (time.nowMs() - started >= 20_000) return error.TeammateDidNotAsk;
        time.sleepMs(10);
    }
    const body = (server.requestAt(0) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, body, "MEMBER") != null);
    try expectSampling(body, SESSION_SAMPLING);
}
