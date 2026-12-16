const std = @import("std");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const app_mod = @import("metacodes-runner").app_root;
const sdk = @import("agentcore-sdk");
const abi = @import("agentcore-abi");
const state_root = @import("metacodes-base").util.state_root;
const pfs = @import("platform").fs;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const time = @import("metacodes-base").util.time;
const harness = @import("harness");
const constraints = cc.repl_loop.run_policy;
const policy = cc.repl_foreground.run_policy;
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

    fn init(self: *Fixture) !void {
        state_root.resetForTest();
        abi.runtime_settings.resetForTest();
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = std.heap.ArenaAllocator.init(a),
            .root = undefined,
            .api = undefined,
            .runtime = undefined,
        };
        errdefer self.tmp.cleanup();
        errdefer self.arena.deinit();
        const scratch = self.arena.allocator();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try scratch.dupe(u8, root_buf[0..try self.tmp.dir.realPath(std.testing.io, &root_buf)]);
        self.api = try sdk.Api.discover();
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(try std.fs.path.join(scratch, &.{ self.root, "state" }));
        var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
        runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        runtime_config.settings = &settings;
        const tools = [_]wire.BytesViewV1{ sdk.bytesView("Read"), sdk.bytesView("Bash"), sdk.bytesView("CronCreate"), sdk.bytesView("Write") };
        runtime_config.builtin_tools = &tools;
        runtime_config.builtin_tool_count = tools.len;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        var runtime: ?*wire.RuntimeHandle = null;
        try std.testing.expectEqual(wire.STATUS_OK, self.api.runtime().create()(&runtime_config, null, &runtime, &diagnostic));
        self.runtime = runtime.?;
    }

    fn deinit(self: *Fixture) void {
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
        return cc.repl_foreground.Frontend.open(a, self.api, self.runtime, .{
            .provider_kind_code = wire.PROVIDER_ANTHROPIC,
            .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
            .api_key = "test-key",
            .base_url = try server.urlOwned(self.arena.allocator()),
            .workspace_root = self.root,
            .workspace_home = self.root,
            .model = "test-model",
            .allowed_tools = &.{ "Read", "Bash", "CronCreate", "Write" },
            .new_session_id = id,
            .reload_hooks = false,
            .run_journal_mode_code = wire.RUN_JOURNAL_DURABLE_WORKSPACE,
            .callback_flags = wire.CALLBACK_FLAGS_ALL,
        }, .{ .ctx = self, .send = notice });
    }

    fn notice(_: *anyopaque, _: []const u8) void {}

    fn evaluation(self: *Fixture, tokens: u64, cost: f64) !*policy.Evaluation {
        return self.evaluationTools(tokens, cost, &.{"Read"});
    }

    fn evaluationTools(self: *Fixture, tokens: u64, cost: f64, tools: []const []const u8) !*policy.Evaluation {
        const bytes = try std.json.Stringify.valueAlloc(a, .{
            .schema_version = 3,
            .events_path = "events.jsonl",
            .run_id = "abi-source",
            .trial = 1,
            .suite_id = "repl",
            .task_id = "c3",
            .task_fingerprint = "task",
            .model_provider = "anthropic",
            .model_id = "test-model",
            .model_fingerprint = "model",
            .harness_config_id = "test",
            .harness_revision = "test",
            .harness_fingerprint = "harness",
            .permission_mode = "bypassPermissions",
            .environment_fingerprint = "env",
            .grader_fingerprint = "grader",
            .allowed_tools = tools,
            .max_metered_tokens = tokens,
            .max_cost_usd = cost,
        }, .{});
        defer a.free(bytes);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "metadata.json", .data = bytes });
        const evaluation_backend = @import("metacodes-base").evaluation;
        var runtime = try evaluation_backend.fromFile(evaluation_backend.RuntimeConfig, a, try std.fs.path.join(self.arena.allocator(), &.{ self.root, "metadata.json" }));
        errdefer runtime.deinit();
        const path = try std.fs.path.joinZ(self.arena.allocator(), &.{ self.root, "events.jsonl" });
        const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        runtime.events_fd = fd;
        return policy.Evaluation.create(a, runtime);
    }

    fn bindSkill(self: *Fixture, session: *cc.abi_session.Session) !struct { id: []const u8, revision: []const u8 } {
        try self.tmp.dir.createDirPath(std.testing.io, ".agents/skills/alpha");
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".agents/skills/alpha/SKILL.md", .data = "---\nname: alpha\ndescription: Schedule a followup\n---\nSCHEDULE_IN_SKILL\n" });
        var query = std.mem.zeroes(wire.SkillCatalogQueryV1);
        query.struct_size = @sizeOf(wire.SkillCatalogQueryV1);
        query.workspace_root = sdk.bytesView(self.root);
        query.workspace_home = sdk.bytesView(self.root);
        query.workspace_epoch = sdk.bytesView("c3-repl");
        var catalog: ?*wire.SkillCatalogHandle = null;
        var bytes = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&bytes);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        try std.testing.expectEqual(wire.STATUS_OK, self.api.skill().resolveCatalog()(self.runtime, &query, &catalog, &bytes, &diagnostic));
        defer _ = self.api.skill().releaseCatalog()(catalog, &diagnostic);
        var decoded = try sdk.decodeSkillCatalog(a, bytes.ptr.?[0..@intCast(bytes.len)]);
        defer decoded.deinit();
        const grants = try a.alloc(wire.BytesViewV1, decoded.value.skills.len);
        defer a.free(grants);
        for (decoded.value.skills, grants) |skill, *grant| grant.* = sdk.bytesView(skill.skill_id);
        var granted = std.mem.zeroes(wire.SkillPolicyV1);
        granted.struct_size = @sizeOf(wire.SkillPolicyV1);
        granted.granted_skill_ids = grants.ptr;
        granted.granted_skill_id_count = grants.len;
        try std.testing.expectEqual(wire.STATUS_OK, self.api.skill().bindPolicy()(session.handle, catalog, &granted, &diagnostic));
        for (decoded.value.skills) |skill| {
            if (std.mem.eql(u8, skill.invocation_name, "alpha")) return .{
                .id = try self.arena.allocator().dupe(u8, skill.skill_id),
                .revision = try self.arena.allocator().dupe(u8, decoded.value.catalog_revision),
            };
        }
        return error.SkillNotFound;
    }
};

