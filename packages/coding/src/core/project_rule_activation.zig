//! Per-Run production loader for an optional active project rule bundle.
//! Missing `active.json` preserves legacy behavior. Once an active pointer is
//! present, missing/invalid kernel configuration or any artifact drift fails
//! before the provider request and before tool side effects.

const std = @import("std");
const bundle = @import("project_rule_bundle.zig");
const runtime_gate = @import("project_rule_gate.zig");
const transcript = @import("transcript.zig");
const kernel = @import("metacodes-guard").formal.project_harness_runtime;
const protocol = @import("../tools/project_rule_gate.zig");
const observation = @import("metacodes-guard").tools.observation;
const journal_mod = @import("metacodes-guard").core.tool_observation_journal;
const impact_observer = @import("rule_impact_operational_observation.zig");
const session_id_mod = @import("metacodes-kernel").session_id;
const project_harness_build_options = @import("project_harness_build_options");

/// This value is baked into the executable.  Production/library/test roots
/// compile it as false; only `eval:project-harness-shadow` compiles true.
/// Never replace this boundary with an environment variable or CLI option.
pub const artifact_actuation: observation.FormalActuation =
    if (project_harness_build_options.evaluation_shadow) .shadow else .enforced;

test "ordinary product and library roots compile project rules enforced" {
    try std.testing.expectEqual(observation.FormalActuation.enforced, artifact_actuation);
}

