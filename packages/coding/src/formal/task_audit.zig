//! First read-only vertical through the native formal control plane.
//!
//! TinyKG supplies a bounded task snapshot.  Zig validates and measures that
//! real state, binds a no-mutation proposal to its revision, calls the
//! precompiled Lean kernel, and emits an append-only engineering receipt.
//! Reobserve/CAS/rollback are explicit `not_applicable_read_only`; this module
//! must not imply that the later mutation transaction already exists.

const std = @import("std");
const runtime = @import("metacodes-guard").formal.runtime;
const test_kernel = @import("metacodes-guard").formal.test_kernel;
const artifact_store = @import("metacodes-guard").formal.artifact_store;
const provenance = @import("metacodes-guard").formal.provenance;
const projection = @import("../kg/task_projection.zig");
const ToolContext = @import("../tools/context.zig").ToolContext;
const pfs = @import("platform").fs;
const paths = @import("platform").paths;
const platform_signal = @import("platform").signal;
const time = @import("metacodes-base").util.time;
const util_json = @import("metacodes-base").util.json;
const lean_trigger = @import("lean_trigger.zig");

pub const RECEIPT_SCHEMA = "metacodes-formal-audit-receipt-v1";
pub const PROPOSAL_SCHEMA = "metacodes-formal-proposal-v1";
pub const TELEMETRY_SCHEMA = artifact_store.INDEX_SCHEMA;
pub const WORK_CELL_RECEIPT_SCHEMA = "metacodes-control-work-cell-receipt-v1";
const MAX_RECEIPT_BYTES: usize = 64 * 1024;

const PipelineFailure = enum {
    none,
    config_missing,
    config_invalid,
    tinykg_unavailable,
    snapshot_fetch_failed,
    snapshot_invalid,
    runtime_failure,
    checker_provenance_invalid,
    checker_blocked,
    telemetry_not_persisted,
};

const WorkCellPhase = enum {
    verified,
    blocked,
};

const AndonReason = enum {
    formal_configuration_unavailable,
    observation_source_unavailable,
    observation_contract_invalid,
    formal_runtime_unavailable,
    formal_counterexample,
    evidence_not_persisted,
};

const RecoveryAction = enum {
    configure_pinned_formal_kernel,
    restore_tinykg_snapshot_source,
    repair_snapshot_contract,
    inspect_formal_runtime_and_provenance,
    inspect_typed_counterexample,
    restore_evidence_sink_and_rerun_read_only_audit,
};

/// Host-observed identity crossing the operation-specific work-cell boundary.
/// Arrays are copied into the receipt state so rendering never borrows a
/// mutable process buffer or model-authored text.
const ObservationEnvelope = struct {
    snapshot_revision: ?[64]u8,
    verdict_sha256: ?[64]u8,
};

/// Composite work-cell state. Lean owns the formal facts transition; Zig owns
/// the real checker/provenance/evidence gates around it. A formal admit is
/// therefore necessary but deliberately insufficient for `verified`.
const WorkCell = struct {
    phase: WorkCellPhase,
    formal_gate_admitted: bool,
    pipeline_admitted: bool,
    observation: ObservationEnvelope,
    andon_reason: ?AndonReason,
};

pub const Facts = struct {
    schema_supported: bool,
    snapshot_bounded: bool,
    task_count: usize,
    open_count: usize,
    claimed_count: usize,
    completed_count: usize,
    failed_count: usize,
    claimed_with_owner_count: usize,
    reachable_task_count: usize,
    terminal_with_evidence_count: usize,
    invalid_reference_count: usize,
    truncated: bool,
    proposal_bound: bool,
    preserves_tasks: bool,
    preserves_evidence: bool,
    preserves_recovery: bool,
    preserves_schema: bool,
    contradiction_safe: bool,
    reversible: bool,
};

const AuditIdentity = struct {
    root_task_id: u64,
    snapshot_revision: [64]u8,
    snapshot_sha256: [64]u8,
    proposal_sha256: [64]u8,
    request_id: [64]u8,
    snapshot_bytes: usize,
    proposal_bytes: usize,
    facts: Facts,
};

const Receipt = struct {
    event_id: [64]u8 = [_]u8{'0'} ** 64,
    started_wall_ns: i128,
    finished_wall_ns: i128,
    monotonic_elapsed_ns: u64 = 0,
    snapshot_fetch_elapsed_ns: u64 = 0,
    sensor_elapsed_ns: u64 = 0,
    identity: ?AuditIdentity = null,
    config: ?runtime.Config = null,
    invocation: ?*const runtime.Invocation = null,
    provenance: ?*const provenance.Loaded = null,
    provenance_elapsed_ns: u64 = 0,
    pipeline_failure: PipelineFailure,
    source_error: ?[]const u8 = null,
    source_detail: ?[]const u8 = null,
    telemetry_configured: bool,
    telemetry_persisted: bool,

    fn pipelineAdmitted(self: Receipt) bool {
        return self.pipeline_failure == .none and self.telemetry_persisted and
            self.identity != null and self.config != null and
            self.provenance != null and self.invocation != null and
            self.invocation.?.checkerAdmitted();
    }
};

fn deriveWorkCell(receipt: Receipt) WorkCell {
    const formal_gate_admitted = if (receipt.invocation) |invocation|
        invocation.checkerAdmitted()
    else
        false;
    const pipeline_admitted = receipt.pipelineAdmitted();
    return .{
        .phase = if (pipeline_admitted) .verified else .blocked,
        .formal_gate_admitted = formal_gate_admitted,
        .pipeline_admitted = pipeline_admitted,
        .observation = .{
            .snapshot_revision = if (receipt.identity) |identity| identity.snapshot_revision else null,
            .verdict_sha256 = if (receipt.invocation) |invocation| invocation.verdict_sha256 else null,
        },
        .andon_reason = if (pipeline_admitted) null else andonReason(receipt),
    };
}

fn andonReason(receipt: Receipt) AndonReason {
    return switch (receipt.pipeline_failure) {
        .config_missing, .config_invalid => .formal_configuration_unavailable,
        .tinykg_unavailable, .snapshot_fetch_failed => .observation_source_unavailable,
        .snapshot_invalid => .observation_contract_invalid,
        .runtime_failure, .checker_provenance_invalid => .formal_runtime_unavailable,
        .checker_blocked => .formal_counterexample,
        .telemetry_not_persisted => .evidence_not_persisted,
        // A receipt with no named pipeline failure can still be blocked before
        // persistence. Keep that impossible-to-misread and fail closed.
        .none => if (!receipt.telemetry_persisted)
            .evidence_not_persisted
        else
            .formal_runtime_unavailable,
    };
}

fn recoveryAction(reason: AndonReason) RecoveryAction {
    return switch (reason) {
        .formal_configuration_unavailable => .configure_pinned_formal_kernel,
        .observation_source_unavailable => .restore_tinykg_snapshot_source,
        .observation_contract_invalid => .repair_snapshot_contract,
        .formal_runtime_unavailable => .inspect_formal_runtime_and_provenance,
        .formal_counterexample => .inspect_typed_counterexample,
        .evidence_not_persisted => .restore_evidence_sink_and_rerun_read_only_audit,
    };
}

const Args = struct {
    root_task_id: u64,
};

pub fn execute(ctx: *const ToolContext, args_json: []const u8) anyerror![]u8 {
    var prefix_buf: [std.fs.max_path_bytes]u8 = undefined;
    return executeWithLeanOptions(ctx, args_json, .{
        .prefix_dir = lean_trigger.detectPrefixDir(&prefix_buf),
        .state_root = ctx.state_root,
        .abort = ctx.abort,
    });
}

pub fn executeWithLeanOptions(
    ctx: *const ToolContext,
    args_json: []const u8,
    lean_opts: lean_trigger.EnsureOptions,
) anyerror![]u8 {
    return switch (runtime.loadConfig()) {
        .configured => |config| if (config.source == .env) executeWithConfig(ctx, args_json, config, null) else ensureThenExecute(ctx, args_json, lean_opts),
        .invalid => renderPreflight(ctx, args_json, .config_invalid, null),
        .missing => ensureThenExecute(ctx, args_json, lean_opts),
    };
}

fn ensureThenExecute(
    ctx: *const ToolContext,
    args_json: []const u8,
    lean_opts: lean_trigger.EnsureOptions,
) anyerror![]u8 {
    return blk: {
        var threaded = platform_signal.threadedIo(ctx.allocator, .{});
        defer threaded.deinit();
        var opts = lean_opts;
        if (opts.abort == null) opts.abort = ctx.abort;
        _ = lean_trigger.ensureFormalKernel(ctx.allocator, threaded.io(), opts) catch |err| {
            var msg_buf: [256]u8 = undefined;
            break :blk renderPreflight(ctx, args_json, .config_missing, lean_trigger.formatFailure(&msg_buf, err));
        };
        break :blk switch (runtime.loadConfig()) {
            .configured => |config| executeWithConfig(ctx, args_json, config, null),
            .invalid => renderPreflight(ctx, args_json, .config_invalid, null),
            .missing => renderPreflight(ctx, args_json, .config_missing, "Lean component is not installed; run metacodes lean install"),
        };
    };
}

