//! Versioned evaluation-event projection for harness experiments.
//!
//! CoreEvent is the internal UI/runtime protocol and may evolve with the app.
//! EvalEvent is a deliberately smaller, stable measurement protocol. This
//! backend projects semantic CoreEvents into NDJSON envelopes without storing
//! raw tool inputs or results: only sizes, SHA-256 digests, timing and error
//! categories leave the process. Use TeeBackend to attach it to a normal UI.

const std = @import("std");
const pfs = @import("platform").fs;
const ui_backend = @import("metacodes-guard").core.protocol.ui_backend;
const util_time = @import("metacodes-base").util.time;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const request_gate = @import("request_gate.zig");
const ToolExecutionPolicy = @import("../tools/context.zig").ToolExecutionPolicy;
const jev_advisor = @import("metacodes-jev").advisor;

const CoreEvent = ui_backend.CoreEvent;
const UiEvent = ui_backend.UiEvent;
const UiBackend = ui_backend.UiBackend;
const SessionId = ui_backend.SessionId;
const shared = @import("metacodes-base").evaluation;

pub const SCHEMA_VERSION = shared.SCHEMA_VERSION;
pub const MAX_ARTIFACT_BYTES = shared.MAX_ARTIFACT_BYTES;
pub const RunMetadata = shared.RunMetadata;
pub const RuntimeMetadataFile = shared.RuntimeMetadataFile;
pub const EvaluationBudget = shared.EvaluationBudget;

pub const RuntimeConfig = struct {
    allocator: std.mem.Allocator,
    parsed: std.json.Parsed(RuntimeMetadataFile),
    invocation: u32 = 0,
    events_fd: ?pfs.Fd = null,
    budget: EvaluationBudget = .{},

    pub fn fromEnvironment(allocator: std.mem.Allocator) !?RuntimeConfig {
        return shared.fromEnvironment(RuntimeConfig, allocator);
    }

    pub fn fromFile(allocator: std.mem.Allocator, path: []const u8) !RuntimeConfig {
        return shared.fromFile(RuntimeConfig, allocator, path);
    }

    pub fn toolExecutionPolicy(self: *const RuntimeConfig) ?ToolExecutionPolicy {
        if (self.parsed.value.allowed_tools == null) return null;
        return .{
            .ctx = @ptrCast(self),
            .allowsToolFn = allowsEvaluationTool,
            .allowsInvocationFn = allowsEvaluationInvocation,
        };
    }

    fn allowsEvaluationTool(raw: *const anyopaque, name: []const u8) bool {
        const self: *const RuntimeConfig = @ptrCast(@alignCast(raw));
        const allowed_tools = self.parsed.value.allowed_tools orelse return true;
        for (allowed_tools) |allowed| {
            if (std.mem.eql(u8, name, allowed)) return true;
        }
        return false;
    }

    fn allowsEvaluationInvocation(
        raw: *const anyopaque,
        name: []const u8,
        _: []const u8,
    ) bool {
        return allowsEvaluationTool(raw, name);
    }

    pub fn deinit(self: *RuntimeConfig) void {
        if (self.events_fd) |fd| pfs.close(fd);
        self.events_fd = null;
        self.parsed.deinit();
    }

    pub fn nextMetadata(
        self: *RuntimeConfig,
        runtime_model_provider: []const u8,
        runtime_model_id: []const u8,
        runtime_permission_mode: []const u8,
    ) RunMetadata {
        return shared.nextMetadata(self, runtime_model_provider, runtime_model_id, runtime_permission_mode);
    }

    pub fn eventsPath(self: *const RuntimeConfig) []const u8 {
        return self.parsed.value.events_path;
    }

    pub fn appendEvaluation(self: *const RuntimeConfig, evaluation: *EvaluationBackend) !void {
        const fd = self.events_fd orelse return error.MissingEvaluationArtifactFd;
        try evaluation.appendToFd(fd);
    }

    pub fn initEvaluation(
        self: *RuntimeConfig,
        allocator: std.mem.Allocator,
        metadata: RunMetadata,
    ) !EvaluationBackend {
        const fd = self.events_fd orelse return error.MissingEvaluationArtifactFd;
        var evaluation = EvaluationBackend.initStreaming(allocator, metadata, fd);
        evaluation.budget = &self.budget;
        return evaluation;
    }

    pub fn configureBudgetReserve(
        self: *RuntimeConfig,
        max_input_tokens: u64,
        max_output_tokens: u64,
        model: []const u8,
    ) void {
        self.budget.configureRequestReserve(max_input_tokens, max_output_tokens, model);
    }

    pub fn requestGate(
        self: *RuntimeConfig,
        abort: *AbortSignal,
    ) request_gate.Gate {
        return self.budget.gate(abort);
    }
};