/// One product Run owns one durable observation writer and, when configured,
/// one re-attested project rule gate. Keeping both in one value prevents UI
/// adapters from loading an active rule without its evidence sink.
pub const RunControl = struct {
    allocator: std.mem.Allocator,
    session_dir: []u8,
    state_root: ?[]u8 = null,
    journal: journal_mod.Journal,
    project_gate: ?*RunGate,
    operational_observation_id: ?[64]u8,

    /// How `initWithOptions` opens a Run.
    pub const Options = struct {
        /// The project whose active bundle gates the Run
        /// (`<dirname(session_dir)>/project-rules`), named by its root.
        /// Null consults no bundle: the Run is journaled only.
        project_root: ?[]const u8,
        abandoned_run: journal_mod.AbandonedRunPolicy,
        /// Recorded in `run_started` (#184).
        prompt: ?@import("metacodes-guard").core.prompt_sections.Manifest = null,
        abort: ?*const @import("metacodes-base").util.abort.AbortSignal = null,
        report: ?*journal_mod.OpenReport = null,
        state_root: ?[]const u8 = null,
    };

    /// A product session: a Run whose process died is closed as abandoned
    /// (`journal_mod.AbandonedRunPolicy`), and `report` says what `init`
    /// found — the abandoned Run, or why the session is not available.
    pub fn init(
        allocator: std.mem.Allocator,
        session_dir: []const u8,
        session_id: session_id_mod.SessionId,
        project_root: []const u8,
        abort: ?*const @import("metacodes-base").util.abort.AbortSignal,
        report: ?*journal_mod.OpenReport,
    ) !*RunControl {
        return initWithOptions(allocator, session_dir, session_id, .{
            .project_root = project_root,
            .abandoned_run = .record_abandoned,
            .abort = abort,
            .report = report,
        });
    }

    /// `init` for an embedded Session (`AgentSession`, #445): the caller
    /// chooses whether a bundle is consulted, what a Run its dead owner left
    /// open gets, and the prompt manifest `run_started` records.
    pub fn initWithOptions(
        allocator: std.mem.Allocator,
        session_dir: []const u8,
        session_id: session_id_mod.SessionId,
        options: Options,
    ) !*RunControl {
        const self = try allocator.create(RunControl);
        errdefer allocator.destroy(self);
        const owned_session_dir = try allocator.dupe(u8, session_dir);
        errdefer allocator.free(owned_session_dir);
        const owned_state_root: ?[]u8 = if (options.state_root) |sr|
            if (sr.len > 0) try allocator.dupe(u8, sr) else null
        else
            null;
        errdefer if (owned_state_root) |sr| allocator.free(sr);
        const journal = try journal_mod.Journal.initWithOptions(session_dir, session_id, .{
            .prompt = options.prompt,
            .abandoned_run = options.abandoned_run,
            .report = options.report,
        });
        self.* = .{
            .allocator = allocator,
            .session_dir = owned_session_dir,
            .state_root = owned_state_root,
            .journal = journal,
            .project_gate = null,
            .operational_observation_id = null,
        };
        errdefer self.journal.deinit();
        const project_root = options.project_root orelse return self;
        try self.loadProjectGate(project_root, options.abort);
        return self;
    }

    /// Gates the open Run by the active bundle of `project_root`, as
    /// `initWithOptions` does when given one. A Host that tells a journal
    /// that cannot open apart from the project rules refusing the Run
    /// (`AgentSession`, #445) opens with `project_root = null` and calls
    /// this: an error here is the rules' refusal, the Run already closed in
    /// the journal. At most once per RunControl.
    pub fn loadProjectGate(
        self: *RunControl,
        project_root: []const u8,
        abort: ?*const @import("metacodes-base").util.abort.AbortSignal,
    ) !void {
        std.debug.assert(self.project_gate == null);
        self.project_gate = RunGate.loadWithStateRoot(
            self.allocator,
            self.session_dir,
            self.state_root,
            project_root,
            abort,
            self.journal.sink(),
        ) catch |err| {
            // No provider request or tool action can occur before RunControl
            // returns. A gate configuration/artifact failure is therefore a
            // known pre-action abort, not an ambiguous crash window. Close it
            // durably so fixing the configuration does not leave a Run for the
            // next one to abandon; if the close itself fails, it will.
            self.journal.finishRun("project_gate_load_failed") catch {};
            return err;
        };
    }

    pub fn observer(self: *RunControl) observation.Sink {
        return self.journal.sink();
    }

    pub fn executionBoundary(self: *RunControl) @import("metacodes-guard").core.execution_effect.Boundary {
        return self.journal.executionBoundary();
    }

    pub fn formalGate(self: *RunControl) ?protocol.Gate {
        return if (self.project_gate) |gate| gate.gate() else null;
    }

    pub fn requireDetachedIdle(
        self: *RunControl,
        background_jobs: usize,
        team_active: bool,
    ) !void {
        if (self.project_gate != null and (background_jobs != 0 or team_active))
            return error.ProjectRulesRequireDetachedWorkersIdle;
    }

    pub fn finishRun(self: *RunControl, stop_reason: []const u8) !void {
        const gate = self.project_gate orelse {
            try self.journal.finishRun(stop_reason);
            return;
        };
        // Keep the journal lease, marked publication-pending, until the
        // operational observer has been durably persisted and reopened. A crash
        // or publication error after run_finished therefore makes the next Run
        // fail closed instead of silently losing the observer.
        try self.journal.sealRun(stop_reason);
        const binding = try self.journal.finishedRunBinding();
        // Re-attest the active pointer after the durable Run close. A bundle
        // change during the Run is not attributed to either identity. The
        // Run's abort signal is not passed: it stopped the Run (Esc, Ctrl+C,
        // SIGTERM/SIGHUP), and an aborted Run's evidence must still publish,
        // or the lease stays publication-pending and the session closed for
        // good. The kernel's own timeout bounds this call.
        var current = (try bundle.loadVerifiedActive(
            self.allocator,
            gate.directory,
            gate.active.project_sha256,
            gate.runtime.config,
            null,
        )) orelse return error.ActivePointerDisappeared;
        defer current.deinit();
        if (current.revision != gate.active.revision or
            !std.mem.eql(u8, &current.bundle_sha256, &gate.active.bundle_sha256))
            return error.ActiveBundleChangedDuringRun;
        const published = try impact_observer.persist(.{
            .session_dir = self.session_dir,
            .observation = binding,
            .active = .{
                .project_sha256 = gate.active.project_sha256,
                .bundle_sha256 = gate.active.bundle_sha256,
                .bundle_revision = gate.active.revision,
            },
        });
        try self.journal.releaseFinishedRun();
        self.operational_observation_id = published.observation_id;
    }

    /// Host-only handoff to later TinyKG/Lean control work. The identifier is
    /// never injected into actor messages, prompts or tool schemas.
    pub fn operationalObservationId(self: *const RunControl) ?[64]u8 {
        return self.operational_observation_id;
    }

    pub fn deinit(self: *RunControl) void {
        const allocator = self.allocator;
        if (self.project_gate) |gate| gate.deinit();
        self.journal.deinit();
        if (self.state_root) |sr| allocator.free(sr);
        allocator.free(self.session_dir);
        allocator.destroy(self);
    }
};