fn prepare(fx: *Fixture, source: constraints.Source, evaluation: ?*policy.Evaluation, checks: bool) !policy.Prepared {
    return prepareModel(fx, source, evaluation, checks, .{ .provider = "anthropic", .model = "test-model", .permission_mode = "bypassPermissions", .max_input_tokens = 200_000, .max_output_tokens = 32_000 });
}

fn loopBindings(abort: *AbortSignal, owner: ?*policy.Evaluation) policy.Bindings {
    return .{
        .journal_available = true,
        .evaluation = owner,
        .abort = abort,
        .limits = .{ .max_turns = 8, .cost_budget_usd = 12 },
        .model = .{ .provider = "anthropic", .model = "test-model", .permission_mode = "bypassPermissions", .max_input_tokens = 200_000, .max_output_tokens = 32_000 },
    };
}

test "L2 REPL loop driver: real goal turns use macro policy and restore the next prompt's evaluation" {
    const write = try toolSse("loop-write", "Bash", .{ .command = "echo macro-only> loop.txt" });
    defer a.free(write);
    const prompt_write = try toolSse("prompt-write", "Write", .{ .file_path = "prompt.txt", .content = "prompt-only" });
    defer a.free(prompt_write);
    var server = try harness.MockServer.startCassette(&.{ write, answer, answer, prompt_write, answer }, 0);
    defer server.stop();
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var frontend = try fx.open(server, "00112233445566778899ab01");
    defer frontend.close() catch unreachable;
    const owner = try fx.evaluationTools(1_000_000_000, 1_000_000, &.{"Write"});
    defer owner.release();
    var args = cli_args.parse(&.{"metacodes"}, fx.arena.allocator());
    args.host_check_command = "echo checked >> checks.txt";
    args.check_gate = true;
    const config = app_mod.turnPolicy(&args);
    var abort = AbortSignal.init();
    const bindings = loopBindings(&abort, owner);
    var goal: cc.repl_loop.goal_commands.Client = .{ .session = frontend.session() };
    try goal.apply(.{ .set = "continue the implementation" });
    var before = try goal.read(a);
    defer before.deinit();
    var remaining: u32 = 2;
    const driver: cc.repl_loop.loop_driver.Driver = .{ .gpa = a, .remaining = &remaining };
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 1;
    options.time_context_code = wire.TIME_CONTEXT_OFF;
    for ([_]u32{ 1, 0 }) |expected| {
        const result = (try driver.step(&frontend, &queue, config, bindings, options, .{})).?;
        try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
        try std.testing.expectEqual(expected, remaining);
    }
    try std.testing.expect(try driver.step(&frontend, &queue, config, bindings, options, .{}) == null);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    try std.testing.expectEqual(@as(u32, 0), owner.runtime.invocation);
    try std.testing.expectEqual(@as(u64, 0), owner.runtime.budget.used_metered_tokens);
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(std.testing.io, "checks.txt", .{}));
    const content = try fx.tmp.dir.readFileAlloc(std.testing.io, "loop.txt", a, .limited(1024));
    defer a.free(content);
    try std.testing.expectEqualStrings("macro-only", std.mem.trim(u8, content, " \r\n"));
    try expectTools(server, 0, false);
    try expectTools(server, 2, false);
    var after = try goal.read(a);
    defer after.deinit();
    try std.testing.expectEqualStrings(before.goal.?.id, after.goal.?.id);
    try std.testing.expectEqual(@as(u64, 10), after.goal.?.tokens_used);
    var transcript = try cc.transcript.Snapshot.read(a, fx.api, fx.runtime, fx.root, frontend.session().session_id, 1);
    defer transcript.deinit();
    try std.testing.expectEqual(@as(usize, 6), transcript.messages.len);
    var primary = try policy.Prepared.init(a, .prompt, config, bindings);
    defer primary.deinit();
    const result = try run(&frontend, .{ .text = &.{"return to the prompt"} }, &primary);
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    try std.testing.expectEqual(@as(usize, 5), server.requestCount());
    try expectOnly(server, 3, "Write");
    try std.testing.expectEqual(@as(u32, 1), owner.runtime.invocation);
    try std.testing.expectEqual(@as(u64, 6), owner.runtime.budget.used_metered_tokens);
    const checks = try fx.tmp.dir.readFileAlloc(std.testing.io, "checks.txt", a, .limited(1024));
    defer a.free(checks);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, checks, "checked"));
}

