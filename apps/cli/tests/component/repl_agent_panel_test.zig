const std = @import("std");
const cc = @import("cc");
const sdk = @import("agentcore-sdk");
const abi = @import("agentcore-abi");
const harness = @import("harness");
const pfs = @import("platform").fs;
const paths = @import("platform").paths;
const time = @import("metacodes-base").util.time;
const state_root = @import("metacodes-base").util.state_root;
const NativeJob = @import("metacodes-internal").core.agent_job_registry.AgentJobRegistry.JobSnapshot;
const panel = cc.repl_foreground.agent_panel;
const wire = sdk.types;
const a = std.testing.allocator;

const answer = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn toolSse(id: []const u8, name: []const u8, args: anytype) ![]u8 {
    const encoded = try std.json.Stringify.valueAlloc(a, args, .{});
    defer a.free(encoded);
    const quoted = try std.json.Stringify.valueAlloc(a, encoded, .{});
    defer a.free(quoted);
    return std.fmt.allocPrint(a, "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"tool\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
        "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
        "data: {{\"type\":\"message_stop\"}}\n\n", .{ id, name, quoted });
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    probe: ?*cc.repl_foreground.Frontend = null,
    during: ?panel.Snapshot = null,
    notices: usize = 0,
    probe_failed: bool = false,

    fn init(self: *Fixture) !void {
        state_root.resetForTest();
        abi.runtime_settings.resetForTest();
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .arena = std.heap.ArenaAllocator.init(a), .root = undefined, .api = undefined, .runtime = undefined };
        errdefer self.tmp.cleanup();
        errdefer self.arena.deinit();
        const scratch = self.arena.allocator();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try scratch.dupe(u8, root_buf[0..try self.tmp.dir.realPath(std.testing.io, &root_buf)]);
        self.api = try sdk.Api.discover();
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(try std.fs.path.join(scratch, &.{ self.root, "state" }));
        var config = std.mem.zeroes(wire.RuntimeConfigV1);
        config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        config.settings = &settings;
        const tools = [_]wire.BytesViewV1{ sdk.bytesView("Task"), sdk.bytesView("Bash"), sdk.bytesView("PushNotification") };
        config.builtin_tools = &tools;
        config.builtin_tool_count = tools.len;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        var runtime: ?*wire.RuntimeHandle = null;
        try std.testing.expectEqual(wire.STATUS_OK, self.api.runtime().create()(&config, null, &runtime, &diagnostic));
        self.runtime = runtime.?;
    }

    fn deinit(self: *Fixture) void {
        if (self.during) |*snapshot| snapshot.deinit();
        std.debug.assert(cc.abi_session.retryDeferredCloses());
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        std.debug.assert(self.api.runtime().destroy()(self.runtime, &diagnostic) == wire.STATUS_OK);
        self.api.bufferRelease()(&diagnostic);
        self.arena.deinit();
        self.tmp.cleanup();
        abi.runtime_settings.resetForTest();
        state_root.resetForTest();
    }

    fn open(self: *Fixture, server: *harness.MockServer, id: []const u8) !cc.repl_foreground.Frontend {
        return cc.repl_foreground.Frontend.open(a, self.api, self.runtime, try self.sessionConfig(server, id, "", null), .{ .ctx = self, .send = notice });
    }

    fn sessionConfig(self: *Fixture, server: *harness.MockServer, new_id: []const u8, saved_id: []const u8, rules: ?*const wire.PermissionRuleSetV1) !cc.abi_session.Config {
        return .{
            .provider_kind_code = wire.PROVIDER_ANTHROPIC,
            .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
            .api_key = "test-key",
            .base_url = try server.urlOwned(self.arena.allocator()),
            .workspace_root = self.root,
            .workspace_home = self.root,
            .model = "test-model",
            .allowed_tools = &.{ "Task", "Bash", "PushNotification" },
            .new_session_id = new_id,
            .saved_session_id = saved_id,
            .reload_hooks = false,
            .callback_flags = wire.CALLBACK_FLAGS_ALL,
            .permission_rules = rules,
        };
    }

    fn notice(ctx: *anyopaque, _: []const u8) void {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.notices += 1;
        self.during = (self.probe orelse return).agentSnapshot(a) catch {
            self.probe_failed = true;
            return;
        };
    }

    fn touch(self: *Fixture, path: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "" });
    }
};

