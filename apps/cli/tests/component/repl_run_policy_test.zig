const std = @import("std");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const app_mod = @import("metacodes-runner").app_root;
const hosted_run = @import("../helpers/hosted_run.zig");
const core = @import("test_core");
const harness = @import("harness");
const pfs = @import("platform").fs;
const paths = @import("platform").paths;
const policy = cc.app_run_policy;
const abi = @import("agentcore-abi");
const evaluation_backend = core.evaluation_backend;
const a = std.testing.allocator;

const answer = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: [*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try a.dupeZ(u8, std.mem.span(raw)) else null;
        paths.setEnv(name, value);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            paths.setEnv(self.name, previous.ptr);
            a.free(previous);
        } else paths.unsetEnv(self.name);
    }
};

fn chdir(path: []const u8) !void {
    const z = try a.dupeZ(u8, path);
    defer a.free(z);
    if (pfs.chdir(z.ptr) != 0) return error.ChdirFailed;
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    io: std.Io.Threaded,
    guards: [4]EnvGuard,
    previous_cwd: []u8,
    app: *app_mod.App,
    server: *harness.MockServer,

    fn init(self: *Fixture, bodies: []const []const u8) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = std.heap.ArenaAllocator.init(a);
        errdefer self.arena.deinit();
        const alloc = self.arena.allocator();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try self.tmp.dir.realPath(std.testing.io, &root_buf)];
        const home = try std.fs.path.joinZ(alloc, &.{ root, "home" });
        const repo = try std.fs.path.join(alloc, &.{ root, "repo" });
        try self.tmp.dir.createDirPath(std.testing.io, "repo/.git");
        try self.tmp.dir.createDirPath(std.testing.io, "home/.claude/skills/alpha");
        try self.tmp.dir.writeFile(std.testing.io, .{
            .sub_path = "home/.claude/skills/alpha/SKILL.md",
            .data = "---\nname: alpha\ndescription: Run alpha\n---\nReport alpha without tools.\n",
        });
        self.guards = .{
            try EnvGuard.set("HOME", home.ptr),
            try EnvGuard.set("CODEX_HOME", (try std.fs.path.joinZ(alloc, &.{ home, ".codex" })).ptr),
            try EnvGuard.set("METACODES_NO_PROBE", "1"),
            try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
        };
        errdefer self.restoreEnv();
        self.previous_cwd = try core.util_fs.getCwd(a);
        errdefer a.free(self.previous_cwd);
        try chdir(repo);
        errdefer chdir(self.previous_cwd) catch {};
        self.server = try harness.MockServer.startCassette(bodies, 0);
        errdefer self.server.stop();
        const url = try self.server.urlOwned(alloc);
        const argv = [_][*:0]const u8{ "metacodes", "--base-url", (try alloc.dupeZ(u8, url)).ptr, "--model", "test-model", "--permission", "bypassPermissions" };
        const config = cli_args.parse(&argv, alloc);
        try std.testing.expect(config.parse_error == null);
        self.io = @import("platform").signal.threadedIo(alloc, .{});
        errdefer self.io.deinit();
        self.app = try app_mod.App.init(alloc, self.io.io(), config, "test-key");
    }

    fn restoreEnv(self: *Fixture) void {
        var i = self.guards.len;
        while (i > 0) {
            i -= 1;
            self.guards[i].restore();
        }
    }

    fn deinit(self: *Fixture) void {
        self.app.deinit();
        self.io.deinit();
        self.server.stop();
        chdir(self.previous_cwd) catch {};
        a.free(self.previous_cwd);
        self.restoreEnv();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn evaluation(self: *Fixture, max_tokens: u64, max_cost: f64) !evaluation_backend.RuntimeConfig {
        const bytes = try std.json.Stringify.valueAlloc(a, core.evaluation_backend.RuntimeMetadataFile{
            .schema_version = 3,
            .events_path = "events.jsonl",
            .run_id = "source-policy",
            .trial = 1,
            .suite_id = "repl",
            .task_id = "policy",
            .task_fingerprint = "task-fp",
            .model_provider = "anthropic",
            .model_id = "test-model",
            .model_fingerprint = "model-fp",
            .harness_config_id = "native",
            .harness_revision = "test",
            .harness_fingerprint = "harness-fp",
            .permission_mode = "bypassPermissions",
            .environment_fingerprint = "env-fp",
            .grader_fingerprint = "grader-fp",
            .allowed_tools = &.{"Read"},
            .max_metered_tokens = max_tokens,
            .max_cost_usd = max_cost,
        }, .{});
        defer a.free(bytes);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "metadata.json", .data = bytes });
        const alloc = self.arena.allocator();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try self.tmp.dir.realPath(std.testing.io, &root_buf)];
        const file = try std.fs.path.join(alloc, &.{ root, "metadata.json" });
        var runtime = try evaluation_backend.RuntimeConfig.fromFile(a, file);
        errdefer runtime.deinit();
        const events = try std.fs.path.joinZ(alloc, &.{ root, "events.jsonl" });
        const fd = pfs.open(events.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) return error.OpenFailed;
        runtime.events_fd = fd;
        return runtime;
    }

    fn project(self: *Fixture, source: policy.Source) !?*core.project_rule_activation.RunControl {
        var report: core.tool_observation_journal.OpenReport = .{};
        if (source == .macro) return null;
        const dir = self.app.sessionDir() orelse return null;
        return try core.project_rule_activation.RunControl.initWithOptions(a, dir, self.app.session_id, .{ .project_root = self.app.cwdAbs(), .abandoned_run = .record_abandoned, .abort = &self.app.abort, .report = &report });
    }
};