test "L2 REPL loop driver: Ctrl+B keeps history continuation and the next step reads the new foreground goal" {
    var server = try harness.MockServer.startCassette(&.{ answer, answer }, 0);
    defer server.stop();
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var frontend = try fx.open(server, "00112233445566778899ab02");
    defer frontend.close() catch unreachable;
    defer server.releaseGatedResponse();
    const owner = try fx.evaluation(1_000_000_000, 1_000_000);
    defer owner.release();
    var abort = AbortSignal.init();
    const bindings = loopBindings(&abort, owner);
    const config = app_mod.turnPolicy(&cli_args.parse(&.{"metacodes"}, fx.arena.allocator()));
    var goal: cc.repl_loop.goal_commands.Client = .{ .session = frontend.session() };
    try goal.apply(.{ .set = "old foreground goal" });
    var remaining: u32 = 2;
    const driver: cc.repl_loop.loop_driver.Driver = .{ .gpa = a, .remaining = &remaining };
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.time_context_code = wire.TIME_CONTEXT_OFF;
    const Control = struct {
        fn background(_: *anyopaque, control: *cc.repl_abi_host.RunControl) !void {
            const input = control.input();
            input.background(input.ctx);
        }
    };
    const result = (try driver.step(&frontend, &queue, config, bindings, options, .{
        .start_input = .{ .ctx = &fx, .start = Control.background },
    })).?;
    try std.testing.expectEqual(wire.STOP_BACKGROUNDED, result.stop_reason_code);
    try std.testing.expectEqual(@as(u32, 1), remaining);
    server.gateResponseAt(0);
    const next = cc.abi_session.Config{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
        .api_key = "test-key",
        .base_url = try server.urlOwned(fx.arena.allocator()),
        .workspace_root = fx.root,
        .workspace_home = fx.root,
        .model = "test-model",
        .allowed_tools = &.{ "Read", "Bash", "CronCreate", "Write" },
        .new_session_id = "00112233445566778899ab03",
        .reload_hooks = false,
        .callback_flags = wire.CALLBACK_FLAGS_ALL,
    };
    try frontend.handoff(next, options, "");
    try server.waitUntilResponseGated();
    try std.testing.expect(try driver.step(&frontend, &queue, config, bindings, options, .{}) == null);
    try std.testing.expectEqual(@as(u32, 1), remaining);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    server.releaseGatedResponse();
    const deadline = time.nowMs() + 10_000;
    while (frontend.background(0) == .running) {
        if (time.nowMs() >= deadline) return error.BackgroundDidNotFinish;
        time.sleepMs(10);
    }
    try std.testing.expect(frontend.background(0) == .completed);
    goal = .{ .session = frontend.session() };
    try goal.apply(.{ .set = "new foreground goal" });
    const current = (try driver.step(&frontend, &queue, config, bindings, options, .{})).?;
    try std.testing.expectEqual(wire.STOP_END_TURN, current.stop_reason_code);
    try std.testing.expectEqual(@as(u32, 0), remaining);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expectEqual(@as(u32, 0), owner.runtime.invocation);
    try std.testing.expectEqual(@as(u64, 0), owner.runtime.budget.used_metered_tokens);
    var old = try cc.transcript.Snapshot.read(a, fx.api, fx.runtime, fx.root, "00112233445566778899ab02", 1);
    defer old.deinit();
    var fresh = try cc.transcript.Snapshot.read(a, fx.api, fx.runtime, fx.root, "00112233445566778899ab03", 1);
    defer fresh.deinit();
    try std.testing.expectEqual(@as(usize, 2), old.messages.len);
    try std.testing.expectEqual(@as(usize, 2), fresh.messages.len);
    try std.testing.expect(old.messages[0].role == .user and fresh.messages[0].role == .user);
}