fn run(frontend: *cc.repl_foreground.Frontend, text: []const u8, turns: u32) !wire.RunResultV1 {
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = turns;
    options.time_context_code = wire.TIME_CONTEXT_OFF;
    return frontend.run(.{ .text = &.{text} }, options, &queue, .{});
}

fn waitAction(frontend: *cc.repl_foreground.Frontend, status: @FieldType(sdk.protocol.AgentJob, "status"), tool: []const u8) !panel.Snapshot {
    const deadline = time.nowMs() + 10_000;
    while (time.nowMs() < deadline) {
        var snapshot = try frontend.agentSnapshot(a);
        if (snapshot.jobs.len == 1 and snapshot.jobs[0].status == status and snapshot.jobs[0].current_tool != null and std.mem.eql(u8, snapshot.jobs[0].current_tool.?, tool)) return snapshot;
        snapshot.deinit();
        time.sleepMs(10);
    }
    return error.AgentActionNotObserved;
}

fn renderNative(alloc: std.mem.Allocator, th: cc.tui_theme.Theme, jobs: []const NativeJob, now_ms: i64) ![]u8 {
    const views = try alloc.alloc(sdk.protocol.AgentJob, jobs.len);
    defer alloc.free(views);
    for (jobs, views) |job, *view| view.* = .{
        .kind = "agent",
        .id = job.id,
        .status = switch (job.status) {
            .running => .running,
            .done => .done,
            .failed => .failed,
            .killed => .killed,
        },
        .description = job.desc,
        .agent_type = job.agent_type,
        .foreground = job.foreground,
        .turns = job.turns,
        .tool_calls = job.tool_calls,
        .tokens = job.tokens,
        .started_ms = job.started_ms,
        .current_tool = job.current_tool,
        .current_tool_input = job.current_tool_input,
    };
    return panel.widget.render(alloc, th, views, now_ms);
}

fn expectNativeBytes(jobs: []const sdk.protocol.AgentJob, now_ms: i64) !void {
    const native_jobs = try a.alloc(NativeJob, jobs.len);
    defer a.free(native_jobs);
    for (jobs, native_jobs) |job, *native| native.* = .{
        .id = @constCast(job.id),
        .status = switch (job.status) {
            .running => .running,
            .done => .done,
            .failed => .failed,
            .killed => .killed,
        },
        .desc = @constCast(job.description),
        .agent_type = @constCast(job.agent_type),
        .foreground = job.foreground,
        .turns = job.turns,
        .tool_calls = job.tool_calls,
        .current_turn = 0,
        .tokens = job.tokens,
        .started_ms = job.started_ms,
        .current_tool = @constCast(job.current_tool.?),
        .current_tool_input = @constCast(job.current_tool_input.?),
    };
    for ([_]cc.tui_theme.Theme{ cc.tui_theme.monochrome, cc.tui_theme.dark, cc.tui_theme.light }) |theme| {
        const native = try renderNative(a, theme, native_jobs, now_ms);
        defer a.free(native);
        const actual = try panel.widget.render(a, theme, jobs, now_ms);
        defer a.free(actual);
        try std.testing.expectEqualStrings(native, actual);
    }
}