/// Testable/product-neutral entry: callers inject a deployment-pinned config;
/// the model-facing tool never accepts checker path or digest as arguments.
pub fn executeWithConfig(
    ctx: *const ToolContext,
    args_json: []const u8,
    config: runtime.Config,
    telemetry_override: ?[]const u8,
) anyerror![]u8 {
    const args = try parseArgs(ctx.allocator, args_json);
    const started_wall_ns = time.nowWallNs();
    const started_monotonic_ns = time.nowNs();
    const telemetry_path = try resolveTelemetryPath(ctx.allocator, ctx.state_root, telemetry_override);
    defer if (telemetry_path) |path| ctx.allocator.free(path);

    const kg = ctx.kg orelse return finalizePreflight(ctx.allocator, .{
        .started_wall_ns = started_wall_ns,
        .finished_wall_ns = time.nowWallNs(),
        .monotonic_elapsed_ns = elapsedSince(started_monotonic_ns),
        .config = config,
        .pipeline_failure = .tinykg_unavailable,
        .telemetry_configured = telemetry_path != null,
        .telemetry_persisted = false,
    }, telemetry_path, .{});
    if (!kg.ready) return finalizePreflight(ctx.allocator, .{
        .started_wall_ns = started_wall_ns,
        .finished_wall_ns = time.nowWallNs(),
        .monotonic_elapsed_ns = elapsedSince(started_monotonic_ns),
        .config = config,
        .pipeline_failure = .tinykg_unavailable,
        .telemetry_configured = telemetry_path != null,
        .telemetry_persisted = false,
    }, telemetry_path, .{});
    kg.setAbort(ctx.abort);

    const snapshot_fetch_started = time.nowNs();
    const encoded_snapshot = kg.taskSnapshot(args.root_task_id) catch |err| {
        const detail = kg.detail();
        return finalizePreflight(ctx.allocator, .{
            .started_wall_ns = started_wall_ns,
            .finished_wall_ns = time.nowWallNs(),
            .monotonic_elapsed_ns = elapsedSince(started_monotonic_ns),
            .snapshot_fetch_elapsed_ns = elapsedSince(snapshot_fetch_started),
            .config = config,
            .pipeline_failure = .snapshot_fetch_failed,
            .source_error = @errorName(err),
            .source_detail = if (detail.len != 0)
                detail
            else
                "TinyKG task-snapshot failed; verify the deployed binary exposes the tinykg-task-snapshot-v1 capability and inspect host logs",
            .telemetry_configured = telemetry_path != null,
            .telemetry_persisted = false,
        }, telemetry_path, .{});
    };
    defer kg.allocator.free(encoded_snapshot);
    return auditSnapshotTimed(
        ctx.allocator,
        args.root_task_id,
        encoded_snapshot,
        config,
        telemetry_path,
        ctx.abort,
        started_wall_ns,
        started_monotonic_ns,
        elapsedSince(snapshot_fetch_started),
    );
}

/// Pure sensor boundary plus real sidecar invocation.  Exposed for L2 fixtures
/// so protocol, hashing, native execution, and telemetry can be exercised
/// without fabricating a KgClient implementation.
pub fn auditSnapshot(
    allocator: std.mem.Allocator,
    root_task_id: u64,
    encoded_snapshot: []const u8,
    config: runtime.Config,
    telemetry_path: ?[]const u8,
    abort: ?*const @import("metacodes-base").util.abort.AbortSignal,
    started_wall_ns: i128,
    started_monotonic_ns: i128,
) anyerror![]u8 {
    return auditSnapshotTimed(
        allocator,
        root_task_id,
        encoded_snapshot,
        config,
        telemetry_path,
        abort,
        started_wall_ns,
        started_monotonic_ns,
        0,
    );
}

fn auditSnapshotTimed(
    allocator: std.mem.Allocator,
    root_task_id: u64,
    encoded_snapshot: []const u8,
    config: runtime.Config,
    telemetry_path: ?[]const u8,
    abort: ?*const @import("metacodes-base").util.abort.AbortSignal,
    started_wall_ns: i128,
    started_monotonic_ns: i128,
    snapshot_fetch_elapsed_ns: u64,
) anyerror![]u8 {
    const sensor_started = time.nowNs();
    var graph = projection.parseSnapshot(
        allocator,
        projection.TaskId.fromInt(root_task_id),
        encoded_snapshot,
    ) catch |err| {
        return finalizePreflight(allocator, .{
            .started_wall_ns = started_wall_ns,
            .finished_wall_ns = time.nowWallNs(),
            .monotonic_elapsed_ns = elapsedSince(started_monotonic_ns),
            .snapshot_fetch_elapsed_ns = snapshot_fetch_elapsed_ns,
            .sensor_elapsed_ns = elapsedSince(sensor_started),
            .config = config,
            .pipeline_failure = .snapshot_invalid,
            .source_error = @errorName(err),
            .telemetry_configured = telemetry_path != null,
            .telemetry_persisted = false,
        }, telemetry_path, .{ .snapshot_source = encoded_snapshot });
    };
    defer graph.deinit();

    const canonical_snapshot = try graph.canonicalJson(allocator);
    defer allocator.free(canonical_snapshot);
    const proposal = try buildProposal(allocator, root_task_id, graph.revision);
    defer allocator.free(proposal);
    const facts = measureFacts(&graph);
    const snapshot_sha256 = sha256Hex(canonical_snapshot);
    const proposal_sha256 = sha256Hex(proposal);
    const request_id = requestId(proposal_sha256, snapshot_sha256, graph.revision);
    const identity = AuditIdentity{
        .root_task_id = root_task_id,
        .snapshot_revision = graph.revision,
        .snapshot_sha256 = snapshot_sha256,
        .proposal_sha256 = proposal_sha256,
        .request_id = request_id,
        .snapshot_bytes = canonical_snapshot.len,
        .proposal_bytes = proposal.len,
        .facts = facts,
    };
    const request = try buildRequest(allocator, identity);
    defer allocator.free(request);
    const sensor_elapsed_ns = elapsedSince(sensor_started);
    var invocation = try runtime.invoke(allocator, config, request, .{
        .operation = "task_audit",
        .request_id = request_id,
        .proposal_sha256 = proposal_sha256,
        .snapshot_sha256 = snapshot_sha256,
        .snapshot_revision = graph.revision,
    }, abort);
    defer invocation.deinit(allocator);

    var checker_provenance: ?provenance.Loaded = null;
    defer if (checker_provenance) |*loaded| loaded.deinit();
    var provenance_error: ?[]const u8 = null;
    var provenance_elapsed_ns: u64 = 0;
    if (invocation.failure == .none) {
        const provenance_started = time.nowNs();
        if (provenance.loadAdjacent(
            allocator,
            config.checker_path,
            invocation.actual_checker_sha256,
            invocation.checker_bytes,
        )) |loaded| {
            checker_provenance = loaded;
        } else |err| {
            provenance_error = @errorName(err);
        }
        provenance_elapsed_ns = elapsedSince(provenance_started);
    }

    const pipeline_failure: PipelineFailure = if (invocation.failure != .none)
        .runtime_failure
    else if (checker_provenance == null)
        .checker_provenance_invalid
    else if (!invocation.checkerAdmitted())
        .checker_blocked
    else
        .none;
    return finalizePreflight(allocator, .{
        .started_wall_ns = started_wall_ns,
        .finished_wall_ns = time.nowWallNs(),
        .monotonic_elapsed_ns = elapsedSince(started_monotonic_ns),
        .snapshot_fetch_elapsed_ns = snapshot_fetch_elapsed_ns,
        .sensor_elapsed_ns = sensor_elapsed_ns,
        .identity = identity,
        .config = config,
        .invocation = &invocation,
        .provenance = if (checker_provenance) |*loaded| loaded else null,
        .provenance_elapsed_ns = provenance_elapsed_ns,
        .pipeline_failure = pipeline_failure,
        .source_error = provenance_error,
        .telemetry_configured = telemetry_path != null,
        .telemetry_persisted = false,
    }, telemetry_path, .{
        .snapshot_source = encoded_snapshot,
        .snapshot = canonical_snapshot,
        .proposal = proposal,
        .request = request,
        .verdict = if (invocation.verdict != null) invocation.verdict_payload else null,
        .checker_stdout = invocation.stdout,
        .checker_stderr = invocation.stderr,
        .checker_provenance = if (checker_provenance) |*loaded| loaded.raw else null,
        .checker_build_receipt = if (checker_provenance) |*loaded| loaded.build_receipt_raw else null,
    });
}

fn renderPreflight(
    ctx: *const ToolContext,
    args_json: []const u8,
    failure: PipelineFailure,
    source_error: ?[]const u8,
) anyerror![]u8 {
    _ = try parseArgs(ctx.allocator, args_json);
    const path = try resolveTelemetryPath(ctx.allocator, ctx.state_root, null);
    defer if (path) |owned| ctx.allocator.free(owned);
    const now = time.nowWallNs();
    const monotonic = time.nowNs();
    return finalizePreflight(ctx.allocator, .{
        .started_wall_ns = now,
        .finished_wall_ns = now,
        .monotonic_elapsed_ns = elapsedSince(monotonic),
        .pipeline_failure = failure,
        .source_error = source_error,
        .telemetry_configured = path != null,
        .telemetry_persisted = false,
    }, path, .{});
}