pub const EvalEvent = shared.EvalEvent;

pub const ScopedRecallEvidence = struct {
    schema_version: []const u8,
    status: []const u8,
    query_sha256: [64]u8,
    result_count: usize,
    injected_count: usize,
    injected_bytes: usize,
    injection_sha256: [64]u8,
    /// Present when a System-One advisor judged the recall candidates.
    system_one: ?SystemOneEvidence = null,
};

pub const SystemOneEvidence = struct {
    audit: jev_advisor.Audit,
    actuated: bool,
    judged: u32,
    positive: u32,
    changed: u32,
};

pub const Envelope = shared.Envelope;

pub const EvaluationBackend = struct {
    allocator: std.mem.Allocator,
    metadata: RunMetadata,
    lines: std.ArrayList(u8) = .empty,
    sequence: u64 = 0,
    started_ns: i128,
    trace_id: [12]u8 = .{0} ** 12,
    has_trace_id: bool = false,
    run_started: bool = false,
    dropped_events: u64 = 0,
    sink_fd: ?pfs.Fd = null,
    flushed_len: usize = 0,
    budget: ?*EvaluationBudget = null,
    pending_scoped_recall: ?ScopedRecallEvidence = null,
    scoped_recall_emitted: bool = false,

    pub fn init(allocator: std.mem.Allocator, metadata: RunMetadata) EvaluationBackend {
        return .{
            .allocator = allocator,
            .metadata = metadata,
            .started_ns = util_time.nowNs(),
        };
    }

    pub fn initStreaming(
        allocator: std.mem.Allocator,
        metadata: RunMetadata,
        sink_fd: pfs.Fd,
    ) EvaluationBackend {
        var out = init(allocator, metadata);
        out.sink_fd = sink_fd;
        return out;
    }

    pub fn deinit(self: *EvaluationBackend) void {
        self.lines.deinit(self.allocator);
    }

    pub fn backend(self: *EvaluationBackend) UiBackend {
        return .{ .ctx = @ptrCast(self), .emit = emitThunk, .poll = pollThunk, .supports_async_wait_notice = false };
    }

    /// Queue a host recall receipt before agent_loop starts. The receipt is
    /// emitted immediately after run_started, once the loop supplies the real
    /// trace id. Calling this twice would make activation ambiguous, so it is
    /// deliberately rejected.
    pub fn setScopedRecallEvidence(
        self: *EvaluationBackend,
        evidence: ScopedRecallEvidence,
    ) !void {
        if (self.pending_scoped_recall != null or self.scoped_recall_emitted)
            return error.DuplicateScopedRecallEvidence;
        self.pending_scoped_recall = evidence;
    }

    pub fn jsonl(self: *const EvaluationBackend) []const u8 {
        return self.lines.items;
    }

    /// Append this run to a caller-owned artifact. The parent directory must
    /// already exist; M2 owns E2E artifact layout and readiness checks.
    pub fn appendToPath(self: *EvaluationBackend, path: []const u8) !void {
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (path.len + 1 > path_buf.len) return error.PathTooLong;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        const fd = pfs.open(
            @ptrCast(&path_buf),
            .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .NOFOLLOW = true },
            @as(std.c.mode_t, 0o600),
        );
        if (fd < 0) return error.OpenFailed;
        defer _ = pfs.close(fd);
        try self.appendToFd(fd);
    }

    pub fn appendToFd(self: *EvaluationBackend, fd: pfs.Fd) !void {
        return shared.appendToFd(self, fd);
    }

    fn pollThunk(_: *anyopaque, _: SessionId) ?UiEvent {
        return null;
    }

    fn emitThunk(ctx: *anyopaque, session: SessionId, core_event: CoreEvent) void {
        const self: *EvaluationBackend = @ptrCast(@alignCast(ctx));
        shared.observe(self, session, core_event, emitRecall);
    }

    fn emitRecall(self: *EvaluationBackend, session: SessionId) void {
        if (self.pending_scoped_recall) |evidence| {
            shared.append(self, session, .{ .scoped_recall = .{
                .trace_id = shared.traceSlice(self),
                .schema_version = evidence.schema_version,
                .status = evidence.status,
                .query_sha256 = evidence.query_sha256[0..],
                .result_count = evidence.result_count,
                .injected_count = evidence.injected_count,
                .injected_bytes = evidence.injected_bytes,
                .injection_sha256 = evidence.injection_sha256[0..],
            } });
            if (self.pending_scoped_recall.?.system_one) |*system_one| {
                shared.append(self, session, .{ .system_one_decision = .{
                    .trace_id = shared.traceSlice(self),
                    .schema_version = @import("metacodes-guard").tools.observation.SYSTEM_ONE_DECISION_SCHEMA_VERSION,
                    .decision = @tagName(system_one.audit.decision),
                    .question_set = system_one.audit.question_set,
                    .mode = @tagName(system_one.audit.mode),
                    .outcome = @tagName(system_one.audit.outcome),
                    .actuated = system_one.actuated,
                    .request_sha256 = system_one.audit.request_sha256[0..],
                    .model = system_one.audit.model(),
                    .elapsed_ms = system_one.audit.elapsed_ms,
                    .question_count = system_one.audit.question_count,
                    .state_bytes = system_one.audit.state_bytes,
                    .judged = system_one.judged,
                    .positive = system_one.positive,
                    .changed = system_one.changed,
                } });
            }
            self.scoped_recall_emitted = true;
        }
    }
};