fn prepareModel(fx: *Fixture, source: constraints.Source, evaluation: ?*policy.Evaluation, checks: bool, model: constraints.ModelContext) !policy.Prepared {
    var args = cli_args.parse(&.{"metacodes"}, fx.arena.allocator());
    args.host_check_command = "printf 'checked\\n' >> checks.txt";
    args.check_gate = checks;
    const config = app_mod.turnPolicy(&args);
    var abort = AbortSignal.init();
    return policy.Prepared.init(a, source, config, .{
        .journal_available = true,
        .evaluation = evaluation,
        .abort = &abort,
        .limits = .{ .max_turns = 8, .cost_budget_usd = 12 },
        .model = model,
    });
}

fn run(frontend: *cc.repl_foreground.Frontend, request: cc.repl_foreground.Request, prepared: *const policy.Prepared) !wire.RunResultV1 {
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.time_context_code = wire.TIME_CONTEXT_OFF;
    return frontend.run(request, options, &queue, .{ .policy = prepared });
}

fn expectTools(server: *harness.MockServer, index: usize, limited: bool) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, server.requestAt(index).?.body(), .{});
    defer parsed.deinit();
    var bash = false;
    for (parsed.value.object.get("tools").?.array.items) |tool_def| {
        const name = tool_def.object.get("name").?.string;
        if (limited) try std.testing.expectEqualStrings("Read", name);
        bash = bash or std.mem.eql(u8, name, "Bash");
    }
    try std.testing.expectEqual(!limited, bash);
}

fn expectOnly(server: *harness.MockServer, index: usize, name: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, server.requestAt(index).?.body(), .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), tools.len);
    try std.testing.expectEqualStrings(name, tools[0].object.get("name").?.string);
}