fn finalizePreflight(
    allocator: std.mem.Allocator,
    initial: Receipt,
    telemetry_path: ?[]const u8,
    artifacts: artifact_store.Artifacts,
) anyerror![]u8 {
    var persisted = initial;
    persisted.event_id = artifact_store.newEventId(
        persisted.started_wall_ns,
        @intCast(persisted.monotonic_elapsed_ns),
        if (persisted.identity) |identity| identity.request_id[0..] else null,
    );
    persisted.telemetry_persisted = telemetry_path != null;
    const line = try renderReceipt(allocator, persisted);
    var line_owned = true;
    errdefer if (line_owned) allocator.free(line);
    if (telemetry_path) |path| {
        const metadata = artifact_store.IndexMetadata{
            .started_wall_ns = persisted.started_wall_ns,
            .request_id = if (persisted.identity) |identity| identity.request_id[0..] else null,
            .snapshot_revision = if (persisted.identity) |identity| identity.snapshot_revision[0..] else null,
            .pipeline_admitted = persisted.pipelineAdmitted(),
            .failure_kind = @tagName(persisted.pipeline_failure),
        };
        if (artifact_store.persist(
            allocator,
            path,
            persisted.event_id,
            line,
            artifacts,
            metadata,
        )) |_| {
            line_owned = false; // returned to caller
            return line;
        } else |_| {
            allocator.free(line);
            line_owned = false;
            var failed = initial;
            failed.event_id = persisted.event_id;
            failed.telemetry_persisted = false;
            if (failed.pipeline_failure == .none) failed.pipeline_failure = .telemetry_not_persisted;
            return renderReceipt(allocator, failed);
        }
    }
    if (persisted.pipeline_failure == .none) persisted.pipeline_failure = .telemetry_not_persisted;
    persisted.telemetry_persisted = false;
    allocator.free(line);
    line_owned = false;
    return renderReceipt(allocator, persisted);
}

fn parseArgs(allocator: std.mem.Allocator, encoded: []const u8) !Args {
    var parsed = std.json.parseFromSlice(Args, allocator, encoded, .{
        .ignore_unknown_fields = false,
        .duplicate_field_behavior = .@"error",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidArguments,
    };
    defer parsed.deinit();
    if (parsed.value.root_task_id == 0) return error.InvalidRootTaskId;
    return parsed.value;
}

fn measureFacts(graph: *const projection.Projection) Facts {
    var open_count: usize = 0;
    var claimed_count: usize = 0;
    var completed_count: usize = 0;
    var failed_count: usize = 0;
    var claimed_with_owner_count: usize = 0;
    var terminal_with_evidence_count: usize = 0;
    for (graph.tasks) |task| {
        switch (task.lifecycle) {
            .open => open_count += 1,
            .claimed => {
                claimed_count += 1;
                claimed_with_owner_count += 1;
            },
            .completed => {
                completed_count += 1;
                if (hasEvidence(graph, task.id)) terminal_with_evidence_count += 1;
            },
            .failed => {
                failed_count += 1;
                if (hasEvidence(graph, task.id)) terminal_with_evidence_count += 1;
            },
        }
    }
    return .{
        .schema_supported = true,
        .snapshot_bounded = true,
        .task_count = graph.tasks.len,
        .open_count = open_count,
        .claimed_count = claimed_count,
        .completed_count = completed_count,
        .failed_count = failed_count,
        .claimed_with_owner_count = claimed_with_owner_count,
        // parseSnapshot rejects disconnected hierarchy, bad references, and
        // truncated/over-budget snapshots before these facts can be emitted.
        .reachable_task_count = graph.tasks.len,
        .terminal_with_evidence_count = terminal_with_evidence_count,
        .invalid_reference_count = 0,
        .truncated = false,
        .proposal_bound = true,
        // task_audit is a read-only proposal.  These are true because its
        // mutation set is empty, not because Zig predicts a future migration.
        .preserves_tasks = true,
        .preserves_evidence = true,
        .preserves_recovery = true,
        .preserves_schema = true,
        .contradiction_safe = true,
        .reversible = true,
    };
}

fn hasEvidence(graph: *const projection.Projection, task_id: projection.TaskId) bool {
    for (graph.verified_by) |edge| if (edge.task == task_id) return true;
    return false;
}

fn buildProposal(allocator: std.mem.Allocator, root_task_id: u64, revision: [64]u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"schema_version\":\"{s}\",\"operation\":\"task_audit\",\"proposal_origin\":\"deterministic_zig_read_only_audit\",\"root_task_id\":{d},\"snapshot_revision\":\"{s}\",\"mutation\":\"none\"}}",
        .{ PROPOSAL_SCHEMA, root_task_id, revision[0..] },
    );
}

fn buildRequest(allocator: std.mem.Allocator, identity: AuditIdentity) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const writer = &out.writer;
    try writer.print(
        "{{\"schema_version\":\"{s}\",\"request_id\":\"{s}\",\"operation\":\"task_audit\",\"proposal_sha256\":\"{s}\",\"snapshot_sha256\":\"{s}\",\"snapshot_revision\":\"{s}\",\"expected_checker_version\":\"{s}\",\"facts\":{{",
        .{ runtime.REQUEST_SCHEMA, identity.request_id[0..], identity.proposal_sha256[0..], identity.snapshot_sha256[0..], identity.snapshot_revision[0..], runtime.CHECKER_VERSION },
    );
    try writeFacts(writer, identity.facts);
    try writer.writeAll("}}");
    return out.toOwnedSlice();
}

fn writeFacts(writer: *std.Io.Writer, facts: Facts) !void {
    try writer.print(
        "\"schema_supported\":{s},\"snapshot_bounded\":{s},\"task_count\":{d},\"open_count\":{d},\"claimed_count\":{d},\"completed_count\":{d},\"failed_count\":{d},\"claimed_with_owner_count\":{d},\"reachable_task_count\":{d},\"terminal_with_evidence_count\":{d},\"invalid_reference_count\":{d},\"truncated\":{s},\"proposal_bound\":{s},\"preserves_tasks\":{s},\"preserves_evidence\":{s},\"preserves_recovery\":{s},\"preserves_schema\":{s},\"contradiction_safe\":{s},\"reversible\":{s}",
        .{
            boolText(facts.schema_supported),   boolText(facts.snapshot_bounded), facts.task_count,
            facts.open_count,                   facts.claimed_count,              facts.completed_count,
            facts.failed_count,                 facts.claimed_with_owner_count,   facts.reachable_task_count,
            facts.terminal_with_evidence_count, facts.invalid_reference_count,    boolText(facts.truncated),
            boolText(facts.proposal_bound),     boolText(facts.preserves_tasks),  boolText(facts.preserves_evidence),
            boolText(facts.preserves_recovery), boolText(facts.preserves_schema), boolText(facts.contradiction_safe),
            boolText(facts.reversible),
        },
    );
}

fn writeWorkCell(writer: *std.Io.Writer, work_cell: WorkCell) !void {
    try writer.print(
        "{{\"schema_version\":\"{s}\",\"controller\":\"zig_operation_specific\",\"formal_transition\":\"task_audit_observed_to_verified_or_blocked\",\"effect_class\":\"read_only\",\"phase\":\"{s}\",\"formal_gate_admitted\":{s},\"pipeline_admitted\":{s},\"mutation_authorized\":false,\"authorization_scope\":\"audit_result_only\",\"snapshot_revision\":",
        .{
            WORK_CELL_RECEIPT_SCHEMA,
            @tagName(work_cell.phase),
            boolText(work_cell.formal_gate_admitted),
            boolText(work_cell.pipeline_admitted),
        },
    );
    if (work_cell.observation.snapshot_revision) |revision|
        try writer.print("\"{s}\"", .{revision[0..]})
    else
        try writer.writeAll("null");
    try writer.writeAll(",\"verdict_sha256\":");
    if (work_cell.observation.verdict_sha256) |hash|
        try writer.print("\"{s}\"", .{hash[0..]})
    else
        try writer.writeAll("null");
    try writer.print(",\"andon\":{{\"tripped\":{s},\"reason_code\":", .{boolText(work_cell.andon_reason != null)});
    if (work_cell.andon_reason) |reason| {
        try writer.print(
            "\"{s}\",\"permitted_recovery\":[\"{s}\"]}}",
            .{ @tagName(reason), @tagName(recoveryAction(reason)) },
        );
    } else {
        try writer.writeAll("null,\"permitted_recovery\":[]}");
    }
    try writer.writeAll("}");
}