pub const RunGate = struct {
    allocator: std.mem.Allocator,
    directory: []u8,
    active: bundle.LoadedActive,
    runtime: runtime_gate.RuntimeGate,

    pub fn load(
        allocator: std.mem.Allocator,
        session_dir: []const u8,
        project_root: []const u8,
        abort: ?*const @import("metacodes-base").util.abort.AbortSignal,
        observation_sink: ?@import("metacodes-guard").tools.observation.Sink,
    ) !?*RunGate {
        return loadWithStateRoot(allocator, session_dir, null, project_root, abort, observation_sink);
    }

    pub fn loadWithStateRoot(
        allocator: std.mem.Allocator,
        session_dir: []const u8,
        state_root_opt: ?[]const u8,
        project_root: []const u8,
        abort: ?*const @import("metacodes-base").util.abort.AbortSignal,
        observation_sink: ?@import("metacodes-guard").tools.observation.Sink,
    ) !?*RunGate {
        const directory = (try resolveActiveRulesDirectory(allocator, session_dir, state_root_opt, project_root)) orelse return null;
        errdefer allocator.free(directory);
        // A production formal decision without a durable host journal is not
        // an auditable control loop. Direct RuntimeGate construction remains
        // available to focused tests, but the product loader never creates an
        // active gate that can silently discard its verdict evidence.
        if (observation_sink == null) return error.ProjectObservationSinkMissing;
        const config = switch (kernel.loadConfig()) {
            .configured => |value| value,
            .missing => return error.ProjectKernelConfigurationMissing,
            .invalid => return error.ProjectKernelConfigurationInvalid,
        };
        const project = bundle.projectIdentity(project_root);
        var active = (try bundle.loadVerifiedActive(
            allocator,
            directory,
            project,
            config,
            abort,
        )) orelse return error.ActivePointerDisappeared;
        errdefer active.deinit();
        const self = try allocator.create(RunGate);
        self.* = .{
            .allocator = allocator,
            .directory = directory,
            .active = active,
            .runtime = undefined,
        };
        self.runtime = .{
            .allocator = allocator,
            .active = &self.active,
            .config = config,
            .abort = abort,
            .actuation = artifact_actuation,
            .evidence_dir = session_dir,
            .observation_sink = observation_sink,
            .auto_exact_edit_recovery = true,
        };
        return self;
    }

    pub fn gate(self: *RunGate) protocol.Gate {
        return self.runtime.protocolGate();
    }

    pub fn deinit(self: *RunGate) void {
        const allocator = self.allocator;
        self.active.deinit();
        allocator.free(self.directory);
        allocator.destroy(self);
    }
};

fn resolveActiveRulesDirectory(
    allocator: std.mem.Allocator,
    session_dir: []const u8,
    state_root_opt: ?[]const u8,
    project_root: []const u8,
) !?[]u8 {
    const project_dir = std.fs.path.dirname(session_dir) orelse return error.InvalidSessionDirectory;
    const beside_session = try std.fmt.allocPrint(allocator, "{s}/project-rules", .{project_dir});
    if (bundle.hasActive(beside_session)) return beside_session;
    allocator.free(beside_session);

    const state_root = state_root_opt orelse return null;
    if (state_root.len == 0 or project_root.len == 0) return null;

    const hashes = try transcript.sessionCwdHashes(allocator, project_root);
    const canonical_dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}/project-rules", .{ state_root, hashes.canonical[0..] });
    if (bundle.hasActive(canonical_dir)) return canonical_dir;
    allocator.free(canonical_dir);

    for (hashes.legacySlice()) |legacy_hash| {
        const legacy_dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}/project-rules", .{ state_root, legacy_hash[0..] });
        if (bundle.hasActive(legacy_dir)) return legacy_dir;
        allocator.free(legacy_dir);
    }
    return null;
}