test "L2 REPL C3 source: prompt real Skill due macro prompt restore gates, tools and measured budget" {
    const cron = try toolSse("c1", "CronCreate", .{ .prompt = "scheduled macro", .delaySeconds = 0, .recurring = false });
    defer a.free(cron);
    const first_write = try toolSse("w1", "Write", .{ .file_path = "first.txt", .content = "first" });
    defer a.free(first_write);
    const last_write = try toolSse("w2", "Write", .{ .file_path = "last.txt", .content = "last" });
    defer a.free(last_write);
    const macro_write = try toolSse("b1", "Bash", .{ .command = "printf macro > macro.txt" });
    defer a.free(macro_write);
    var server = try harness.MockServer.startCassette(&.{ first_write, answer, cron, answer, macro_write, answer, last_write, answer }, 0);
    defer server.stop();
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var frontend = try fx.open(server, "00112233445566778899aac1");
    defer frontend.close() catch unreachable;
    const owner = try fx.evaluationTools(1_000_000_000, 1_000_000, &.{"Write"});
    defer owner.release();
    const skill = try fx.bindSkill(frontend.session());
    {
        var compiled = try prepare(&fx, .prompt, owner, true);
        defer compiled.deinit();
        try std.testing.expectEqual(wire.STOP_END_TURN, (try run(&frontend, .{ .text = &.{"first prompt"} }, &compiled)).stop_reason_code);
    }
    try expectOnly(server, 0, "Write");
    {
        var compiled = try prepare(&fx, .skill, owner, true);
        defer compiled.deinit();
        var input = std.mem.zeroes(wire.RunInputV1);
        input.struct_size = @sizeOf(wire.RunInputV1);
        input.kind_code = wire.RUN_INPUT_SKILL;
        input.skill_id = sdk.bytesView(skill.id);
        input.catalog_revision = sdk.bytesView(skill.revision);
        try std.testing.expectEqual(wire.STOP_END_TURN, (try run(&frontend, .{ .typed = input }, &compiled)).stop_reason_code);
    }
    try expectTools(server, 2, false);
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(2).?.body(), "SCHEDULE_IN_SKILL") != null);
    var scheduled: cc.repl_loop.scheduled.Client = .{ .session = frontend.session() };
    var due = try scheduled.takeDue(a, 1);
    defer due.deinit();
    try std.testing.expectEqual(@as(usize, 1), due.value.prompts.len);
    try std.testing.expectEqualStrings("scheduled macro", due.value.prompts[0]);
    {
        var compiled = try prepare(&fx, .macro, owner, true);
        defer compiled.deinit();
        try std.testing.expectEqual(wire.STOP_END_TURN, (try run(&frontend, .{ .text = due.value.prompts }, &compiled)).stop_reason_code);
    }
    try expectTools(server, 4, false);
    {
        var compiled = try prepare(&fx, .prompt, owner, true);
        defer compiled.deinit();
        try std.testing.expectEqual(wire.STOP_END_TURN, (try run(&frontend, .{ .text = &.{"last prompt"} }, &compiled)).stop_reason_code);
    }
    try expectOnly(server, 6, "Write");
    const checks = try fx.tmp.dir.readFileAlloc(std.testing.io, "checks.txt", a, .limited(1024));
    defer a.free(checks);
    try std.testing.expectEqualStrings("checked\nchecked\n", checks);
    try std.testing.expectEqual(@as(u32, 2), owner.runtime.invocation);
    try std.testing.expectEqual(@as(u64, 12), owner.runtime.budget.used_metered_tokens);
    try std.testing.expectEqual(@as(usize, 8), server.requestCount());
    try fx.tmp.dir.access(std.testing.io, "macro.txt", .{});
    var history = try cc.transcript.Snapshot.read(a, fx.api, fx.runtime, fx.root, frontend.session().session_id, 1);
    defer history.deinit();
    try std.testing.expectEqual(@as(usize, 17), history.messages.len);
    try std.testing.expectEqualStrings("first prompt", history.messages[0].blocks[0].text.text);
    try std.testing.expectEqualStrings("/alpha", history.messages[4].blocks[0].text.text);
    try std.testing.expect(!history.messages[4].blocks[0].text.host_injected);
    try std.testing.expect(std.mem.indexOf(u8, history.messages[5].blocks[0].text.text, "SCHEDULE_IN_SKILL") != null);
    try std.testing.expect(history.messages[5].blocks[0].text.host_injected);
    try std.testing.expectEqualStrings("scheduled macro", history.messages[9].blocks[0].text.text);
    try std.testing.expectEqualStrings("last prompt", history.messages[13].blocks[0].text.text);
    const events = try fx.tmp.dir.readFileAlloc(std.testing.io, "events.jsonl", a, .limited(1024 * 1024));
    defer a.free(events);
    var starts: usize = 0;
    var finishes: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, events, '\n');
    while (lines.next()) |line| {
        const decoded = try std.json.parseFromSlice(std.json.Value, a, line, .{});
        defer decoded.deinit();
        try std.testing.expectEqualStrings(frontend.session().session_id, decoded.value.object.get("session_id").?.string);
        const event = decoded.value.object.get("event").?.object;
        if (event.get("run_started")) |started| {
            const metadata = started.object.get("metadata").?.object;
            try std.testing.expectEqual(@as(i64, @intCast(starts)), metadata.get("invocation").?.integer);
            try std.testing.expectEqualStrings("test-model", metadata.get("runtime_model_id").?.string);
            starts += 1;
        }
        if (event.get("run_finished")) |finished| {
            try std.testing.expectEqual(@as(i64, 0), finished.object.get("dropped_events").?.integer);
            finishes += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), starts);
    try std.testing.expectEqual(@as(usize, 2), finishes);
}