fn renderReceipt(allocator: std.mem.Allocator, receipt: Receipt) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const writer = &out.writer;
    const work_cell = deriveWorkCell(receipt);
    try writer.print(
        "{{\"schema_version\":\"{s}\",\"evidence_layer\":\"mechanism\",\"stage\":\"engineering_validation\",\"statistical_claim\":\"none\",\"operation\":\"task_audit\",\"artifact_bundle\":{{\"schema_version\":\"{s}\",\"event_id\":\"{s}\",\"authoritative_raw_evidence\":{s},\"persisted\":{s},\"index_schema\":\"{s}\",\"index_role\":\"best_effort_discovery_cache\"}},\"started_wall_ns\":{d},\"finished_wall_ns\":{d},\"monotonic_elapsed_ns\":{d},\"latency_boundary\":\"tool_entry_through_last_completed_gate_before_evidence_persistence\",\"phase_latency_ns\":{{\"snapshot_fetch\":{d},\"sensor\":{d}}},",
        .{
            RECEIPT_SCHEMA,
            artifact_store.BUNDLE_SCHEMA,
            receipt.event_id[0..],
            boolText(receipt.telemetry_persisted),
            boolText(receipt.telemetry_persisted),
            artifact_store.INDEX_SCHEMA,
            receipt.started_wall_ns,
            receipt.finished_wall_ns,
            receipt.monotonic_elapsed_ns,
            receipt.snapshot_fetch_elapsed_ns,
            receipt.sensor_elapsed_ns,
        },
    );
    try writer.writeAll("\"identity\":");
    if (receipt.identity) |identity| {
        try writer.print(
            "{{\"root_task_id\":{d},\"request_id\":\"{s}\",\"proposal_origin\":\"deterministic_zig_read_only_audit\",\"proposal_sha256\":\"{s}\",\"snapshot_sha256\":\"{s}\",\"snapshot_revision\":\"{s}\",\"snapshot_bytes\":{d},\"proposal_bytes\":{d},\"facts\":{{",
            .{ identity.root_task_id, identity.request_id[0..], identity.proposal_sha256[0..], identity.snapshot_sha256[0..], identity.snapshot_revision[0..], identity.snapshot_bytes, identity.proposal_bytes },
        );
        try writeFacts(writer, identity.facts);
        try writer.writeAll("}}");
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"work_cell\":");
    try writeWorkCell(writer, work_cell);
    try writer.writeAll(",\"checker\":");
    if (receipt.config) |config| {
        try writer.print(
            "{{\"expected_version\":\"{s}\",\"expected_sha256\":\"{s}\",\"execution_binding\":\"path_pre_hash_exec_path_post_hash\",\"same_user_swap_back_resistant\":false,",
            .{ runtime.CHECKER_VERSION, config.expected_sha256[0..] },
        );
        if (receipt.invocation) |invocation| {
            const has_actual_hash = invocation.checker_bytes != 0;
            try writer.writeAll("\"actual_sha256\":");
            if (has_actual_hash)
                try writer.print("\"{s}\"", .{invocation.actual_checker_sha256[0..]})
            else
                try writer.writeAll("null");
            try writer.print(
                ",\"binary_bytes\":{d},\"hash_elapsed_ns\":{d},\"post_hash_elapsed_ns\":{d},\"checker_elapsed_ns\":{d},\"input_bytes\":{d},\"stdout_bytes\":{d},\"stderr_bytes\":{d},\"exit_code\":",
                .{ invocation.checker_bytes, invocation.hash_elapsed_ns, invocation.post_hash_elapsed_ns, invocation.checker_elapsed_ns, invocation.input_bytes, invocation.stdout_bytes, invocation.stderr_bytes },
            );
            if (invocation.exit_code) |code| try writer.print("{d}", .{code}) else try writer.writeAll("null");
            try writer.writeAll(",\"verdict_sha256\":");
            if (invocation.verdict_sha256) |hash|
                try writer.print("\"{s}\"", .{hash[0..]})
            else
                try writer.writeAll("null");
            try writer.print(",\"runtime_failure_kind\":\"{s}\",\"cpu_time_ns\":\"not_measured\",\"peak_rss_bytes\":\"not_measured\"", .{@tagName(invocation.failure)});
        } else {
            try writer.writeAll("\"actual_sha256\":null,\"binary_bytes\":null,\"hash_elapsed_ns\":null,\"post_hash_elapsed_ns\":null,\"checker_elapsed_ns\":null,\"input_bytes\":null,\"stdout_bytes\":null,\"stderr_bytes\":null,\"exit_code\":null,\"verdict_sha256\":null,\"runtime_failure_kind\":null,\"cpu_time_ns\":\"not_measured\",\"peak_rss_bytes\":\"not_measured\"");
        }
        try writer.print(",\"provenance_elapsed_ns\":{d},\"provenance\":", .{receipt.provenance_elapsed_ns});
        if (receipt.provenance) |loaded| {
            try writer.print(
                "{{\"schema_version\":\"{s}\",\"manifest_sha256\":\"{s}\",\"build_receipt_schema\":\"{s}\",\"build_receipt_sha256\":\"{s}\",\"kernel_source_sha256\":\"{s}\",\"memory_kernel_source_sha256\":\"{s}\",\"artifact_kernel_source_sha256\":\"{s}\",\"main_source_sha256\":\"{s}\",\"axiom_audit_source_sha256\":\"{s}\",\"axiom_policy\":\"propext,Quot.sound\",\"axiom_audit\":\"passed\",\"source_identity_claim\":\"binary_hash_and_build_receipt_bound\",\"host_os\":",
                .{ provenance.MANIFEST_SCHEMA, loaded.manifest_sha256[0..], provenance.BUILD_RECEIPT_SCHEMA, loaded.build_receipt_sha256[0..], loaded.kernel_source_sha256[0..], loaded.memory_kernel_source_sha256[0..], loaded.artifact_kernel_source_sha256[0..], loaded.main_source_sha256[0..], loaded.axiom_audit_source_sha256[0..] },
            );
            try util_json.writeJsonString(writer, loaded.host_os);
            try writer.writeAll(",\"host_arch\":");
            try util_json.writeJsonString(writer, loaded.host_arch);
            try writer.writeAll(",\"linker\":");
            try util_json.writeJsonString(writer, loaded.linker);
            try writer.writeAll(",\"lean_version\":");
            try util_json.writeJsonString(writer, loaded.lean_version);
            try writer.writeAll(",\"built_at_utc\":");
            try util_json.writeJsonString(writer, loaded.built_at_utc);
            try writer.writeAll(",\"integrity_model\":\"hash_linked_not_signed\"}");
        } else {
            try writer.writeAll("null");
        }
        try writer.writeAll("}");
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"verdict\":");
    if (receipt.invocation) |invocation| {
        if (invocation.verdict) |verdict| switch (verdict.checks) {
            .task_audit => |checks| {
                try writer.print("{{\"checker_admitted\":{s},\"reason_codes\":[", .{boolText(verdict.admitted)});
                for (verdict.reasons, 0..) |reason, index| {
                    if (index != 0) try writer.writeAll(",");
                    try writer.print("\"{s}\"", .{@tagName(reason)});
                }
                try writer.print(
                    "],\"checks\":{{\"counts_consistent\":{s},\"claims_owned\":{s},\"hierarchy_recoverable\":{s},\"terminal_evidence_preserved\":{s},\"references_valid\":{s},\"preservation_obligations\":{s}}}}}",
                    .{ boolText(checks.counts_consistent), boolText(checks.claims_owned), boolText(checks.hierarchy_recoverable), boolText(checks.terminal_evidence_preserved), boolText(checks.references_valid), boolText(checks.preservation_obligations) },
                );
            },
            .memory_supersede_existing => try writer.writeAll("null"),
            .artifact_transition => try writer.writeAll("null"),
        } else {
            try writer.writeAll("null");
        }
    } else {
        try writer.writeAll("null");
    }
    try writer.print(
        ",\"pipeline\":{{\"admitted\":{s},\"failure_kind\":\"{s}\",\"source_error\":",
        .{ boolText(receipt.pipelineAdmitted()), @tagName(receipt.pipeline_failure) },
    );
    if (receipt.source_error) |name|
        try util_json.writeJsonString(writer, name)
    else
        try writer.writeAll("null");
    try writer.writeAll(",\"source_detail\":");
    if (receipt.source_detail) |detail|
        try util_json.writeJsonString(writer, boundedUtf8(detail, 4096))
    else
        try writer.writeAll("null");
    try writer.print(
        ",\"telemetry_schema\":\"{s}\",\"telemetry_configured\":{s},\"telemetry_persisted\":{s}}},",
        .{ TELEMETRY_SCHEMA, boolText(receipt.telemetry_configured), boolText(receipt.telemetry_persisted) },
    );
    try writer.writeAll(
        "\"transaction\":{\"proposal\":\"bound\",\"reobserve\":\"not_applicable_read_only\",\"cas\":\"not_applicable_read_only\",\"commit\":\"not_applicable_read_only\",\"rollback\":\"not_applicable_read_only\"}," ++
            "\"measurement_layers\":{\"mechanism\":\"recorded\",\"outcome\":\"not_measured\",\"trajectory\":\"not_measured\",\"evaluator\":\"not_applicable\"}," ++
            "\"checker_llm_usage\":{\"input_tokens\":0,\"output_tokens\":0,\"cost_usd\":0}," ++
            "\"enclosing_agent_usage\":\"not_attributed_by_tool\",\"paid_experiment_cost_usd\":\"not_attributed_by_tool\"}",
    );
    const owned = try out.toOwnedSlice();
    if (owned.len > MAX_RECEIPT_BYTES) {
        allocator.free(owned);
        return error.ReceiptTooLarge;
    }
    return owned;
}