test "resolveActiveRulesDirectory falls back to state_root when sessions_root is separate" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];

    const project_root = try std.fmt.allocPrint(allocator, "{s}/work", .{base});
    defer allocator.free(project_root);
    const state_root = try std.fmt.allocPrint(allocator, "{s}/state", .{base});
    defer allocator.free(state_root);
    const sessions_root = try std.fmt.allocPrint(allocator, "{s}/sessions", .{base});
    defer allocator.free(sessions_root);
    try @import("metacodes-base").util.fs.mkdirParents(project_root);

    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef01234567").?;
    const session_dir = try transcript.sessionDir(allocator, .{ .path = sessions_root }, project_root, sid);
    defer allocator.free(session_dir);
    try @import("metacodes-base").util.fs.mkdirParents(session_dir);

    const hash = try transcript.sessionCwdHash(allocator, project_root);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    defer allocator.free(rules_dir);
    try @import("metacodes-base").util.fs.mkdirParents(rules_dir);
    const active_path = try std.fmt.allocPrintSentinel(allocator, "{s}/active.json", .{rules_dir}, 0);
    defer allocator.free(active_path);
    const pfs = @import("platform").fs;
    const fd = pfs.open(active_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(fd >= 0);
    defer pfs.close(fd);
    try std.testing.expect(pfs.writeAll(fd, "{}\n"));

    const none_without_state = try resolveActiveRulesDirectory(allocator, session_dir, null, project_root);
    try std.testing.expect(none_without_state == null);

    const found = (try resolveActiveRulesDirectory(allocator, session_dir, state_root, project_root)).?;
    defer allocator.free(found);
    try std.testing.expectEqualStrings(rules_dir, found);
}

test "production loader keeps an unconfigured project without active pointer unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const session = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/session",
        .{root_buffer[0..root_len]},
    );
    defer std.testing.allocator.free(session);
    const loaded = try RunGate.load(std.testing.allocator, session, root_buffer[0..root_len], null, null);
    try std.testing.expect(loaded == null);
}

test "RunControl keeps the returned journal sink address stable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const session_dir = try std.fmt.allocPrint(std.testing.allocator, "{s}/session", .{root});
    defer std.testing.allocator.free(session_dir);
    try @import("metacodes-base").util.fs.mkdirParents(session_dir);
    const session = session_id_mod.SessionId.fromSlice("0123456789abcdef01234567").?;
    const control = try RunControl.init(std.testing.allocator, session_dir, session, root, null, null);
    const sink = control.observer();
    try std.testing.expect(sink.emit(.{ .dispatch_started = .{
        .id = "stable-sink",
        .requested_name = "Read",
        .dispatched_name = "Read",
        .origin = .authoritative,
        .agent_depth = 0,
        .input_bytes = 2,
        .input_sha256 = observation.sha256Hex("{}"),
    } }));
    try std.testing.expect(sink.emit(.{ .dispatch_finished = .{
        .id = "stable-sink",
        .requested_name = "Read",
        .dispatched_name = "Read",
        .origin = .authoritative,
        .agent_depth = 0,
        .outcome = .succeeded,
        .error_code = null,
        .elapsed_ms = 1,
        .result_present = true,
        .result_bytes = 2,
        .result_sha256 = observation.sha256Hex("ok"),
        .effect = null,
        .effect_valid = true,
    } }));
    try control.finishRun("end_turn");
    const binding = try control.journal.runBinding();
    control.deinit();
    var loaded = try journal_mod.loadRunDispatches(std.testing.allocator, session_dir, binding);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), loaded.dispatches.len);
}