fn beginEvaluation(gpa: std.mem.Allocator, runtime: *evaluation_backend.RuntimeConfig, model: policy.ModelContext) !evaluation_backend.EvaluationBackend {
    runtime.configureBudgetReserve(model.max_input_tokens, model.max_output_tokens, model.model);
    return runtime.initEvaluation(gpa, runtime.nextMetadata(model.provider, model.model, model.permission_mode));
}

const Bindings = struct {
    project: ?*core.project_rule_activation.RunControl = null,
    evaluation: *evaluation_backend.RuntimeConfig,
    abort: *core.util_abort.AbortSignal,
    integrity_report: *core.test_integrity.Report,
    limits: policy.Limits,
};

fn applyConstraints(arena: std.mem.Allocator, options: *core.hosted_session.RunOptions, source: policy.Source, config: @import("metacodes-base").app.session_inputs.TurnPolicy, bindings: Bindings) !void {
    const bytes = try policy.constraintsJson(arena, source, config, bindings.limits, bindings.project != null, bindings.evaluation.parsed.value.allowed_tools);
    const patch = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    var failure: abi.auth_login.Failure = .{ .status = 0, .message = "" };
    defer if (failure.result) |result| std.heap.c_allocator.free(result);
    const parsed = try abi.run_controls.patchPolicy(arena, patch.object.get("policy").?, .{}, &failure);
    const project = if (patch.object.get("project_rules").?.bool) bindings.project else null;
    const measured = source == .prompt;
    try std.testing.expectEqual(measured, patch.object.contains("allowed_tools"));
    if (measured) try std.testing.expectEqualStrings("Read", patch.object.get("allowed_tools").?.array.items[0].string);
    options.control = .{
        .max_turns = bindings.limits.max_turns,
        .cost_budget_usd = parsed.cost_budget_usd,
        .execution_boundary = if (project) |c| c.executionBoundary() else null,
        .tool_observer = if (project) |c| c.observer() else null,
        .project_rule_gate = if (project) |c| c.formalGate() else null,
        .request_gate = if (measured) bindings.evaluation.requestGate(bindings.abort) else null,
        .execution_policy = if (measured) bindings.evaluation.toolExecutionPolicy() else null,
    };
    options.gates = .{
        .check_gate = parsed.check_gate,
        .isolated_verifier = parsed.isolated_verifier,
        .learning_turn = core.learning_turn.labelled(parsed.learning_turn, project),
        .test_integrity = if (parsed.test_integrity) |mode| .{ .mode = mode, .report = bindings.integrity_report } else null,
        .stall_gate = if (parsed.stall_gate) |stall| stall.mode else null,
        .delivery_cadence = parsed.delivery_cadence != null,
        .delivery_cadence_observe = if (parsed.delivery_cadence) |cadence| cadence.observe else false,
        .delivery_cadence_thresholds = if (parsed.delivery_cadence) |cadence| cadence.thresholds else .{},
        .progress_updates = patch.object.get("progress_updates").?.bool,
        .progress_updates_observe = parsed.progress_updates_observe,
    };
}