test "L2 REPL agent panel: concurrent foreground and background tools retain scoped actions and copied snapshots" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const background_task = try toolSse("ta", "Task", .{ .description = "background alpha", .prompt = "run alpha", .run_in_background = true });
    defer a.free(background_task);
    const foreground_task = try toolSse("tb", "Task", .{ .description = "foreground beta", .prompt = "run beta" });
    defer a.free(foreground_task);
    const bash_a = try toolSse("ba", "Bash", .{ .command = ": > panel-a-started; while [ ! -f panel-a-release ]; do sleep 0.02; done" });
    defer a.free(bash_a);
    const bash_b = try toolSse("bb", "Bash", .{ .command = ": > panel-b-started; while [ ! -f panel-b-release ]; do sleep 0.02; done" });
    defer a.free(bash_b);
    var first = try harness.MockServer.startCassette(&.{ background_task, bash_a, answer }, 0);
    defer first.stop();
    var second = try harness.MockServer.startCassette(&.{ foreground_task, bash_b, answer }, 0);
    defer second.stop();
    first.gateResponseAt(1);
    second.gateResponseAt(1);
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var owner = try fx.open(first, "00112233445566778899acd1");
    defer owner.close() catch unreachable;
    var other = try fx.open(second, "00112233445566778899acd2");
    defer other.close() catch unreachable;
    var empty = try fx.open(first, "00112233445566778899acd3");
    defer empty.close() catch unreachable;
    defer {
        first.releaseGatedResponse();
        second.releaseGatedResponse();
        fx.touch("panel-a-release") catch {};
        fx.touch("panel-b-release") catch {};
    }
    const Worker = struct {
        frontend: *cc.repl_foreground.Frontend,
        result: anyerror!wire.RunResultV1 = error.NotFinished,

        fn execute(self: *@This()) void {
            self.result = run(self.frontend, "delegate beta", 1);
        }
    };
    var worker = Worker{ .frontend = &other };
    const thread = try @import("platform").thread.spawn(.full, Worker.execute, .{&worker});
    var joined = false;
    defer if (!joined) {
        second.releaseGatedResponse();
        fx.touch("panel-b-release") catch {};
        other.session().abort(1);
        thread.join();
    };
    try std.testing.expectEqual(wire.STOP_MAX_TURNS, (try run(&owner, "delegate alpha", 1)).stop_reason_code);
    try first.waitUntilResponseGated();
    try second.waitUntilResponseGated();
    var initializing_a = try waitAction(&owner, .running, "");
    defer initializing_a.deinit();
    var initializing_b = try waitAction(&other, .running, "");
    defer initializing_b.deinit();
    try std.testing.expect(!initializing_a.jobs[0].foreground);
    try std.testing.expect(initializing_b.jobs[0].foreground);
    const initializing = try initializing_a.render(a, cc.tui_theme.monochrome, 0);
    defer a.free(initializing);
    try std.testing.expect(std.mem.indexOf(u8, initializing, "Initializing…") != null);
    first.releaseGatedResponse();
    second.releaseGatedResponse();
    var active_a = try waitAction(&owner, .running, "Bash");
    defer active_a.deinit();
    var active_b = try waitAction(&other, .running, "Bash");
    defer active_b.deinit();
    try std.testing.expect(std.mem.indexOf(u8, active_a.jobs[0].current_tool_input.?, "panel-a-release") != null);
    try std.testing.expect(std.mem.indexOf(u8, active_b.jobs[0].current_tool_input.?, "panel-b-release") != null);
    try std.testing.expectEqualStrings(initializing_a.jobs[0].id, active_a.jobs[0].id);
    try std.testing.expectEqualStrings(initializing_b.jobs[0].id, active_b.jobs[0].id);
    try std.testing.expectEqualStrings("00112233445566778899acd1", &active_a.session_id);
    try std.testing.expectEqualStrings("00112233445566778899acd2", &active_b.session_id);
    const started_a = try std.fs.path.joinZ(fx.arena.allocator(), &.{ fx.root, "panel-a-started" });
    const started_b = try std.fs.path.joinZ(fx.arena.allocator(), &.{ fx.root, "panel-b-started" });
    const started_deadline = time.nowMs() + 10_000;
    while ((!pfs.exists(started_a.ptr) or !pfs.exists(started_b.ptr)) and time.nowMs() < started_deadline) time.sleepMs(10);
    try std.testing.expect(pfs.exists(started_a.ptr) and pfs.exists(started_b.ptr));
    var isolated = try empty.agentSnapshot(a);
    defer isolated.deinit();
    try std.testing.expectEqual(@as(usize, 0), isolated.jobs.len);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, owner.agentSnapshot(failing.allocator()));
    try expectNativeBytes(active_a.jobs, active_a.jobs[0].started_ms + 3000);
    try expectNativeBytes(active_b.jobs, active_b.jobs[0].started_ms + 3000);
    const request = try std.json.Stringify.valueAlloc(a, .{ .kind = "agent", .id = active_a.jobs[0].id }, .{});
    defer a.free(request);
    var out = std.mem.zeroes(wire.OwnedBytesV1);
    defer fx.api.bufferRelease()(&out);
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer fx.api.bufferRelease()(&diagnostic);
    try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, fx.api.jobs().describe()(empty.session().handle, sdk.bytesView(request), &out, &diagnostic));
    fx.api.bufferRelease()(&out);
    fx.api.bufferRelease()(&diagnostic);
    try std.testing.expectEqual(wire.STATUS_OK, fx.api.jobs().cancel()(owner.session().handle, sdk.bytesView(request), &out, &diagnostic));
    var killed = try waitAction(&owner, .killed, "Bash");
    defer killed.deinit();
    const finished = try killed.render(a, cc.tui_theme.monochrome, time.nowMs());
    defer a.free(finished);
    try std.testing.expect(std.mem.indexOf(u8, finished, "Done") != null);
    try std.testing.expect(std.mem.indexOf(u8, finished, "Bash:") == null);
    try fx.touch("panel-b-release");
    thread.join();
    joined = true;
    try std.testing.expectEqual(wire.STOP_MAX_TURNS, (try worker.result).stop_reason_code);
    try std.testing.expectEqual(@as(usize, 2), first.requestCount());
    try std.testing.expectEqual(@as(usize, 3), second.requestCount());
    var history_a = try cc.transcript.Snapshot.read(a, fx.api, fx.runtime, fx.root, owner.session().session_id, 1);
    defer history_a.deinit();
    var history_b = try cc.transcript.Snapshot.read(a, fx.api, fx.runtime, fx.root, other.session().session_id, 1);
    defer history_b.deinit();
    try std.testing.expectEqual(@as(usize, 3), history_a.messages.len);
    try std.testing.expectEqual(@as(usize, 3), history_b.messages.len);
    try owner.close();
    const kept = try active_a.render(a, cc.tui_theme.monochrome, active_a.jobs[0].started_ms + 3000);
    defer a.free(kept);
    try std.testing.expect(std.mem.indexOf(u8, kept, "panel-a-release") != null);
}