fn resolveTelemetryPath(
    allocator: std.mem.Allocator,
    state_root: []const u8,
    override: ?[]const u8,
) !?[]u8 {
    if (override) |path| {
        if (!std.fs.path.isAbsolute(path)) return null;
        return try allocator.dupe(u8, path);
    }
    if (try paths.envOwned(allocator, "METACODES_FORMAL_TELEMETRY_PATH")) |path| {
        if (!std.fs.path.isAbsolute(path) or path.len == 0) {
            allocator.free(path);
            return null;
        }
        return path;
    }
    if (state_root.len == 0) return null;
    return try std.fmt.allocPrint(
        allocator,
        "{s}/research/formal-control/events-v1.jsonl",
        .{state_root},
    );
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn requestId(proposal_sha256: [64]u8, snapshot_sha256: [64]u8, revision: [64]u8) [64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("metacodes-formal-request-id-v1\x00");
    hash.update(&proposal_sha256);
    hash.update(&snapshot_sha256);
    hash.update(&revision);
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn boolText(value: bool) []const u8 {
    return if (value) "true" else "false";
}

fn boundedUtf8(value: []const u8, max_bytes: usize) []const u8 {
    if (!std.unicode.utf8ValidateSlice(value)) return "[invalid UTF-8 source detail]";
    var end = @min(value.len, max_bytes);
    while (end > 0 and !std.unicode.utf8ValidateSlice(value[0..end])) end -= 1;
    return value[0..end];
}

fn elapsedSince(started: i128) u64 {
    const finished = time.nowNs();
    if (started <= 0 or finished <= started) return 0;
    return @intCast(@min(finished - started, std.math.maxInt(u64)));
}

test "formal receipts do not claim authoritative evidence before persistence" {
    const receipt = try renderReceipt(std.testing.allocator, .{
        .started_wall_ns = 1,
        .finished_wall_ns = 2,
        .pipeline_failure = .config_missing,
        .telemetry_configured = false,
        .telemetry_persisted = false,
    });
    defer std.testing.allocator.free(receipt);
    const Probe = struct {
        artifact_bundle: struct {
            authoritative_raw_evidence: bool,
            persisted: bool,
        },
        work_cell: struct {
            schema_version: []const u8,
            phase: []const u8,
            formal_gate_admitted: bool,
            pipeline_admitted: bool,
            mutation_authorized: bool,
            authorization_scope: []const u8,
            andon: struct {
                tripped: bool,
                reason_code: []const u8,
                permitted_recovery: []const []const u8,
            },
        },
        paid_experiment_cost_usd: []const u8,
    };
    var parsed = try std.json.parseFromSlice(Probe, std.testing.allocator, receipt, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.artifact_bundle.authoritative_raw_evidence);
    try std.testing.expect(!parsed.value.artifact_bundle.persisted);
    try std.testing.expectEqualStrings(WORK_CELL_RECEIPT_SCHEMA, parsed.value.work_cell.schema_version);
    try std.testing.expectEqualStrings("blocked", parsed.value.work_cell.phase);
    try std.testing.expect(!parsed.value.work_cell.formal_gate_admitted);
    try std.testing.expect(!parsed.value.work_cell.pipeline_admitted);
    try std.testing.expect(!parsed.value.work_cell.mutation_authorized);
    try std.testing.expectEqualStrings("audit_result_only", parsed.value.work_cell.authorization_scope);
    try std.testing.expect(parsed.value.work_cell.andon.tripped);
    try std.testing.expectEqualStrings(
        "formal_configuration_unavailable",
        parsed.value.work_cell.andon.reason_code,
    );
    try std.testing.expectEqual(@as(usize, 1), parsed.value.work_cell.andon.permitted_recovery.len);
    try std.testing.expectEqualStrings(
        "configure_pinned_formal_kernel",
        parsed.value.work_cell.andon.permitted_recovery[0],
    );
    try std.testing.expectEqualStrings("not_attributed_by_tool", parsed.value.paid_experiment_cost_usd);
}

test "formal source detail truncation preserves UTF-8 boundaries" {
    const text = "abc世界";
    try std.testing.expectEqualStrings("abc", boundedUtf8(text, 4));
    try std.testing.expectEqualStrings("abc世", boundedUtf8(text, 6));
}

const audit_fixture =
    \\{"schema_version":"tinykg-task-snapshot-v1","root_id":1,"revision":"0000000000000000000000000000000000000000000000000000000000000000","summary":{"task_count":2,"hierarchy_edge_count":1,"dependency_edge_count":0,"evidence_count":1,"verified_by_edge_count":1,"used_text_bytes":10,"truncated":false,"truncate_reason":null,"max_tasks":256,"max_edges":1024,"max_chars":200000},"tasks":[{"id":1,"status":"open","claimed_by":null,"text":"root"},{"id":2,"status":"completed","claimed_by":null,"text":"done"}],"hierarchy":[{"src":1,"dst":2}],"dependencies":[],"evidence":[{"id":9,"kind":"verification","text":"ok"}],"verified_by":[{"src":2,"rel":"verified_by","dst":9}]}
;

const audit_blocked_fixture =
    \\{"schema_version":"tinykg-task-snapshot-v1","root_id":1,"revision":"1111111111111111111111111111111111111111111111111111111111111111","summary":{"task_count":1,"hierarchy_edge_count":0,"dependency_edge_count":0,"evidence_count":0,"verified_by_edge_count":0,"used_text_bytes":4,"truncated":false,"truncate_reason":null,"max_tasks":256,"max_edges":1024,"max_chars":200000},"tasks":[{"id":1,"status":"completed","claimed_by":null,"text":"done"}],"hierarchy":[],"dependencies":[],"evidence":[],"verified_by":[]}
;

test "task audit facts require evidence for every terminal task" {
    var graph = try projection.parseSnapshot(std.testing.allocator, projection.TaskId.fromInt(1), audit_fixture);
    defer graph.deinit();
    const facts = measureFacts(&graph);
    try std.testing.expectEqual(@as(usize, 2), facts.task_count);
    try std.testing.expectEqual(@as(usize, 1), facts.completed_count);
    try std.testing.expectEqual(@as(usize, 1), facts.terminal_with_evidence_count);
}

test "native formal task audit binds sidecar verdict and persists mechanism receipt" {
    const kernel = (try test_kernel.resolve(std.testing.io, .formal)) orelse return error.SkipZigTest;
    const checker_path = kernel.path;
    const expected_sha256 = kernel.expected_sha256;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const telemetry_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/formal-events.jsonl", .{root_buffer[0..root_len]});
    defer std.testing.allocator.free(telemetry_path);
    const result = try auditSnapshot(
        std.testing.allocator,
        1,
        audit_fixture,
        .{ .checker_path = checker_path, .expected_sha256 = expected_sha256, .timeout_ms = 30_000 },
        telemetry_path,
        null,
        time.nowWallNs(),
        time.nowNs(),
    );
    defer std.testing.allocator.free(result);

    const ReceiptProbe = struct {
        schema_version: []const u8,
        evidence_layer: []const u8,
        statistical_claim: []const u8,
        paid_experiment_cost_usd: []const u8,
        enclosing_agent_usage: []const u8,
        artifact_bundle: struct {
            schema_version: []const u8,
            event_id: []const u8,
            authoritative_raw_evidence: bool,
            persisted: bool,
            index_role: []const u8,
        },
        identity: struct {
            request_id: []const u8,
            proposal_sha256: []const u8,
            snapshot_sha256: []const u8,
            snapshot_revision: []const u8,
        },
        work_cell: struct {
            schema_version: []const u8,
            controller: []const u8,
            formal_transition: []const u8,
            effect_class: []const u8,
            phase: []const u8,
            formal_gate_admitted: bool,
            pipeline_admitted: bool,
            mutation_authorized: bool,
            authorization_scope: []const u8,
            snapshot_revision: ?[]const u8,
            verdict_sha256: ?[]const u8,
            andon: struct {
                tripped: bool,
                reason_code: ?[]const u8,
                permitted_recovery: []const []const u8,
            },
        },
        checker: struct {
            verdict_sha256: []const u8,
            provenance: struct { manifest_sha256: []const u8 },
        },
        pipeline: struct {
            admitted: bool,
            failure_kind: []const u8,
            telemetry_persisted: bool,
        },
        transaction: struct {
            reobserve: []const u8,
            cas: []const u8,
            rollback: []const u8,
        },
    };
    var parsed = try std.json.parseFromSlice(ReceiptProbe, std.testing.allocator, result, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings(RECEIPT_SCHEMA, parsed.value.schema_version);
    try std.testing.expectEqualStrings("mechanism", parsed.value.evidence_layer);
    try std.testing.expectEqualStrings("none", parsed.value.statistical_claim);
    try std.testing.expectEqualStrings("not_attributed_by_tool", parsed.value.enclosing_agent_usage);
    try std.testing.expectEqualStrings("not_attributed_by_tool", parsed.value.paid_experiment_cost_usd);
    try std.testing.expectEqualStrings(artifact_store.BUNDLE_SCHEMA, parsed.value.artifact_bundle.schema_version);
    try std.testing.expectEqualStrings("best_effort_discovery_cache", parsed.value.artifact_bundle.index_role);
    try std.testing.expect(parsed.value.artifact_bundle.authoritative_raw_evidence);
    try std.testing.expect(parsed.value.artifact_bundle.persisted);
    try std.testing.expectEqualStrings(WORK_CELL_RECEIPT_SCHEMA, parsed.value.work_cell.schema_version);
    try std.testing.expectEqualStrings("zig_operation_specific", parsed.value.work_cell.controller);
    try std.testing.expectEqualStrings(
        "task_audit_observed_to_verified_or_blocked",
        parsed.value.work_cell.formal_transition,
    );
    try std.testing.expectEqualStrings("read_only", parsed.value.work_cell.effect_class);
    try std.testing.expectEqualStrings("verified", parsed.value.work_cell.phase);
    try std.testing.expect(parsed.value.work_cell.formal_gate_admitted);
    try std.testing.expect(parsed.value.work_cell.pipeline_admitted);
    try std.testing.expect(!parsed.value.work_cell.mutation_authorized);
    try std.testing.expectEqualStrings("audit_result_only", parsed.value.work_cell.authorization_scope);
    try std.testing.expectEqualStrings(
        parsed.value.identity.snapshot_revision,
        parsed.value.work_cell.snapshot_revision orelse return error.MissingWorkCellRevision,
    );
    try std.testing.expectEqualStrings(
        parsed.value.checker.verdict_sha256,
        parsed.value.work_cell.verdict_sha256 orelse return error.MissingWorkCellVerdictHash,
    );
    try std.testing.expect(!parsed.value.work_cell.andon.tripped);
    try std.testing.expect(parsed.value.work_cell.andon.reason_code == null);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.work_cell.andon.permitted_recovery.len);
    try std.testing.expect(parsed.value.pipeline.admitted);
    try std.testing.expectEqualStrings("none", parsed.value.pipeline.failure_kind);
    try std.testing.expect(parsed.value.pipeline.telemetry_persisted);
    try std.testing.expectEqualStrings("not_applicable_read_only", parsed.value.transaction.reobserve);
    try std.testing.expectEqualStrings("not_applicable_read_only", parsed.value.transaction.cas);
    try std.testing.expectEqualStrings("not_applicable_read_only", parsed.value.transaction.rollback);

    const index_bytes = try readSmallFile(std.testing.allocator, telemetry_path);
    defer std.testing.allocator.free(index_bytes);
    try std.testing.expectEqual(@as(u8, '\n'), index_bytes[index_bytes.len - 1]);
    const IndexProbe = struct {
        schema_version: []const u8,
        event_id: []const u8,
        bundle_rel: []const u8,
        bundle_schema: []const u8,
        manifest_sha256: []const u8,
        receipt_sha256: []const u8,
        started_wall_ns: i128,
        request_id: []const u8,
        snapshot_revision: []const u8,
        pipeline_admitted: bool,
        failure_kind: []const u8,
    };
    var index = try std.json.parseFromSlice(
        IndexProbe,
        std.testing.allocator,
        std.mem.trim(u8, index_bytes, "\r\n"),
        .{ .ignore_unknown_fields = false },
    );
    defer index.deinit();
    try std.testing.expectEqualStrings(artifact_store.INDEX_SCHEMA, index.value.schema_version);
    try std.testing.expectEqualStrings(artifact_store.BUNDLE_SCHEMA, index.value.bundle_schema);
    try std.testing.expectEqualStrings(parsed.value.artifact_bundle.event_id, index.value.event_id);
    try std.testing.expectEqualStrings(parsed.value.identity.request_id, index.value.request_id);
    try std.testing.expectEqualStrings(parsed.value.identity.snapshot_revision, index.value.snapshot_revision);
    try std.testing.expect(index.value.pipeline_admitted);
    const receipt_hash = artifact_store.sha256Hex(result);
    try std.testing.expectEqualStrings(receipt_hash[0..], index.value.receipt_sha256);

    const bundle_dir = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/{s}",
        .{ root_buffer[0..root_len], index.value.bundle_rel },
    );
    defer std.testing.allocator.free(bundle_dir);
    const receipt_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/receipt.json", .{bundle_dir});
    defer std.testing.allocator.free(receipt_path);
    const stored_receipt = try readSmallFile(std.testing.allocator, receipt_path);
    defer std.testing.allocator.free(stored_receipt);
    try std.testing.expectEqualStrings(result, stored_receipt);

    const artifact_expectations = [_]struct { name: []const u8, expected_hash: ?[]const u8 }{
        .{ .name = "snapshot-source.bin", .expected_hash = null },
        .{ .name = "snapshot.json", .expected_hash = parsed.value.identity.snapshot_sha256 },
        .{ .name = "proposal.json", .expected_hash = parsed.value.identity.proposal_sha256 },
        .{ .name = "request.json", .expected_hash = null },
        .{ .name = "verdict.json", .expected_hash = parsed.value.checker.verdict_sha256 },
        .{ .name = "checker-stdout.bin", .expected_hash = null },
        .{ .name = "checker-stderr.bin", .expected_hash = null },
        .{ .name = "checker-provenance.json", .expected_hash = parsed.value.checker.provenance.manifest_sha256 },
        .{ .name = "checker-build-receipt.json", .expected_hash = null },
        .{ .name = "manifest.json", .expected_hash = index.value.manifest_sha256 },
    };
    for (artifact_expectations) |expectation| {
        const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ bundle_dir, expectation.name });
        defer std.testing.allocator.free(path);
        const bytes = try readSmallFile(std.testing.allocator, path);
        defer std.testing.allocator.free(bytes);
        if (expectation.expected_hash) |expected| {
            const actual = artifact_store.sha256Hex(bytes);
            try std.testing.expectEqualStrings(expected, actual[0..]);
        }
    }
    const manifest_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/manifest.json", .{bundle_dir});
    defer std.testing.allocator.free(manifest_path);
    const manifest_bytes = try readSmallFile(std.testing.allocator, manifest_path);
    defer std.testing.allocator.free(manifest_bytes);
    const ManifestProbe = struct {
        schema_version: []const u8,
        event_id: []const u8,
        completion_marker: bool,
        files: []const struct { name: []const u8, bytes: usize, sha256: []const u8 },
    };
    var manifest = try std.json.parseFromSlice(ManifestProbe, std.testing.allocator, manifest_bytes, .{ .ignore_unknown_fields = true });
    defer manifest.deinit();
    try std.testing.expectEqualStrings(artifact_store.BUNDLE_SCHEMA, manifest.value.schema_version);
    try std.testing.expectEqualStrings(index.value.event_id, manifest.value.event_id);
    try std.testing.expect(manifest.value.completion_marker);
    try std.testing.expectEqual(@as(usize, 10), manifest.value.files.len);
    for (manifest.value.files) |record| {
        const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ bundle_dir, record.name });
        defer std.testing.allocator.free(path);
        const bytes = try readSmallFile(std.testing.allocator, path);
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqual(record.bytes, bytes.len);
        const actual = artifact_store.sha256Hex(bytes);
        try std.testing.expectEqualStrings(record.sha256, actual[0..]);
    }

    // A machine-checked block is returned as a typed counterexample receipt,
    // not as an opaque process failure. This snapshot is structurally valid
    // but a terminal task has no verified_by evidence, so Lean must name the
    // violated invariant and the pipeline must remain closed.
    const counterexample = try auditSnapshot(
        std.testing.allocator,
        1,
        audit_blocked_fixture,
        .{ .checker_path = checker_path, .expected_sha256 = expected_sha256, .timeout_ms = 30_000 },
        telemetry_path,
        null,
        time.nowWallNs(),
        time.nowNs(),
    );
    defer std.testing.allocator.free(counterexample);
    const CounterexampleProbe = struct {
        verdict: struct { checker_admitted: bool, reason_codes: []const []const u8 },
        work_cell: struct {
            phase: []const u8,
            formal_gate_admitted: bool,
            pipeline_admitted: bool,
            mutation_authorized: bool,
            andon: struct {
                tripped: bool,
                reason_code: []const u8,
                permitted_recovery: []const []const u8,
            },
        },
        pipeline: struct { admitted: bool, failure_kind: []const u8, telemetry_persisted: bool },
    };
    var counterexample_parsed = try std.json.parseFromSlice(
        CounterexampleProbe,
        std.testing.allocator,
        counterexample,
        .{ .ignore_unknown_fields = true },
    );
    defer counterexample_parsed.deinit();
    try std.testing.expect(!counterexample_parsed.value.verdict.checker_admitted);
    try std.testing.expectEqual(@as(usize, 1), counterexample_parsed.value.verdict.reason_codes.len);
    try std.testing.expectEqualStrings(
        "terminal_evidence_missing",
        counterexample_parsed.value.verdict.reason_codes[0],
    );
    try std.testing.expectEqualStrings("blocked", counterexample_parsed.value.work_cell.phase);
    try std.testing.expect(!counterexample_parsed.value.work_cell.formal_gate_admitted);
    try std.testing.expect(!counterexample_parsed.value.work_cell.pipeline_admitted);
    try std.testing.expect(!counterexample_parsed.value.work_cell.mutation_authorized);
    try std.testing.expect(counterexample_parsed.value.work_cell.andon.tripped);
    try std.testing.expectEqualStrings(
        "formal_counterexample",
        counterexample_parsed.value.work_cell.andon.reason_code,
    );
    try std.testing.expectEqual(@as(usize, 1), counterexample_parsed.value.work_cell.andon.permitted_recovery.len);
    try std.testing.expectEqualStrings(
        "inspect_typed_counterexample",
        counterexample_parsed.value.work_cell.andon.permitted_recovery[0],
    );
    try std.testing.expect(!counterexample_parsed.value.pipeline.admitted);
    try std.testing.expectEqualStrings("checker_blocked", counterexample_parsed.value.pipeline.failure_kind);
    try std.testing.expect(counterexample_parsed.value.pipeline.telemetry_persisted);

    // Regression for a production contract drift: the compiled checker may
    // return a valid admit verdict while its adjacent build provenance is
    // absent or malformed.  Exercise that ordering through the whole audit
    // pipeline and prove the receipt never upgrades the checker verdict into
    // pipeline admission without valid provenance.
    const copied_checker_path = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/checker-with-invalid-provenance",
        .{root_buffer[0..root_len]},
    );
    defer std.testing.allocator.free(copied_checker_path);
    try copyTestFile(checker_path, copied_checker_path, runtime.MAX_CHECKER_BYTES);
    const copied_checker_path_z = try std.testing.allocator.dupeZ(u8, copied_checker_path);
    defer std.testing.allocator.free(copied_checker_path_z);
    if (pfs.chmod(copied_checker_path_z.ptr, 0o700) != 0) return error.SkipZigTest;

    const source_provenance_path = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}.provenance.json",
        .{checker_path},
    );
    defer std.testing.allocator.free(source_provenance_path);
    const copied_provenance_path = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}.provenance.json",
        .{copied_checker_path},
    );
    defer std.testing.allocator.free(copied_provenance_path);
    try copyTestFile(source_provenance_path, copied_provenance_path, 64 * 1024);
    const copied_receipt_path = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}.build-receipt.json",
        .{copied_checker_path},
    );
    defer std.testing.allocator.free(copied_receipt_path);
    try writeTestFile(copied_receipt_path, "{not-json}\n");

    const provenance_blocked = try auditSnapshot(
        std.testing.allocator,
        1,
        audit_fixture,
        .{ .checker_path = copied_checker_path, .expected_sha256 = expected_sha256, .timeout_ms = 30_000 },
        telemetry_path,
        null,
        time.nowWallNs(),
        time.nowNs(),
    );
    defer std.testing.allocator.free(provenance_blocked);
    const ProvenanceBlockedProbe = struct {
        checker: struct { runtime_failure_kind: []const u8, provenance: ?std.json.Value },
        verdict: struct { checker_admitted: bool },
        work_cell: struct {
            phase: []const u8,
            formal_gate_admitted: bool,
            pipeline_admitted: bool,
            mutation_authorized: bool,
            andon: struct { reason_code: []const u8, permitted_recovery: []const []const u8 },
        },
        pipeline: struct {
            admitted: bool,
            failure_kind: []const u8,
            source_error: ?[]const u8,
            telemetry_persisted: bool,
        },
    };
    var provenance_blocked_parsed = try std.json.parseFromSlice(
        ProvenanceBlockedProbe,
        std.testing.allocator,
        provenance_blocked,
        .{ .ignore_unknown_fields = true },
    );
    defer provenance_blocked_parsed.deinit();
    try std.testing.expectEqualStrings(
        "none",
        provenance_blocked_parsed.value.checker.runtime_failure_kind,
    );
    try std.testing.expect(provenance_blocked_parsed.value.checker.provenance == null);
    try std.testing.expect(provenance_blocked_parsed.value.verdict.checker_admitted);
    try std.testing.expectEqualStrings("blocked", provenance_blocked_parsed.value.work_cell.phase);
    try std.testing.expect(provenance_blocked_parsed.value.work_cell.formal_gate_admitted);
    try std.testing.expect(!provenance_blocked_parsed.value.work_cell.pipeline_admitted);
    try std.testing.expect(!provenance_blocked_parsed.value.work_cell.mutation_authorized);
    try std.testing.expectEqualStrings(
        "formal_runtime_unavailable",
        provenance_blocked_parsed.value.work_cell.andon.reason_code,
    );
    try std.testing.expectEqualStrings(
        "inspect_formal_runtime_and_provenance",
        provenance_blocked_parsed.value.work_cell.andon.permitted_recovery[0],
    );
    try std.testing.expect(!provenance_blocked_parsed.value.pipeline.admitted);
    try std.testing.expectEqualStrings(
        "checker_provenance_invalid",
        provenance_blocked_parsed.value.pipeline.failure_kind,
    );
    try std.testing.expectEqualStrings(
        "InvalidBuildReceiptJson",
        provenance_blocked_parsed.value.pipeline.source_error orelse return error.MissingProvenanceError,
    );
    try std.testing.expect(provenance_blocked_parsed.value.pipeline.telemetry_persisted);

    var tampered_hash = expected_sha256;
    tampered_hash[0] = if (tampered_hash[0] == '0') '1' else '0';
    const blocked = try auditSnapshot(
        std.testing.allocator,
        1,
        audit_fixture,
        .{ .checker_path = checker_path, .expected_sha256 = tampered_hash, .timeout_ms = 30_000 },
        telemetry_path,
        null,
        time.nowWallNs(),
        time.nowNs(),
    );
    defer std.testing.allocator.free(blocked);
    const BlockedProbe = struct {
        checker: struct { runtime_failure_kind: []const u8 },
        work_cell: struct {
            phase: []const u8,
            formal_gate_admitted: bool,
            pipeline_admitted: bool,
            mutation_authorized: bool,
            andon: struct { reason_code: []const u8 },
        },
        pipeline: struct { admitted: bool, failure_kind: []const u8, telemetry_persisted: bool },
    };
    var blocked_parsed = try std.json.parseFromSlice(BlockedProbe, std.testing.allocator, blocked, .{ .ignore_unknown_fields = true });
    defer blocked_parsed.deinit();
    try std.testing.expect(!blocked_parsed.value.pipeline.admitted);
    try std.testing.expectEqualStrings("runtime_failure", blocked_parsed.value.pipeline.failure_kind);
    try std.testing.expectEqualStrings("checker_hash_mismatch", blocked_parsed.value.checker.runtime_failure_kind);
    try std.testing.expectEqualStrings("blocked", blocked_parsed.value.work_cell.phase);
    try std.testing.expect(!blocked_parsed.value.work_cell.formal_gate_admitted);
    try std.testing.expect(!blocked_parsed.value.work_cell.pipeline_admitted);
    try std.testing.expect(!blocked_parsed.value.work_cell.mutation_authorized);
    try std.testing.expectEqualStrings(
        "formal_runtime_unavailable",
        blocked_parsed.value.work_cell.andon.reason_code,
    );
    try std.testing.expect(blocked_parsed.value.pipeline.telemetry_persisted);

    // Persistence is part of the work cell rather than post-hoc diagnostics.
    // Even a valid Lean admit must become a typed stop-the-line result when the
    // immutable evidence bundle cannot be durably published.
    const telemetry_blocker = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/telemetry-blocker",
        .{root_buffer[0..root_len]},
    );
    defer std.testing.allocator.free(telemetry_blocker);
    try writeTestFile(telemetry_blocker, "not a directory\n");
    const impossible_telemetry_path = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/events-v1.jsonl",
        .{telemetry_blocker},
    );
    defer std.testing.allocator.free(impossible_telemetry_path);
    const evidence_blocked = try auditSnapshot(
        std.testing.allocator,
        1,
        audit_fixture,
        .{ .checker_path = checker_path, .expected_sha256 = expected_sha256, .timeout_ms = 30_000 },
        impossible_telemetry_path,
        null,
        time.nowWallNs(),
        time.nowNs(),
    );
    defer std.testing.allocator.free(evidence_blocked);
    const EvidenceBlockedProbe = struct {
        work_cell: struct {
            phase: []const u8,
            formal_gate_admitted: bool,
            pipeline_admitted: bool,
            mutation_authorized: bool,
            andon: struct { reason_code: []const u8, permitted_recovery: []const []const u8 },
        },
        pipeline: struct { admitted: bool, failure_kind: []const u8, telemetry_persisted: bool },
    };
    var evidence_blocked_parsed = try std.json.parseFromSlice(
        EvidenceBlockedProbe,
        std.testing.allocator,
        evidence_blocked,
        .{ .ignore_unknown_fields = true },
    );
    defer evidence_blocked_parsed.deinit();
    try std.testing.expectEqualStrings("blocked", evidence_blocked_parsed.value.work_cell.phase);
    try std.testing.expect(evidence_blocked_parsed.value.work_cell.formal_gate_admitted);
    try std.testing.expect(!evidence_blocked_parsed.value.work_cell.pipeline_admitted);
    try std.testing.expect(!evidence_blocked_parsed.value.work_cell.mutation_authorized);
    try std.testing.expectEqualStrings(
        "evidence_not_persisted",
        evidence_blocked_parsed.value.work_cell.andon.reason_code,
    );
    try std.testing.expectEqualStrings(
        "restore_evidence_sink_and_rerun_read_only_audit",
        evidence_blocked_parsed.value.work_cell.andon.permitted_recovery[0],
    );
    try std.testing.expect(!evidence_blocked_parsed.value.pipeline.admitted);
    try std.testing.expectEqualStrings(
        "telemetry_not_persisted",
        evidence_blocked_parsed.value.pipeline.failure_kind,
    );
    try std.testing.expect(!evidence_blocked_parsed.value.pipeline.telemetry_persisted);
}