test "EvaluationBackend projects versioned redacted events" {
    const a = std.testing.allocator;
    var eval = EvaluationBackend.init(a, .{
        .run_id = "run-1",
        .suite_id = "suite-1",
        .task_id = "task-1",
        .task_fingerprint = "task-fp",
        .task_fingerprint_provenance = "recorded_at_execution",
        .model_provider = "test",
        .model_id = "model-a",
        .harness_config_id = "harness-a",
        .harness_revision = "abc123",
        .grader_fingerprint = "grader-fp",
    });
    defer eval.deinit();
    const be = eval.backend();
    const tid: [12]u8 = "abcd00010000".*;
    be.emit(be.ctx, .single, .{ .diag_turn_begin = .{ .trace_id = tid, .depth = 0, .turn = 1 } });
    be.emit(be.ctx, .single, .{ .diag_model_request = .{ .trace_id = tid, .depth = 0, .turn = 1, .attempt = 0, .elapsed_ms = 23, .outcome = "success" } });
    be.emit(be.ctx, .single, .{ .diag_compact_request = .{ .trace_id = tid, .depth = 0, .turn = 1, .elapsed_ms = 17, .outcome = "success", .cause = "threshold" } });
    be.emit(be.ctx, .single, .{ .context_projection = .{
        .kind = "large_tool_result_truncation",
        .changed_items = 1,
        .bytes_before = 4096,
        .bytes_after = 1024,
        .active_messages = 3,
        .cause = "post_tool_follow_up_threshold",
    } });
    be.emit(be.ctx, .single, .{ .tool_start = .{ .id = "tu-1", .name = "Write", .input = "{\"secret\":\"do-not-store\"}" } });
    be.emit(be.ctx, .single, .{ .tool_result = .{
        .id = "tu-1",
        .name = "Write",
        .input = "ignored",
        .content = "{\"error\":{\"code\":\"invalid_args\",\"category\":\"user_error\",\"detail\":\"private\",\"recoverable\":true}}",
        .is_error = true,
        .elapsed_ms = 7,
    } });
    be.emit(be.ctx, .single, .{ .usage = .{ .input_tokens = 10, .output_tokens = 2, .cache_read_input_tokens = 3 } });
    be.emit(be.ctx, .single, .{ .diag_tool_stage = .{ .trace_id = tid, .depth = 0, .turn = 1, .tool_calls = 1, .elapsed_ms = 9 } });
    be.emit(be.ctx, .single, .{ .policy_decision = .{
        .trace_id = tid,
        .depth = 0,
        .id = "tu-1",
        .tool = "Write",
        .decision = "allow",
        .source = "permission_chain",
        .allowed = true,
    } });
    be.emit(be.ctx, .single, .{ .diag_run_end = .{ .trace_id = tid, .depth = 0, .turns = 1, .tool_calls = 1, .stop_reason_name = "tool_error" } });

    const out = eval.jsonl();
    try std.testing.expect(std.mem.indexOf(u8, out, "\"schema_version\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "run_started") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "tool_started") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "tool_finished") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "model_request_finished") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "compact_request_finished") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "context_projection") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "large_tool_result_truncation") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "tool_stage_finished") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "invalid_args") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"error_category\":\"user_error\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"recoverable\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "policy_decision") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "estimated_cost_usd") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "run_finished") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "do-not-store") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "private") == null);
    try std.testing.expectEqual(@as(u64, 11), eval.sequence);
}