const Silent = struct {
    fn backend(self: *Silent) core.ui_backend.UiBackend {
        return .{ .ctx = self, .emit = emit, .poll = poll, .supports_async_wait_notice = false };
    }
    fn emit(_: *anyopaque, _: core.session_id.SessionId, _: core.ui_event.CoreEvent) void {}
    fn poll(_: *anyopaque, _: core.session_id.SessionId) ?core.ui_event.UiEvent {
        return null;
    }
};

fn expectTools(body: []const u8, restricted: bool) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expect(tools.len > 0);
    var read = false;
    var bash = false;
    for (tools) |tool| {
        const name = tool.object.get("name").?.string;
        read = read or std.mem.eql(u8, name, "Read");
        bash = bash or std.mem.eql(u8, name, "Bash");
        if (restricted) try std.testing.expectEqualStrings("Read", name);
    }
    try std.testing.expect(read);
    try std.testing.expectEqual(!restricted, bash);
}

test "L2 REPL run policy: prompt Skill macro prompt preserve native request bytes and restore tool ceilings" {
    var fx: Fixture = undefined;
    try fx.init(&.{ answer, answer, answer, answer, answer, answer, answer, answer });
    defer fx.deinit();
    const app = fx.app;
    var runtime = try fx.evaluation(1_000_000_000, 1_000_000);
    defer runtime.deinit();
    var silent = Silent{};
    const backend = silent.backend();
    var report = core.test_integrity.Report.init(a);
    defer report.deinit();
    const sources = [_]policy.Source{ .prompt, .skill, .macro, .prompt };
    for (sources, 0..) |source, i| {
        const synthetic: ?[]const u8 = if (source == .macro) "Continue the active goal." else null;
        switch (source) {
            .prompt => try app.conversation.appendText(.user, if (i == 0) "first prompt" else "last prompt"),
            .skill => try std.testing.expectEqual(core.skills_cli_adapter.SlashDisposition.run, try core.skills_cli_adapter.handleSlash(app, app.allocator, "alpha")),
            .macro => {},
        }
        const before_len = app.conversation.len();
        var baseline = try app.conversation.cloneInto(app.allocator);
        defer baseline.deinit();
        const control = try fx.project(source);
        defer if (control) |c| c.deinit();
        try std.testing.expectEqual(source != .macro, control != null);
        const context = synthetic;
        var native = hosted_run.buildRunOptions(app, context);
        native.max_turns = 7;
        native.cost_budget_usd = 12;
        if (control) |c| {
            native.execution_boundary = c.executionBoundary();
            native.tool_observer = c.observer();
            native.project_rule_gate = c.formalGate();
        }
        if (source == .prompt) {
            native.request_gate = runtime.requestGate(&app.abort);
            native.execution_policy = runtime.toolExecutionPolicy();
            native.stall_gate = .enforce;
        }
        const native_result = try core.agent_loop.run(&baseline, app.provider(), app.tool_defs, &app.permission_ctx, native, &backend, app.allocator);
        try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, native_result.stop_reason);
        const interaction = app.sessionInteraction();
        const turn = interaction.turn(interaction.ctx, app.permMode());
        var evaluation: ?evaluation_backend.EvaluationBackend = if (source == .prompt) try beginEvaluation(a, &runtime, turn.model) else null;
        defer if (evaluation) |*e| e.deinit();
        const effective_backend = if (evaluation) |*e| e.backend() else backend;
        var options = hosted_run.buildHostedOptions(app, context);
        try applyConstraints(fx.arena.allocator(), &options, source, turn.policy, .{
            .project = control,
            .evaluation = &runtime,
            .abort = &app.abort,
            .integrity_report = &report,
            .limits = .{ .max_turns = 7, .cost_budget_usd = 12 },
        });
        var bridge: core.hosted_session.BackendBridge = .{ .backend = &effective_backend };
        const result = try hosted_run.runHosted(app, options, bridge.sink(), bridge.input(), app.allocator);
        try std.testing.expectEqual(native_result.stop_reason, result.stop_reason);
        try std.testing.expectEqual(before_len + 1, app.conversation.len());
        try std.testing.expectEqual(baseline.len(), app.conversation.len());
        try std.testing.expectEqual((i + 1) * 2, fx.server.requestCount());
        const expected = fx.server.requestAt(i * 2).?.body();
        const actual = fx.server.requestAt(i * 2 + 1).?.body();
        try std.testing.expectEqualStrings(expected, actual);
        try expectTools(actual, source == .prompt);
        if (synthetic) |text| try std.testing.expect(std.mem.indexOf(u8, actual, text) != null);
        if (source == .skill) try std.testing.expect(std.mem.indexOf(u8, actual, "Report alpha without tools.") != null);
        if (evaluation) |*e| try runtime.appendEvaluation(e);
        if (control) |c| try c.finishRun("end_turn");
    }
    try std.testing.expectEqual(@as(u32, 2), runtime.invocation);
    try std.testing.expectEqual(@as(u64, 8), runtime.budget.used_metered_tokens);
}