test "L2 REPL agent panel: notification reads own their payload through close without extra requests" {
    const task = try toolSse("t1", "Task", .{ .description = "retained child", .prompt = "answer", .run_in_background = true });
    defer a.free(task);
    const notify = try toolSse("n1", "PushNotification", .{ .message = "inspect agents" });
    defer a.free(notify);
    var server = try harness.MockServer.startCassette(&.{ task, answer, notify, answer }, 0);
    defer server.stop();
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var frontend = try fx.open(server, "00112233445566778899acd4");
    defer frontend.close() catch unreachable;
    try std.testing.expectEqual(wire.STOP_MAX_TURNS, (try run(&frontend, "delegate once", 1)).stop_reason_code);
    var done = try waitAction(&frontend, .done, "");
    defer done.deinit();
    fx.probe = &frontend;
    try std.testing.expectEqual(wire.STOP_END_TURN, (try run(&frontend, "notify now", 3)).stop_reason_code);
    fx.probe = null;
    try std.testing.expectEqual(@as(usize, 1), fx.notices);
    try std.testing.expect(!fx.probe_failed);
    try std.testing.expectEqual(@as(usize, 1), fx.during.?.jobs.len);
    try std.testing.expectEqualStrings(done.jobs[0].id, fx.during.?.jobs[0].id);
    try std.testing.expectEqual(@as(usize, 4), server.requestCount());
    var history = try cc.transcript.Snapshot.read(a, fx.api, fx.runtime, fx.root, frontend.session().session_id, 1);
    defer history.deinit();
    try std.testing.expectEqual(@as(usize, 7), history.messages.len);
    try frontend.close();
    const kept = try fx.during.?.render(a, cc.tui_theme.monochrome, 0);
    defer a.free(kept);
    try std.testing.expect(std.mem.indexOf(u8, kept, "Done") != null);
}