fn readSmallFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    if (fd < 0) return error.FileNotFound;
    defer _ = pfs.close(fd);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buffer: [4096]u8 = undefined;
    while (true) {
        const count = try pfs.readZ(fd, &buffer);
        if (count == 0) break;
        if (out.items.len + count > MAX_RECEIPT_BYTES) return error.FileTooLarge;
        try out.appendSlice(allocator, buffer[0..count]);
    }
    return out.toOwnedSlice(allocator);
}

fn copyTestFile(source_path: []const u8, target_path: []const u8, max_bytes: u64) !void {
    const source_path_z = try std.testing.allocator.dupeZ(u8, source_path);
    defer std.testing.allocator.free(source_path_z);
    const source_fd = pfs.open(source_path_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    if (source_fd < 0) return error.FileNotFound;
    defer _ = pfs.close(source_fd);
    const info = pfs.fileInfo(source_fd) catch return error.FileStatFailed;
    if (!info.is_regular or info.size == 0 or info.size > max_bytes) return error.FileTooLarge;

    const target_path_z = try std.testing.allocator.dupeZ(u8, target_path);
    defer std.testing.allocator.free(target_path_z);
    const target_fd = pfs.open(target_path_z.ptr, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
    }, @as(std.c.mode_t, 0o600));
    if (target_fd < 0) return error.FileCreateFailed;
    defer _ = pfs.close(target_fd);

    var copied: u64 = 0;
    var buffer: [64 * 1024]u8 = undefined;
    while (true) {
        const count = pfs.readZ(source_fd, &buffer) catch return error.FileReadFailed;
        if (count == 0) break;
        copied = std.math.add(u64, copied, count) catch return error.FileTooLarge;
        if (copied > info.size or copied > max_bytes) return error.FileTooLarge;
        var offset: usize = 0;
        while (offset < count) {
            const written = pfs.write(target_fd, buffer[offset..count]);
            if (written <= 0) return error.FileWriteFailed;
            const written_count: usize = @intCast(written);
            if (written_count > count - offset) return error.FileWriteFailed;
            offset += written_count;
        }
    }
    if (copied != info.size) return error.FileChangedDuringRead;
}