test "L2 REPL run policy: omitted thresholds use kernel defaults and disabled gates clear session settings" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var config = cli_args.parse(&.{"metacodes"}, alloc);
    config.host_check_command = "exit 0";
    config.check_gate = true;
    config.check_gate_observe = true;
    config.check_gate_max = null;
    config.verifier_observe = true;
    config.learning_turn = true;
    config.test_integrity = true;
    config.delivery_cadence = true;
    config.delivery_cadence_first = null;
    config.delivery_cadence_second = null;
    config.stall_gate = .host_default;
    config.progress_updates_observe = true;
    var failure: abi.auth_login.Failure = .{ .status = 0, .message = "" };
    defer if (failure.result) |result| std.heap.c_allocator.free(result);
    const prompt = try policy.constraintsJson(alloc, .prompt, app_mod.turnPolicy(&config), .{ .max_turns = 7, .cost_budget_usd = 12 }, true, null);
    const patch = try std.json.parseFromSliceLeaky(std.json.Value, alloc, prompt, .{});
    const base = try abi.run_controls.patchPolicy(alloc, patch.object.get("policy").?, .{}, &failure);
    try std.testing.expectEqual(.enforce, base.check_gate.?.mode);
    try std.testing.expectEqual(core.check_gate.DEFAULT_MAX_CONTINUATIONS, base.check_gate.?.max_continuations);
    try std.testing.expectEqual(core.check_gate.CHECK_TIMEOUT_MS, base.check_gate.?.timeout_ms);
    try std.testing.expectEqual(.observe, base.isolated_verifier.?.mode);
    try std.testing.expectEqual(.enforce, base.stall_gate.?.mode);
    try std.testing.expectEqual(core.delivery_cadence.DEFAULT_FIRST_THRESHOLD, base.delivery_cadence.?.thresholds.first);
    try std.testing.expectEqual(core.delivery_cadence.DEFAULT_SECOND_THRESHOLD, base.delivery_cadence.?.thresholds.second);

    for ([_]policy.Source{ .skill, .macro }) |source| {
        const bytes = try policy.constraintsJson(alloc, source, app_mod.turnPolicy(&config), .{ .max_turns = 7, .cost_budget_usd = null }, true, null);
        const next = try std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{});
        const cleared = try abi.run_controls.patchPolicy(alloc, next.object.get("policy").?, base, &failure);
        try std.testing.expectEqual(source == .skill, next.object.get("journal").?.bool);
        try std.testing.expect(cleared.cost_budget_usd == null and cleared.check_gate == null);
        try std.testing.expect(cleared.isolated_verifier == null and cleared.learning_turn == null);
        try std.testing.expect(cleared.test_integrity == null and cleared.stall_gate == null);
        try std.testing.expect(cleared.delivery_cadence == null and !cleared.progress_updates_observe);
    }
}