fn bearer(config: cc.abi_session.Config) !cc.abi_session.Config {
    var routed = config;
    routed.auth_scheme = try cc.abi_session.AuthScheme.of("bearer");
    return routed;
}

test "L2 REPL /resume takes back a Session kept alive by a running sub-agent, opened with permission rules" {
    const task = try toolSse("t1", "Task", .{ .description = "slow child", .prompt = "answer", .run_in_background = true });
    defer a.free(task);
    var server = try harness.MockServer.startCassette(&.{ task, answer, answer, answer }, 0);
    defer server.stop();
    server.gateResponseAt(1);
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const deny = [_]wire.BytesViewV1{sdk.bytesView("PushNotification")};
    var rules = std.mem.zeroes(wire.PermissionRuleSetV1);
    rules.struct_size = @sizeOf(wire.PermissionRuleSetV1);
    rules.deny = &deny;
    rules.deny_count = deny.len;
    const first = "00112233445566778899acd7";
    const opened = try bearer(try fx.sessionConfig(server, first, "", &rules));
    var frontend = try cc.repl_foreground.Frontend.open(a, fx.api, fx.runtime, opened, .{ .ctx = &fx, .send = Fixture.notice });
    defer frontend.close() catch unreachable;
    try frontend.syncForeground(.{ .route = .{
        .provider_kind_code = opened.provider_kind_code,
        .base_url = opened.base_url,
        .api_key = opened.api_key,
        .model = opened.model,
        .auth_scheme = opened.auth_scheme,
    }, .effort = null });
    try std.testing.expectEqual(wire.STOP_MAX_TURNS, (try run(&frontend, "delegate and wait", 1)).stop_reason_code);
    try server.waitUntilResponseGated();
    try frontend.replace(try bearer(try fx.sessionConfig(server, "00112233445566778899acd8", "", &rules)));
    try std.testing.expectEqual(@as(usize, 1), frontend.retiredCount());
    try frontend.replace(try bearer(try fx.sessionConfig(server, "", first, &rules)));
    try std.testing.expectEqualStrings(first, frontend.session().session_id);
    try std.testing.expectEqual(@as(usize, 0), frontend.retiredCount());
    server.releaseGatedResponse();
    var done = try waitAction(&frontend, .done, "");
    defer done.deinit();
}

test "L2 REPL agent panel: known vectors preserve native bytes, folding and unknown activity semantics" {
    const previous = if (std.c.getenv("TMUX")) |raw| try a.dupeZ(u8, std.mem.span(raw)) else null;
    defer if (previous) |value| {
        paths.setEnv("TMUX", value.ptr);
        a.free(value);
    } else paths.unsetEnv("TMUX");
    paths.unsetEnv("TMUX");
    const base: sdk.protocol.AgentJob = .{ .kind = "agent", .id = "golden", .description = "Inspect 模块", .agent_type = "Explore", .foreground = false, .status = .running, .turns = 1, .tool_calls = 1, .tokens = 17300, .started_ms = 1000, .current_tool = "Read", .current_tool_input = "{\"file_path\":\"/tmp/文件.zig\"}" };
    const golden = try panel.widget.render(a, cc.tui_theme.monochrome, &.{base}, 4000);
    defer a.free(golden);
    try std.testing.expectEqualStrings("* Running 1 Explore agent…\n   \\ Inspect 模块 · 1 tool use · 17.3k tokens\n      \\ Read: /tmp/文件.zig\n     (ctrl+b to run in background)\n", golden);
    var jobs: [5]sdk.protocol.AgentJob = undefined;
    for (&jobs, 0..) |*job, i| {
        job.* = base;
        job.agent_type = if (i % 2 == 0) "Explore" else "Plan";
        job.foreground = i % 2 == 0;
    }
    for ([_]@FieldType(sdk.protocol.AgentJob, "status"){ .running, .done, .failed, .killed }) |status| {
        for (&jobs) |*job| job.status = status;
        for ([_]usize{ 0, 1, 3, 5 }) |len| {
            for ([_]i64{ 0, 4000 }) |now| try expectNativeBytes(jobs[0..len], now);
        }
    }
    var unknown = base;
    unknown.current_tool = null;
    unknown.current_tool_input = null;
    const working = try panel.widget.render(a, cc.tui_theme.monochrome, &.{unknown}, 0);
    defer a.free(working);
    try std.testing.expect(std.mem.indexOf(u8, working, "Working…") != null);
    try std.testing.expect(std.mem.indexOf(u8, working, "Initializing") == null);
    unknown.current_tool = "";
    const starting = try panel.widget.render(a, cc.tui_theme.monochrome, &.{unknown}, 0);
    defer a.free(starting);
    try std.testing.expect(std.mem.indexOf(u8, starting, "Initializing…") != null);
    unknown.current_tool = "Read";
    const named = try panel.widget.render(a, cc.tui_theme.monochrome, &.{unknown}, 0);
    defer a.free(named);
    try std.testing.expect(std.mem.indexOf(u8, named, "Read") != null);
    try std.testing.expect(std.mem.indexOf(u8, named, "Read:") == null);
}