test "resolveTelemetryPath treats an empty METACODES_FORMAL_TELEMETRY_PATH as unset" {
    const a = std.testing.allocator;
    const saved = try paths.envOwnedZ(a, "METACODES_FORMAL_TELEMETRY_PATH");
    defer {
        defer if (saved) |v| a.free(v);
        paths.setEnvUtf8("METACODES_FORMAL_TELEMETRY_PATH", saved) catch {};
    }
    try paths.setEnvUtf8("METACODES_FORMAL_TELEMETRY_PATH", "");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const expected = try std.fmt.allocPrint(a, "{s}/research/formal-control/events-v1.jsonl", .{root});
    defer a.free(expected);
    const actual = (try resolveTelemetryPath(a, root, null)) orelse return error.TestUnexpectedResult;
    defer a.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

fn writeTestFile(path: []const u8, bytes: []const u8) !void {
    const path_z = try std.testing.allocator.dupeZ(u8, path);
    defer std.testing.allocator.free(path_z);
    const fd = pfs.open(path_z.ptr, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
    }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.FileCreateFailed;
    defer _ = pfs.close(fd);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const written = pfs.write(fd, bytes[offset..]);
        if (written <= 0) return error.FileWriteFailed;
        const count: usize = @intCast(written);
        if (count > bytes.len - offset) return error.FileWriteFailed;
        offset += count;
    }
}