test "L2 REPL run policy: the learning turn carries a METACODES_TASK_HINT set while the process runs, as UTF-8" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var config = cli_args.parse(&.{"metacodes"}, alloc);
    config.host_check_command = "exit 0";
    config.check_gate = true;
    config.learning_turn = true;
    defer paths.setEnvUtf8("METACODES_TASK_HINT", null) catch {};
    try paths.setEnvUtf8("METACODES_TASK_HINT", "任务-一");
    const prompt = try policy.constraintsJson(alloc, .prompt, app_mod.turnPolicy(&config), .{ .max_turns = 7, .cost_budget_usd = null }, true, null);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, alloc, prompt, .{});
    const learning = parsed.object.get("policy").?.object.get("learning_turn").?.object;
    try std.testing.expectEqualStrings("任务-一", learning.get("task_hint").?.string);
    try paths.setEnvUtf8("METACODES_TASK_HINT", null);
    const unset = try policy.constraintsJson(alloc, .prompt, app_mod.turnPolicy(&config), .{ .max_turns = 7, .cost_budget_usd = null }, true, null);
    const unset_parsed = try std.json.parseFromSliceLeaky(std.json.Value, alloc, unset, .{});
    try std.testing.expectEqualStrings("", unset_parsed.object.get("policy").?.object.get("learning_turn").?.object.get("task_hint").?.string);
}

test "L2 REPL run policy: replacing constraints clears every primary gate for Skill and macro" {
    var fx: Fixture = undefined;
    try fx.init(&.{answer});
    defer fx.deinit();
    var runtime = try fx.evaluation(1_000_000_000, 1_000_000);
    defer runtime.deinit();
    var report = core.test_integrity.Report.init(a);
    defer report.deinit();
    var config = fx.app.config;
    config.delivery_cadence = true;
    config.delivery_cadence_observe = true;
    config.delivery_cadence_first = 3;
    config.delivery_cadence_second = 5;
    config.progress_updates = true;
    config.progress_updates_observe = true;
    config.stall_gate = .observe;
    config.host_check_command = "exit 0";
    config.check_gate = true;
    config.check_gate_max = 2;
    config.verifier = true;
    config.verifier_model = "verifier-test";
    config.learning_turn = true;
    config.test_integrity = true;
    var options = hosted_run.buildHostedOptions(fx.app, null);
    const sources = [_]policy.Source{ .prompt, .skill, .macro, .prompt };
    for (sources) |source| {
        const control = try fx.project(source);
        defer if (control) |c| c.deinit();
        try applyConstraints(fx.arena.allocator(), &options, source, app_mod.turnPolicy(&config), .{
            .project = control,
            .evaluation = &runtime,
            .abort = &fx.app.abort,
            .integrity_report = &report,
            .limits = .{ .max_turns = 7, .cost_budget_usd = 12 },
        });
        try std.testing.expectEqual(@as(u32, 7), options.control.max_turns);
        try std.testing.expectEqual(@as(?f64, 12), options.control.cost_budget_usd);
        try std.testing.expectEqual(source != .macro, options.control.execution_boundary != null);
        try std.testing.expectEqual(source != .macro, options.control.tool_observer != null);
        const primary = source == .prompt;
        try std.testing.expectEqual(primary, options.control.request_gate != null);
        try std.testing.expectEqual(primary, options.control.execution_policy != null);
        try std.testing.expectEqual(primary, options.gates.check_gate != null);
        try std.testing.expectEqual(primary, options.gates.isolated_verifier != null);
        try std.testing.expectEqual(primary, options.gates.learning_turn != null);
        try std.testing.expectEqual(primary, options.gates.test_integrity != null);
        try std.testing.expectEqual(primary, options.gates.stall_gate != null);
        try std.testing.expectEqual(primary, options.gates.delivery_cadence);
        try std.testing.expectEqual(primary, options.gates.delivery_cadence_observe);
        try std.testing.expectEqual(primary, options.gates.progress_updates);
        try std.testing.expectEqual(primary, options.gates.progress_updates_observe);
        if (primary) {
            try std.testing.expectEqual(@as(u32, 3), options.gates.delivery_cadence_thresholds.first);
            try std.testing.expectEqual(@as(u32, 5), options.gates.delivery_cadence_thresholds.second);
            try std.testing.expectEqualStrings("exit 0", options.gates.check_gate.?.command);
            try std.testing.expectEqual(@as(u8, 2), options.gates.check_gate.?.max_continuations);
            try std.testing.expectEqualStrings("verifier-test", options.gates.isolated_verifier.?.model.?);
            try std.testing.expectEqual(&report, options.gates.test_integrity.?.report.?);
            try std.testing.expectEqualStrings(control.?.journal.runId(), options.gates.learning_turn.?.run_label);
        }
        if (control) |c| try c.finishRun("end_turn");
    }
    try std.testing.expectEqual(@as(usize, 0), fx.server.requestCount());
}