const SkillSwitch = struct {
    off: []const u8 = "",

    const State = enum { on, name_only, user_invocable_only, off };

    pub fn overrideState(self: *const SkillSwitch, name: []const u8) State {
        return if (std.mem.eql(u8, name, self.off)) .off else .on;
    }
};

test "L2 REPL a Skill policy binds while a background sub-agent of the Session is still running" {
    const task = try toolSse("t1", "Task", .{ .description = "slow child", .prompt = "answer", .run_in_background = true });
    defer a.free(task);
    var server = try harness.MockServer.startCassette(&.{ task, answer, answer, answer }, 0);
    defer server.stop();
    server.gateResponseAt(1);
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    for ([_][]const u8{ "kept-skill", "gone-skill" }) |name| {
        const dir = try std.fs.path.join(a, &.{ ".agents", "skills", name });
        defer a.free(dir);
        try fx.tmp.dir.createDirPath(std.testing.io, dir);
        const file = try std.fs.path.join(a, &.{ dir, "SKILL.md" });
        defer a.free(file);
        const body = try std.fmt.allocPrint(a, "---\nname: {s}\ndescription: {s} description\n---\nSteps.\n", .{ name, name });
        defer a.free(body);
        try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file, .data = body });
    }
    var switches: SkillSwitch = .{};
    const catalog = try cc.repl_skill_catalog.Catalog.resolve(a, fx.api, fx.runtime, .{
        .workspace_root = fx.root,
        .workspace_home = fx.root,
        .cwd = fx.root,
        .repo_root = fx.root,
        .state_root = "",
    }, &switches);
    defer catalog.destroy(a);
    try std.testing.expect(catalog.find("gone-skill") != null);

    var config = try bearer(try fx.sessionConfig(server, "00112233445566778899acd9", "", null));
    config.skill_catalog = catalog.handle;
    config.skill_policy = &catalog.policy;
    config.skill_policy_version = catalog.version;
    var frontend = try cc.repl_foreground.Frontend.open(a, fx.api, fx.runtime, config, .{ .ctx = &fx, .send = Fixture.notice });
    defer frontend.close() catch unreachable;
    try std.testing.expectEqual(wire.STOP_MAX_TURNS, (try run(&frontend, "delegate and wait", 1)).stop_reason_code);
    try server.waitUntilResponseGated();

    switches.off = "gone-skill";
    catalog.regrant(&switches);
    var reason: cc.repl_skill_catalog.Reason = .{};
    const bound = frontend.syncSkills(catalog, &reason);
    if (!bound) std.debug.print("refused while the sub-agent runs: {s}\n", .{reason.text()});
    try std.testing.expect(bound);

    server.releaseGatedResponse();
    var done = try waitAction(&frontend, .done, "");
    defer done.deinit();
    _ = try run(&frontend, "after the child", 1);
    const last = (server.lastRequest() orelse return error.MissingRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, last, "kept-skill") != null);
    try std.testing.expect(std.mem.indexOf(u8, last, "gone-skill") == null);
}