test "L2 REPL C3 source: overlapping leases share usage and ignore events after release" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const owner = try fx.evaluation(10, 100);
    defer owner.release();
    const model = constraints.ModelContext{ .provider = "test", .model = "test-model", .permission_mode = "default", .max_input_tokens = 4, .max_output_tokens = 2 };
    const session = "0123456789abcdef01234567";
    const request = sdk.RequestGateRequest{ .session_id = session, .run_id = 2, .max_input_tokens = 4, .max_output_tokens = 2 };
    const usage = sdk.CoreEvent{ .usage = .{ .input_tokens = 1, .output_tokens = 1, .cache_read_input_tokens = 1, .cache_creation_input_tokens = 1 } };
    {
        const second = try owner.gate(model);
        defer second.release();
        try std.testing.expect(try second.allows(second.ctx, request));
        {
            const first = try owner.gate(model);
            defer first.release();
            try policy.Evaluation.bind(first, session, 1);
            owner.observe(session, 1, &usage);
            try std.testing.expect(try second.allows(second.ctx, request));
        }
        owner.observe(session, 1, &usage);
        owner.observe(session, 2, &usage);
        try std.testing.expectEqual(@as(u64, 8), owner.runtime.budget.used_metered_tokens);
        try std.testing.expect(!try second.allows(second.ctx, request));
    }
    const events = try fx.tmp.dir.readFileAlloc(std.testing.io, "events.jsonl", a, .limited(1024 * 1024));
    defer a.free(events);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, events, "\"usage\""));
}

test "L2 REPL C3 source: token and dollar reserves deny the actual first request" {
    for ([_]bool{ false, true }) |dollars| {
        var server = try harness.MockServer.startCassette(&.{answer}, 0);
        defer server.stop();
        var fx: Fixture = undefined;
        try fx.init();
        defer fx.deinit();
        var frontend = try fx.open(server, "00112233445566778899aac2");
        defer frontend.close() catch unreachable;
        const owner = try fx.evaluation(if (dollars) 1_000_000_000 else 1, if (dollars) 0.000000000001 else 1_000_000);
        defer owner.release();
        var compiled = try prepare(&fx, .prompt, owner, false);
        defer compiled.deinit();
        const result = try run(&frontend, .{ .text = &.{"must stay before the network"} }, &compiled);
        try std.testing.expectEqual(wire.STOP_BUDGET, result.stop_reason_code);
        try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    }
}

test "L2 REPL C3 source: the evaluation tool ceiling prevents Bash file effects" {
    const bash = try toolSse("b1", "Bash", .{ .command = "touch forbidden" });
    defer a.free(bash);
    var server = try harness.MockServer.startCassette(&.{ bash, answer }, 0);
    defer server.stop();
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var frontend = try fx.open(server, "00112233445566778899aac3");
    defer frontend.close() catch unreachable;
    const owner = try fx.evaluation(1_000_000_000, 1_000_000);
    defer owner.release();
    var compiled = try prepare(&fx, .prompt, owner, false);
    defer compiled.deinit();
    try std.testing.expectEqual(wire.STOP_END_TURN, (try run(&frontend, .{ .text = &.{"try Bash"} }, &compiled)).stop_reason_code);
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(std.testing.io, "forbidden", .{}));
    try expectTools(server, 0, true);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
}