test "EvaluationBackend binds one scoped recall receipt after run start" {
    const a = std.testing.allocator;
    var eval = EvaluationBackend.init(a, .{ .run_id = "scoped-run" });
    defer eval.deinit();
    const query_sha: [64]u8 = .{'a'} ** 64;
    const injection_sha: [64]u8 = .{'b'} ** 64;
    const evidence: ScopedRecallEvidence = .{
        .schema_version = "metacodes-scoped-recall-v1",
        .status = "injected",
        .query_sha256 = query_sha,
        .result_count = 3,
        .injected_count = 2,
        .injected_bytes = 41,
        .injection_sha256 = injection_sha,
    };
    try eval.setScopedRecallEvidence(evidence);
    try std.testing.expectError(
        error.DuplicateScopedRecallEvidence,
        eval.setScopedRecallEvidence(evidence),
    );

    const be = eval.backend();
    const tid: [12]u8 = "scope0000001".*;
    be.emit(be.ctx, .single, .{
        .diag_turn_begin = .{ .trace_id = tid, .depth = 0, .turn = 1 },
    });

    const out = eval.jsonl();
    const run_pos = std.mem.indexOf(u8, out, "run_started").?;
    const recall_pos = std.mem.indexOf(u8, out, "scoped_recall").?;
    const turn_pos = std.mem.indexOf(u8, out, "turn_started").?;
    try std.testing.expect(run_pos < recall_pos and recall_pos < turn_pos);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"trace_id\":\"scope0000001\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"injected_bytes\":41") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, query_sha[0..]) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, injection_sha[0..]) != null);
    try std.testing.expectEqual(@as(u64, 3), eval.sequence);
    try std.testing.expectError(
        error.DuplicateScopedRecallEvidence,
        eval.setScopedRecallEvidence(evidence),
    );
}

test "RuntimeConfig loads frozen identities and records runtime identity" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "metadata.json",
        .data =
        \\{"schema_version":3,"events_path":"events.jsonl","run_id":"rollout-1","trial":2,"suite_id":"suite","task_id":"task","task_fingerprint":"task-fp","model_provider":"test","model_id":"model-a","model_fingerprint":"model-fp","harness_config_id":"candidate","harness_revision":"abc","harness_fingerprint":"harness-fp","permission_mode":"default","environment_fingerprint":"env-fp","grader_fingerprint":"grader-fp","allowed_tools":["Read","Write"]}
        ,
    });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const path = try std.fmt.allocPrint(a, "{s}/metadata.json", .{root_buf[0..root_len]});
    defer a.free(path);

    var runtime = try RuntimeConfig.fromFile(a, path);
    defer runtime.deinit();
    const metadata = runtime.nextMetadata("test", "model-a", "default");
    try std.testing.expectEqualStrings("recorded_at_execution", metadata.task_fingerprint_provenance);
    try std.testing.expectEqualStrings("model-fp", metadata.model_fingerprint.?);
    try std.testing.expectEqualStrings("model-a", metadata.runtime_model_id);
    try std.testing.expectEqualStrings("test", metadata.runtime_model_provider);
    try std.testing.expectEqual(@as(u32, 0), metadata.invocation);
    try std.testing.expectEqual(@as(u32, 1), runtime.invocation);
    const policy = runtime.toolExecutionPolicy().?;
    try std.testing.expect(policy.allowsTool("Read"));
    try std.testing.expect(policy.allowsInvocation("Write", "{}"));
    try std.testing.expect(!policy.allowsTool("Task"));
    try std.testing.expect(!policy.allowsInvocation("Task", "{}"));
}