test "task audit returns structured fail-closed receipt for missing and mismatched kernel" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const missing_path = try std.fmt.allocPrint(a, "{s}/missing-lean-kernel", .{root});
    defer a.free(missing_path);
    const bad_path = try std.fmt.allocPrint(a, "{s}/corrupt-lean-kernel", .{root});
    defer a.free(bad_path);
    try writeTestFile(bad_path, "not-a-valid-kernel");

    const Probe = struct {
        work_cell: struct {
            phase: []const u8,
            formal_gate_admitted: bool,
            andon: struct {
                tripped: bool,
                reason_code: []const u8,
            },
        },
        checker: struct {
            runtime_failure_kind: []const u8,
        },
        pipeline: struct {
            admitted: bool,
            failure_kind: []const u8,
        },
    };
    const cases = [_]struct { path: []const u8, failure: []const u8 }{
        .{ .path = missing_path, .failure = "checker_open_failed" },
        .{ .path = bad_path, .failure = "checker_hash_mismatch" },
    };
    for (cases) |c| {
        const result = try auditSnapshot(
            a,
            1,
            audit_fixture,
            .{ .checker_path = c.path, .expected_sha256 = .{'a'} ** 64, .timeout_ms = 5_000 },
            null,
            null,
            time.nowWallNs(),
            time.nowNs(),
        );
        defer a.free(result);
        var parsed = try std.json.parseFromSlice(Probe, a, result, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expectEqualStrings("blocked", parsed.value.work_cell.phase);
        try std.testing.expect(!parsed.value.work_cell.formal_gate_admitted);
        try std.testing.expect(parsed.value.work_cell.andon.tripped);
        try std.testing.expectEqualStrings("formal_runtime_unavailable", parsed.value.work_cell.andon.reason_code);
        try std.testing.expectEqualStrings(c.failure, parsed.value.checker.runtime_failure_kind);
        try std.testing.expect(!parsed.value.pipeline.admitted);
        try std.testing.expectEqualStrings("runtime_failure", parsed.value.pipeline.failure_kind);
    }
}

test "task audit execute ignores legacy kernel env instead of failing config_invalid" {
    const a = std.testing.allocator;
    const saved = try paths.envOwnedZ(a, "METACODES_FORMAL_KERNEL_PATH");
    defer {
        defer if (saved) |v| a.free(v);
        paths.setEnvUtf8("METACODES_FORMAL_KERNEL_PATH", saved) catch {};
    }
    try paths.setEnvUtf8("METACODES_FORMAL_KERNEL_PATH", "/tmp/old-formal");
    var ctx = ToolContext.simple(a);
    const result = try execute(&ctx, "{\"root_task_id\":1}");
    defer a.free(result);
    const Probe = struct {
        work_cell: struct {
            phase: []const u8,
            formal_gate_admitted: bool,
            andon: struct {
                tripped: bool,
                reason_code: []const u8,
                permitted_recovery: []const []const u8,
            },
        },
        pipeline: struct {
            admitted: bool,
            failure_kind: []const u8,
        },
    };
    var parsed = try std.json.parseFromSlice(Probe, a, result, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("blocked", parsed.value.work_cell.phase);
    try std.testing.expect(!parsed.value.work_cell.formal_gate_admitted);
    try std.testing.expect(parsed.value.work_cell.andon.tripped);
    try std.testing.expectEqualStrings("formal_configuration_unavailable", parsed.value.work_cell.andon.reason_code);
    try std.testing.expectEqualStrings("configure_pinned_formal_kernel", parsed.value.work_cell.andon.permitted_recovery[0]);
    try std.testing.expect(!parsed.value.pipeline.admitted);
    try std.testing.expect(!std.mem.eql(u8, "config_invalid", parsed.value.pipeline.failure_kind));
}

test "task_audit execute fails closed with install hint when auto_download is disabled" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = "{\"lean_kernel\":{\"auto_download\":false}}" });

    paths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
    paths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
    paths.setEnvUtf8("METACODES_LEAN_KERNEL_TIMEOUT_MS", null) catch {};
    paths.setEnvUtf8("METACODES_LEAN_KERNEL_AUTO_DOWNLOAD", null) catch {};
    defer {
        paths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
        paths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
        paths.setEnvUtf8("METACODES_LEAN_KERNEL_TIMEOUT_MS", null) catch {};
        paths.setEnvUtf8("METACODES_LEAN_KERNEL_AUTO_DOWNLOAD", null) catch {};
    }

    var ctx = ToolContext{
        .allocator = a,
        .state_root = root,
    };
    const result = try executeWithLeanOptions(&ctx, "{\"root_task_id\":1}", .{
        .prefix_dir = root,
        .state_root = root,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    });
    defer a.free(result);
    const Probe = struct {
        pipeline: struct {
            admitted: bool,
            failure_kind: []const u8,
            source_error: ?[]const u8,
        },
        work_cell: struct {
            phase: []const u8,
            andon: struct {
                reason_code: []const u8,
            },
        },
    };
    var parsed = try std.json.parseFromSlice(Probe, a, result, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.pipeline.admitted);
    try std.testing.expectEqualStrings("config_missing", parsed.value.pipeline.failure_kind);
    try std.testing.expectEqualStrings("blocked", parsed.value.work_cell.phase);
    try std.testing.expectEqualStrings("formal_configuration_unavailable", parsed.value.work_cell.andon.reason_code);
    const detail = parsed.value.pipeline.source_error orelse return error.MissingSourceError;
    try std.testing.expect(std.mem.indexOf(u8, detail, "metacodes lean install --from") != null);
}