test "L2 REPL run policy: token and monetary evaluation limits refuse before the first request" {
    for ([_]struct { tokens: u64, usd: f64 }{
        .{ .tokens = 1, .usd = 1_000_000 },
        .{ .tokens = 1_000_000_000, .usd = 0.000000000001 },
    }) |limit| {
        var fx: Fixture = undefined;
        try fx.init(&.{answer});
        defer fx.deinit();
        var runtime = try fx.evaluation(limit.tokens, limit.usd);
        defer runtime.deinit();
        var report = core.test_integrity.Report.init(a);
        defer report.deinit();
        try fx.app.conversation.appendText(.user, "run under the evaluation ceiling");
        var options = hosted_run.buildHostedOptions(fx.app, null);
        try applyConstraints(fx.arena.allocator(), &options, .prompt, app_mod.turnPolicy(&fx.app.config), .{
            .evaluation = &runtime,
            .abort = &fx.app.abort,
            .integrity_report = &report,
            .limits = .{ .max_turns = 7, .cost_budget_usd = null },
        });
        var silent = Silent{};
        const backend = silent.backend();
        var bridge: core.hosted_session.BackendBridge = .{ .backend = &backend };
        const result = try hosted_run.runHosted(fx.app, options, bridge.sink(), bridge.input(), fx.app.allocator);
        try std.testing.expectEqual(core.agent_loop.StopReason.budget, result.stop_reason);
        try std.testing.expectEqual(core.util_abort.Reason.evaluation_budget, fx.app.abort.reason());
        try std.testing.expectEqual(@as(usize, 0), fx.server.requestCount());
        try std.testing.expectEqual(@as(usize, 1), fx.app.conversation.len());
    }
}

test "L2 REPL run policy: a provider cannot execute a tool outside the evaluation ceiling" {
    const attempt = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"denied\",\"name\":\"Bash\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\\\"printf denied > policy-denied.txt\\\"}\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var fx: Fixture = undefined;
    try fx.init(&.{ attempt, answer });
    defer fx.deinit();
    var runtime = try fx.evaluation(1_000_000_000, 1_000_000);
    defer runtime.deinit();
    var report = core.test_integrity.Report.init(a);
    defer report.deinit();
    try fx.app.conversation.appendText(.user, "use only the allowed tools");
    var options = hosted_run.buildHostedOptions(fx.app, null);
    try applyConstraints(fx.arena.allocator(), &options, .prompt, app_mod.turnPolicy(&fx.app.config), .{
        .evaluation = &runtime,
        .abort = &fx.app.abort,
        .integrity_report = &report,
        .limits = .{ .max_turns = 7, .cost_budget_usd = null },
    });
    var silent = Silent{};
    const backend = silent.backend();
    var bridge: core.hosted_session.BackendBridge = .{ .backend = &backend };
    const result = try hosted_run.runHosted(fx.app, options, bridge.sink(), bridge.input(), fx.app.allocator);
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), fx.server.requestCount());
    try expectTools(fx.server.requestAt(0).?.body(), true);
    try expectTools(fx.server.requestAt(1).?.body(), true);
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(std.testing.io, "repo/policy-denied.txt", .{}));
    var refused = false;
    for (fx.app.conversation.messages.items) |message| for (message.blocks) |block| {
        if (block == .tool_result and std.mem.eql(u8, block.tool_result.tool_use_id, "denied")) {
            try std.testing.expect(block.tool_result.is_error);
            refused = true;
        }
    };
    try std.testing.expect(refused);
}