test "EvaluationBackend appends complete NDJSON runs to a private artifact" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const path = try std.fmt.allocPrint(a, "{s}/events.jsonl", .{root_buf[0..root_len]});
    defer a.free(path);

    var eval = EvaluationBackend.init(a, .{ .run_id = "append-run" });
    defer eval.deinit();
    const be = eval.backend();
    const tid: [12]u8 = "append000001".*;
    be.emit(be.ctx, .single, .{ .diag_turn_begin = .{ .trace_id = tid, .depth = 0, .turn = 1 } });
    be.emit(be.ctx, .single, .{ .diag_run_end = .{ .trace_id = tid, .depth = 0, .turns = 1, .tool_calls = 0, .stop_reason_name = "end_turn" } });

    try eval.appendToPath(path);
    try eval.appendToPath(path);

    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.OpenFailed;
    defer _ = pfs.close(fd);
    var artifact: std.ArrayList(u8) = .empty;
    defer artifact.deinit(a);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, buf[0..]);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try artifact.appendSlice(a, buf[0..@intCast(n)]);
    }

    try std.testing.expectEqual(eval.jsonl().len * 2, artifact.items.len);
    try std.testing.expect(std.mem.endsWith(u8, artifact.items, "\n"));
    var lines = std.mem.splitScalar(u8, artifact.items, '\n');
    var line_count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
        parsed.deinit();
        line_count += 1;
    }
    try std.testing.expectEqual(eval.sequence * 2, line_count);
}

test "streaming EvaluationBackend flushes complete events before invocation teardown" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const path = try std.fmt.allocPrint(a, "{s}/streaming.jsonl", .{root_buf[0..root_len]});
    defer a.free(path);
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);
    const fd = pfs.open(
        path_z.ptr,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .NOFOLLOW = true },
        @as(std.c.mode_t, 0o600),
    );
    if (fd < 0) return error.OpenFailed;
    defer _ = pfs.close(fd);

    var eval = EvaluationBackend.initStreaming(a, .{ .run_id = "streaming-run" }, fd);
    defer eval.deinit();
    const be = eval.backend();
    const tid: [12]u8 = "stream000001".*;
    be.emit(be.ctx, .single, .{ .diag_turn_begin = .{ .trace_id = tid, .depth = 0, .turn = 1 } });

    const live_info = pfs.fileInfo(fd) catch return error.StatFailed;
    try std.testing.expect(live_info.size > 0);
    const live = try tmp.dir.readFileAlloc(std.testing.io, "streaming.jsonl", a, .limited(1024 * 1024));
    defer a.free(live);
    try std.testing.expect(std.mem.endsWith(u8, live, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, live, "run_started") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "turn_started") != null);

    const before_final = live_info.size;
    be.emit(be.ctx, .single, .{ .diag_run_end = .{ .trace_id = tid, .depth = 0, .turns = 1, .tool_calls = 0, .stop_reason_name = "end_turn" } });
    const final_info = pfs.fileInfo(fd) catch return error.StatFailed;
    try std.testing.expect(final_info.size > before_final);
    try std.testing.expectEqual(eval.jsonl().len, eval.flushed_len);
    try eval.appendToFd(fd);
    const teardown_info = pfs.fileInfo(fd) catch return error.StatFailed;
    try std.testing.expectEqual(final_info.size, teardown_info.size);
}