test "L2 REPL C3 source: Ctrl+B keeps the leased evaluation after caller policy and model buffers are freed" {
    var server = try harness.MockServer.startCassette(&.{ answer, answer }, 0);
    defer server.stop();
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var frontend = try fx.open(server, "00112233445566778899aac4");
    defer frontend.close() catch unreachable;
    defer server.releaseGatedResponse();
    const owner = try fx.evaluation(1_000_000_000, 1_000_000);
    var caller_owner: ?*policy.Evaluation = owner;
    defer if (caller_owner) |live| live.release();
    var source = source: {
        var model_arena = std.heap.ArenaAllocator.init(a);
        defer model_arena.deinit();
        break :source try prepareModel(&fx, .prompt, owner, false, .{
            .provider = try model_arena.allocator().dupe(u8, "anthropic"),
            .model = try model_arena.allocator().dupe(u8, "test-model"),
            .permission_mode = try model_arena.allocator().dupe(u8, "bypassPermissions"),
            .max_input_tokens = 200_000,
            .max_output_tokens = 32_000,
        });
    };
    var prepared_live = true;
    defer if (prepared_live) source.deinit();
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 8;
    options.time_context_code = wire.TIME_CONTEXT_OFF;
    const Control = struct {
        fn background(_: *anyopaque, control: *cc.repl_abi_host.RunControl) !void {
            const input = control.input();
            input.background(input.ctx);
        }
    };
    const result = try frontend.run(.{ .text = &.{"old prompt"} }, options, &queue, .{
        .policy = &source,
        .start_input = .{ .ctx = &fx, .start = Control.background },
    });
    try std.testing.expectEqual(wire.STOP_BACKGROUNDED, result.stop_reason_code);
    source.deinit();
    prepared_live = false;
    owner.release();
    caller_owner = null;
    server.gateResponseAt(0);
    const config = cc.abi_session.Config{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
        .api_key = "test-key",
        .base_url = try server.urlOwned(fx.arena.allocator()),
        .workspace_root = fx.root,
        .workspace_home = fx.root,
        .model = "test-model",
        .allowed_tools = &.{ "Read", "Bash", "CronCreate" },
        .new_session_id = "00112233445566778899aac5",
        .reload_hooks = false,
        .callback_flags = wire.CALLBACK_FLAGS_ALL,
    };
    try frontend.handoff(config, options, "");
    try server.waitUntilResponseGated();
    try expectTools(server, 0, true);
    try std.testing.expectEqual(@as(usize, 1), (try frontend.footerSnapshot(a)).agents.running);
    server.releaseGatedResponse();
    const current = try frontend.run(.{ .text = &.{"new prompt"} }, options, &queue, .{});
    try std.testing.expectEqual(wire.STOP_END_TURN, current.stop_reason_code);
    const deadline = time.nowMs() + 10_000;
    while (frontend.background(0) == .running) {
        if (time.nowMs() >= deadline) return error.BackgroundDidNotFinish;
        time.sleepMs(10);
    }
    try std.testing.expect(frontend.background(0) == .completed);
    try std.testing.expectEqual(@as(u64, 4), owner.runtime.budget.used_metered_tokens);
    try std.testing.expectEqual(@as(u32, 1), owner.runtime.invocation);
    try expectTools(server, 1, false);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    var old = try cc.transcript.Snapshot.read(a, fx.api, fx.runtime, fx.root, "00112233445566778899aac4", 1);
    defer old.deinit();
    var fresh = try cc.transcript.Snapshot.read(a, fx.api, fx.runtime, fx.root, "00112233445566778899aac5", 1);
    defer fresh.deinit();
    try std.testing.expectEqual(@as(usize, 2), old.messages.len);
    try std.testing.expectEqual(@as(usize, 2), fresh.messages.len);
    try frontend.close();
}
