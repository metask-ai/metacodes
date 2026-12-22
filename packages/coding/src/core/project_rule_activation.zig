//! Per-Run production loader for an optional active project rule bundle.
//! Missing `active.json` preserves legacy behavior. Once an active pointer is
//! present, missing/invalid kernel configuration or any artifact drift fails
//! before the provider request and before tool side effects.

const std = @import("std");
const bundle = @import("project_rule_bundle.zig");
const runtime_gate = @import("project_rule_gate.zig");
const transcript = @import("transcript.zig");
const lean_trigger = @import("../formal/lean_trigger.zig");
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
    require_state_root: bool = false,
    cwd: ?[]u8 = null,
    legacy_root: ?[]u8 = null,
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
        require_state_root: bool = false,
        cwd: ?[]const u8 = null,
        legacy_root: ?[]const u8 = null,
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
        const owned_cwd = try dupeNonEmpty(allocator, options.cwd);
        errdefer if (owned_cwd) |value| allocator.free(value);
        const owned_legacy_root = try dupeNonEmpty(allocator, options.legacy_root);
        errdefer if (owned_legacy_root) |value| allocator.free(value);
        const journal = try journal_mod.Journal.initWithOptions(session_dir, session_id, .{
            .prompt = options.prompt,
            .abandoned_run = options.abandoned_run,
            .report = options.report,
        });
        self.* = .{
            .allocator = allocator,
            .session_dir = owned_session_dir,
            .state_root = owned_state_root,
            .require_state_root = options.require_state_root,
            .cwd = owned_cwd,
            .legacy_root = owned_legacy_root,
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
        self.project_gate = RunGate.loadWithOptions(
            self.allocator,
            self.session_dir,
            project_root,
            abort,
            self.journal.sink(),
            .{
                .state_root = self.state_root,
                .require_state_root = self.require_state_root,
                .cwd = self.cwd,
                .legacy_root = self.legacy_root,
            },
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
        if (self.cwd) |value| allocator.free(value);
        if (self.legacy_root) |value| allocator.free(value);
        allocator.free(self.session_dir);
        allocator.destroy(self);
    }
};

fn dupeNonEmpty(allocator: std.mem.Allocator, value: ?[]const u8) !?[]u8 {
    const text = value orelse return null;
    if (text.len == 0) return null;
    return try allocator.dupe(u8, text);
}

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

    pub const LoadOptions = struct {
        state_root: ?[]const u8 = null,
        require_state_root: bool = false,
        cwd: ?[]const u8 = null,
        legacy_root: ?[]const u8 = null,
    };

    pub fn loadWithStateRoot(
        allocator: std.mem.Allocator,
        session_dir: []const u8,
        state_root_opt: ?[]const u8,
        project_root: []const u8,
        abort: ?*const @import("metacodes-base").util.abort.AbortSignal,
        observation_sink: ?@import("metacodes-guard").tools.observation.Sink,
    ) !?*RunGate {
        return loadWithOptions(allocator, session_dir, project_root, abort, observation_sink, .{
            .state_root = state_root_opt,
        });
    }

    pub fn loadWithOptions(
        allocator: std.mem.Allocator,
        session_dir: []const u8,
        project_root: []const u8,
        abort: ?*const @import("metacodes-base").util.abort.AbortSignal,
        observation_sink: ?@import("metacodes-guard").tools.observation.Sink,
        options: LoadOptions,
    ) !?*RunGate {
        if (options.require_state_root) {
            const sr = options.state_root orelse return error.ProjectRulesStateRootUnavailable;
            if (sr.len == 0) return error.ProjectRulesStateRootUnavailable;
        }
        const directory = (try findActiveRulesDirectory(allocator, .{
            .session_dir = session_dir,
            .state_root = options.state_root,
            .project_root = project_root,
            .cwd = options.cwd orelse project_root,
            .legacy_root = options.legacy_root,
        })) orelse return null;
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

pub fn prefetchActiveRules(
    prefetcher: *lean_trigger.Prefetcher,
    allocator: std.mem.Allocator,
    session_dir: []const u8,
    state_root_opt: ?[]const u8,
    project_root: []const u8,
    require_state_root: bool,
    lean_opts: lean_trigger.EnsureOptions,
) bool {
    return prefetchActiveRulesFor(prefetcher, allocator, .{
        .session_dir = session_dir,
        .state_root = state_root_opt,
        .project_root = project_root,
        .cwd = project_root,
        .legacy_root = null,
    }, require_state_root, lean_opts);
}

pub fn prefetchActiveRulesFor(
    prefetcher: *lean_trigger.Prefetcher,
    allocator: std.mem.Allocator,
    lookup: RulesLookup,
    require_state_root: bool,
    lean_opts: lean_trigger.EnsureOptions,
) bool {
    if (require_state_root and nonEmptyRoot(lookup.state_root) == null) return false;
    const rules_dir = (findActiveRulesDirectory(allocator, lookup) catch return false) orelse return false;
    defer allocator.free(rules_dir);
    var opts = lean_opts;
    if (opts.state_root.len == 0) {
        if (nonEmptyRoot(lookup.state_root)) |sr| opts.state_root = sr;
    }
    return prefetcher.startForResolvedRules(rules_dir, opts);
}

pub fn ensureActiveRulesLean(
    allocator: std.mem.Allocator,
    io: std.Io,
    session_dir: []const u8,
    state_root_opt: ?[]const u8,
    project_root: []const u8,
    require_state_root: bool,
    lean_opts: lean_trigger.EnsureOptions,
) (error{ ProjectRulesStateRootUnavailable, InvalidSessionDirectory } || lean_trigger.Error)!lean_trigger.EnsureResult {
    if (require_state_root) {
        const sr = state_root_opt orelse return error.ProjectRulesStateRootUnavailable;
        if (sr.len == 0) return error.ProjectRulesStateRootUnavailable;
    }
    const rules_dir = (try resolveActiveRulesDirectory(allocator, session_dir, state_root_opt, project_root)) orelse return .not_needed;
    defer allocator.free(rules_dir);
    var opts = lean_opts;
    if (opts.state_root.len == 0) {
        if (state_root_opt) |sr| if (sr.len > 0) {
            opts.state_root = sr;
        };
    }
    return lean_trigger.ensureForResolvedRules(allocator, io, rules_dir, opts);
}

pub const RulesLookup = struct {
    session_dir: []const u8,
    state_root: ?[]const u8,
    project_root: []const u8,
    cwd: []const u8,
    legacy_root: ?[]const u8,
};

pub fn resolveActiveRulesDirectory(
    allocator: std.mem.Allocator,
    session_dir: []const u8,
    state_root_opt: ?[]const u8,
    project_root: []const u8,
) !?[]u8 {
    return findActiveRulesDirectory(allocator, .{
        .session_dir = session_dir,
        .state_root = state_root_opt,
        .project_root = project_root,
        .cwd = project_root,
        .legacy_root = null,
    });
}

pub const HashStyle = enum { host, posix, windows };

pub fn findActiveRulesDirectory(allocator: std.mem.Allocator, lookup: RulesLookup) !?[]u8 {
    return findActiveRulesDirectoryForStyle(allocator, lookup, .host);
}

pub fn findActiveRulesDirectoryForStyle(allocator: std.mem.Allocator, lookup: RulesLookup, style: HashStyle) !?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const candidates = try rulesDirectoryCandidates(arena_state.allocator(), lookup, style);
    for (candidates) |candidate| {
        if (bundle.hasActive(candidate)) return try allocator.dupe(u8, candidate);
    }
    return null;
}

pub fn rulesDirectoryCandidates(arena: std.mem.Allocator, lookup: RulesLookup, style: HashStyle) ![]const []const u8 {
    const session_parent = std.fs.path.dirname(lookup.session_dir) orelse return error.InvalidSessionDirectory;
    var hashes: std.ArrayList([16]u8) = .empty;
    const sources = [_][]const u8{ lookup.project_root, lookup.cwd };
    var per_source: [sources.len]transcript.CwdHashes = undefined;
    var present: [sources.len]bool = @splat(false);
    for (sources, 0..) |source, index| {
        if (source.len == 0) continue;
        per_source[index] = switch (style) {
            .host => try transcript.sessionCwdHashes(arena, source),
            .posix => try transcript.sessionCwdHashesForStyle(arena, source, null, false),
            .windows => try transcript.sessionCwdHashesForStyle(arena, source, null, true),
        };
        present[index] = true;
        try appendUniqueHash(arena, &hashes, per_source[index].canonical);
    }
    for (sources, 0..) |_, index| {
        if (!present[index]) continue;
        for (per_source[index].legacySlice()) |legacy_hash| try appendUniqueHash(arena, &hashes, legacy_hash);
    }

    var candidates: std.ArrayList([]const u8) = .empty;
    if (nonEmptyRoot(lookup.state_root)) |state_root| {
        for (hashes.items) |hash| {
            try appendUniqueCandidate(arena, &candidates, try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] }));
        }
    }
    try appendUniqueCandidate(arena, &candidates, try std.fmt.allocPrint(arena, "{s}/project-rules", .{session_parent}));
    const session_hash = std.fs.path.basename(session_parent);
    const session_hash_is_cwd_hash = isCwdHash(session_hash);
    if (session_hash_is_cwd_hash) {
        if (std.fs.path.dirname(session_parent)) |projects_dir| {
            for (hashes.items) |hash| {
                try appendUniqueCandidate(arena, &candidates, try std.fmt.allocPrint(arena, "{s}/{s}/project-rules", .{ projects_dir, hash[0..] }));
            }
        }
    }
    if (nonEmptyRoot(lookup.legacy_root)) |legacy_root| {
        if (session_hash_is_cwd_hash) {
            try appendUniqueCandidate(arena, &candidates, try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ legacy_root, session_hash }));
        }
        for (hashes.items) |hash| {
            try appendUniqueCandidate(arena, &candidates, try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ legacy_root, hash[0..] }));
        }
    }
    return candidates.toOwnedSlice(arena);
}

fn nonEmptyRoot(root: ?[]const u8) ?[]const u8 {
    const value = root orelse return null;
    return if (value.len > 0) value else null;
}

fn isCwdHash(text: []const u8) bool {
    if (text.len != 16) return false;
    for (text) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

fn appendUniqueHash(arena: std.mem.Allocator, hashes: *std.ArrayList([16]u8), hash: [16]u8) !void {
    for (hashes.items) |existing| if (std.mem.eql(u8, &existing, &hash)) return;
    try hashes.append(arena, hash);
}

fn appendUniqueCandidate(arena: std.mem.Allocator, candidates: *std.ArrayList([]const u8), candidate: []const u8) !void {
    for (candidates.items) |existing| if (std.mem.eql(u8, existing, candidate)) return;
    try candidates.append(arena, candidate);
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

test "resolveActiveRulesDirectory prefers explicit different state_root over stale beside_session" {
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

    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef01234568").?;
    const session_dir = try transcript.sessionDir(allocator, .{ .path = sessions_root }, project_root, sid);
    defer allocator.free(session_dir);
    try @import("metacodes-base").util.fs.mkdirParents(session_dir);

    const pfs = @import("platform").fs;
    const stale_dir = try std.fmt.allocPrint(allocator, "{s}/project-rules", .{std.fs.path.dirname(session_dir).?});
    defer allocator.free(stale_dir);
    try @import("metacodes-base").util.fs.mkdirParents(stale_dir);
    const stale_active = try std.fmt.allocPrintSentinel(allocator, "{s}/active.json", .{stale_dir}, 0);
    defer allocator.free(stale_active);
    {
        const fd = pfs.open(stale_active.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
        try std.testing.expect(fd >= 0);
        defer pfs.close(fd);
        try std.testing.expect(pfs.writeAll(fd, "{}\n"));
    }

    const hash = try transcript.sessionCwdHash(allocator, project_root);
    const state_rules_dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    defer allocator.free(state_rules_dir);
    try @import("metacodes-base").util.fs.mkdirParents(state_rules_dir);
    const state_active = try std.fmt.allocPrintSentinel(allocator, "{s}/active.json", .{state_rules_dir}, 0);
    defer allocator.free(state_active);
    {
        const fd = pfs.open(state_active.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
        try std.testing.expect(fd >= 0);
        defer pfs.close(fd);
        try std.testing.expect(pfs.writeAll(fd, "{}\n"));
    }

    const chosen = (try resolveActiveRulesDirectory(allocator, session_dir, state_root, project_root)).?;
    defer allocator.free(chosen);
    try std.testing.expectEqualStrings(state_rules_dir, chosen);

    const fallback = (try resolveActiveRulesDirectory(allocator, session_dir, null, project_root)).?;
    defer allocator.free(fallback);
    try std.testing.expectEqualStrings(stale_dir, fallback);
}

test "resolveActiveRulesDirectory falls back to beside_session when explicit state_root has no active rules" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];

    const project_root = try std.fmt.allocPrint(allocator, "{s}/work", .{base});
    defer allocator.free(project_root);
    const empty_state_root = try std.fmt.allocPrint(allocator, "{s}/empty-state", .{base});
    defer allocator.free(empty_state_root);
    const sessions_root = try std.fmt.allocPrint(allocator, "{s}/sessions", .{base});
    defer allocator.free(sessions_root);
    try @import("metacodes-base").util.fs.mkdirParents(project_root);
    try @import("metacodes-base").util.fs.mkdirParents(empty_state_root);

    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef0123456b").?;
    const session_dir = try transcript.sessionDir(allocator, .{ .path = sessions_root }, project_root, sid);
    defer allocator.free(session_dir);
    try @import("metacodes-base").util.fs.mkdirParents(session_dir);

    const pfs = @import("platform").fs;
    const beside_dir = try std.fmt.allocPrint(allocator, "{s}/project-rules", .{std.fs.path.dirname(session_dir).?});
    defer allocator.free(beside_dir);
    try @import("metacodes-base").util.fs.mkdirParents(beside_dir);
    const beside_active = try std.fmt.allocPrintSentinel(allocator, "{s}/active.json", .{beside_dir}, 0);
    defer allocator.free(beside_active);
    {
        const fd = pfs.open(beside_active.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
        try std.testing.expect(fd >= 0);
        defer pfs.close(fd);
        try std.testing.expect(pfs.writeAll(fd, "{}\n"));
    }

    const with_explicit_state = (try resolveActiveRulesDirectory(allocator, session_dir, empty_state_root, project_root)).?;
    defer allocator.free(with_explicit_state);
    try std.testing.expectEqualStrings(beside_dir, with_explicit_state);

    const with_null_state = (try resolveActiveRulesDirectory(allocator, session_dir, null, project_root)).?;
    defer allocator.free(with_null_state);
    try std.testing.expectEqualStrings(beside_dir, with_null_state);

    const with_empty_state = (try resolveActiveRulesDirectory(allocator, session_dir, "", project_root)).?;
    defer allocator.free(with_empty_state);
    try std.testing.expectEqualStrings(beside_dir, with_empty_state);
}

test "RunControl and RunGate fail closed when require_state_root is set without state_root" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];

    const project_root = try std.fmt.allocPrint(allocator, "{s}/work", .{base});
    defer allocator.free(project_root);
    const session_dir = try std.fmt.allocPrint(allocator, "{s}/sessions/projects/abcd/0123456789abcdef01234569", .{base});
    defer allocator.free(session_dir);
    try @import("metacodes-base").util.fs.mkdirParents(project_root);
    try @import("metacodes-base").util.fs.mkdirParents(session_dir);

    try std.testing.expectError(
        error.ProjectRulesStateRootUnavailable,
        RunGate.loadWithOptions(allocator, session_dir, project_root, null, null, .{
            .state_root = null,
            .require_state_root = true,
        }),
    );
    try std.testing.expectError(
        error.ProjectRulesStateRootUnavailable,
        RunGate.loadWithOptions(allocator, session_dir, project_root, null, null, .{
            .state_root = "",
            .require_state_root = true,
        }),
    );

    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef01234569").?;
    try std.testing.expectError(
        error.ProjectRulesStateRootUnavailable,
        RunControl.initWithOptions(allocator, session_dir, sid, .{
            .project_root = project_root,
            .abandoned_run = .record_abandoned,
            .state_root = null,
            .require_state_root = true,
        }),
    );

    var report: journal_mod.OpenReport = .{};
    var buf: [512]u8 = undefined;
    const notice = journal_mod.describeRefusal(&buf, error.ProjectRulesStateRootUnavailable, &report);
    try std.testing.expect(notice != null);
    try std.testing.expect(std.mem.indexOf(u8, notice.?, "state root") != null);
}

fn writeTestFile(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    const pfs = @import("platform").fs;
    if (std.fs.path.dirname(path)) |parent| try @import("metacodes-base").util.fs.mkdirParents(parent);
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.TestOpenFailed;
    defer pfs.close(fd);
    if (!pfs.writeAll(fd, bytes)) return error.TestWriteFailed;
}

fn installDeterministicWriteDenyChecker(allocator: std.mem.Allocator, dir: []const u8) !struct { path: []u8, sha256: [64]u8 } {
    const pfs = @import("platform").fs;
    const checker_path = try std.fmt.allocPrint(allocator, "{s}/write-deny-checker.py", .{dir});
    errdefer allocator.free(checker_path);
    const script =
        "#!/usr/bin/env python3\n" ++
        "import json, sys\n" ++
        "req = json.load(sys.stdin)\n" ++
        "def mk(r):\n" ++
        "    op = r['operation']\n" ++
        "    blk = op == 'pre_decision' and r.get('payload', {}).get('pre', {}).get('tool') == 'Write'\n" ++
        "    adm = not blk\n" ++
        "    return {\n" ++
        "        'schema_version': 'metacodes-project-harness-verdict-v3',\n" ++
        "        'checker_version': 'metacodes-project-harness-kernel-v3',\n" ++
        "        'request_id': r['request_id'],\n" ++
        "        'operation': op,\n" ++
        "        'kernel_sha256': r['kernel_sha256'],\n" ++
        "        'candidate_id': r['candidate_id'],\n" ++
        "        'project_sha256': r['project_sha256'],\n" ++
        "        'bundle_sha256': r['bundle_sha256'],\n" ++
        "        'bundle_revision': r['bundle_revision'],\n" ++
        "        'decision': 'admit' if adm else 'block',\n" ++
        "        'admitted': adm,\n" ++
        "        'reason_codes': [] if adm else ['rule_precondition_blocked'],\n" ++
        "        'checks': {'request_valid': True, 'rule_valid': True, 'lifecycle_valid': True, 'decision_valid': True},\n" ++
        "    }\n" ++
        "if req.get('schema_version') == 'metacodes-project-harness-batch-request-v3':\n" ++
        "    out = {'schema_version': 'metacodes-project-harness-batch-verdict-v3', 'checker_version': 'metacodes-project-harness-kernel-v3', 'verdicts': [mk(r) for r in req['requests']]}\n" ++
        "else:\n" ++
        "    out = mk(req)\n" ++
        "sys.stdout.write(json.dumps(out, separators=(',', ':')) + '\\n')\n";
    try writeTestFile(allocator, checker_path, script);
    const checker_z = try allocator.dupeZ(u8, checker_path);
    defer allocator.free(checker_z);
    if (pfs.chmod(checker_z.ptr, 0o700) != 0) return error.TestChmodFailed;
    return .{ .path = checker_path, .sha256 = observation.sha256Hex(script) };
}

fn promoteWriteDenyBundle(
    allocator: std.mem.Allocator,
    evidence_dir: []const u8,
    rules_dir: []const u8,
    project_root: []const u8,
    config: kernel.Config,
) !void {
    const candidate_mod = @import("rule_candidate.zig");
    const build_bundle = @import("rule_build_bundle.zig");
    const evaluation = @import("rule_evaluation.zig");
    const spec_mod = @import("metacodes-guard").core.project_rule_spec;

    try @import("metacodes-base").util.fs.mkdirParents(evidence_dir);
    const project = bundle.projectIdentity(project_root);
    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef01234560").?;
    var journal = try journal_mod.Journal.init(evidence_dir, sid);
    const sink = journal.sink();
    try std.testing.expect(sink.emit(.{ .dispatch_started = .{
        .id = "seed-read",
        .requested_name = "Read",
        .dispatched_name = "Read",
        .origin = .authoritative,
        .agent_depth = 0,
        .input_bytes = 2,
        .input_sha256 = observation.sha256Hex("{}"),
    } }));
    try std.testing.expect(sink.emit(.{ .dispatch_finished = .{
        .id = "seed-read",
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
    try journal.finishRun("end_turn");
    const binding = try journal.runBinding();
    journal.deinit();

    const proposer = [_]u8{'b'} ** 64;
    const candidate = try candidate_mod.persist(evidence_dir, .{
        .project_sha256 = project,
        .proposer_sha256 = proposer,
        .invariant = "Project policy denies Write before dispatch.",
        .rule_spec = .{
            .target = .{ .tool = "Write" },
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        },
        .lean_source = "def spec : RuleSpec := { targetTool := \"Write\", denyTarget := true, maxInputBytes := 8192, maxAgentDepth := 4, authoritativeOnly := true, effectRequirement := .none }; theorem spec_valid : valid spec = true := by rfl",
        .source = .{ .agent_reflection = .{
            .observation = binding,
            .reflector_sha256 = proposer,
            .falsifier = "A Write reaches the dispatcher while this bundle is active.",
        } },
    });

    const source_dir = try std.fmt.allocPrint(allocator, "{s}/build-source", .{evidence_dir});
    defer allocator.free(source_dir);
    try @import("metacodes-base").util.fs.mkdirParents(source_dir);

    var loaded_cand = try candidate_mod.load(allocator, evidence_dir, candidate.candidate_id);
    defer loaded_cand.deinit();
    const spec = try spec_mod.renderCanonical(allocator, loaded_cand.rule_spec);
    defer allocator.free(spec);
    const export_output = try std.fmt.allocPrint(allocator, "{s}\n", .{spec});
    defer allocator.free(export_output);
    const audit = "'CandidateRule.spec_valid' does not depend on any axioms\n";

    const trusted_names = [_][]const u8{ "trusted-lake", "trusted-sdk.lean", "trusted-sdk.olean" };
    const trusted_contents = [_][]const u8{ "lake-binary", "sdk-source", "sdk-olean" };
    var trusted_paths: [3][]u8 = undefined;
    var owned_count: usize = 0;
    defer for (trusted_paths[0..owned_count]) |p| allocator.free(p);
    for (trusted_names, trusted_contents, 0..) |name, bytes, index| {
        trusted_paths[index] = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ evidence_dir, name });
        owned_count += 1;
        try writeTestFile(allocator, trusted_paths[index], bytes);
    }
    const trusted = build_bundle.TrustedFiles{
        .toolchain_path = trusted_paths[0],
        .sdk_source_path = trusted_paths[1],
        .sdk_olean_path = trusted_paths[2],
    };

    const authoritative_path = try std.fmt.allocPrint(allocator, "{s}/{s}{s}.json", .{ evidence_dir, candidate_mod.FILE_PREFIX, candidate.candidate_id[0..] });
    defer allocator.free(authoritative_path);
    const authoritative = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, authoritative_path, allocator, .limited(256 * 1024));
    defer allocator.free(authoritative);

    const artifact_contents = [_][]const u8{ authoritative, spec, "olean-evidence", "", "", export_output, "", audit, "" };
    var artifact_hashes: [build_bundle.ARTIFACT_NAMES.len][64]u8 = undefined;
    var records: [build_bundle.ARTIFACT_NAMES.len]build_bundle.FileRecord = undefined;
    for (build_bundle.ARTIFACT_NAMES, artifact_contents, 0..) |name, bytes, index| {
        const p = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ source_dir, name });
        defer allocator.free(p);
        try writeTestFile(allocator, p, bytes);
        artifact_hashes[index] = observation.sha256Hex(bytes);
        records[index] = .{ .name = name, .bytes = bytes.len, .sha256 = artifact_hashes[index][0..] };
    }

    const spec_sha = observation.sha256Hex(spec);
    const compiled_sha = observation.sha256Hex(artifact_contents[2]);
    const toolchain_sha = observation.sha256Hex(trusted_contents[0]);
    const sdk_sha = observation.sha256Hex(trusted_contents[1]);
    const sdk_olean_sha = observation.sha256Hex(trusted_contents[2]);
    const manifest = build_bundle.Manifest{
        .schema_version = build_bundle.MANIFEST_SCHEMA,
        .candidate_id = candidate.candidate_id[0..],
        .project_sha256 = project[0..],
        .lean_source_sha256 = loaded_cand.lean_source_sha256[0..],
        .rule_spec_sha256 = spec_sha[0..],
        .compiled_artifact_sha256 = compiled_sha[0..],
        .compiled_artifact_bytes = artifact_contents[2].len,
        .toolchain_sha256 = toolchain_sha[0..],
        .toolchain_bytes = trusted_contents[0].len,
        .sdk_sha256 = sdk_sha[0..],
        .sdk_bytes = trusted_contents[1].len,
        .sdk_olean_sha256 = sdk_olean_sha[0..],
        .sdk_olean_bytes = trusted_contents[2].len,
        .axiom_policy = "empty",
        .forbidden_declaration_count = 0,
        .unexpected_axiom_count = 0,
        .network_disabled = true,
        .secrets_absent = true,
        .source_bounded = true,
        .output_bounded = true,
        .isolation_backend = "macos-seatbelt-v1",
        .compile_elapsed_ns = 1,
        .export_elapsed_ns = 1,
        .axiom_elapsed_ns = 1,
        .files = &records,
        .completion_marker = true,
    };
    const manifest_bytes = try std.json.Stringify.valueAlloc(allocator, manifest, .{});
    defer allocator.free(manifest_bytes);
    const manifest_path = try std.fmt.allocPrint(allocator, "{s}/manifest.json", .{source_dir});
    defer allocator.free(manifest_path);
    try writeTestFile(allocator, manifest_path, manifest_bytes);
    const recorded = try build_bundle.verifyAndRecord(allocator, evidence_dir, source_dir, candidate.candidate_id, project, trusted, .{
        .builder_sha256 = .{'c'} ** 64,
        .build_checker_sha256 = .{'1'} ** 64,
        .auditor_sha256 = .{'d'} ** 64,
        .axiom_checker_sha256 = .{'2'} ** 64,
    });

    const replay_cases = [_]evaluation.ReplayCase{
        .{ .case_id = "read-admit", .expected_admit = true, .signal = .{ .pre = .{ .tool = "Read", .input_bytes = 2, .agent_depth = 0, .authoritative = true } } },
        .{ .case_id = "write-deny", .expected_admit = false, .signal = .{ .pre = .{ .tool = "Write", .input_bytes = 2, .agent_depth = 0, .authoritative = true } } },
    };
    const replay = try evaluation.evaluateAndRecordReplay(allocator, evidence_dir, evidence_dir, candidate.candidate_id, project, recorded.axiom_receipt_id, .{'e'} ** 64, config, &replay_cases);
    const shadow_decisions = [_]evaluation.ShadowDecision{.{
        .decision_id = "shadow-read-pre",
        .dispatch_id = "seed-read",
        .observed_admit = true,
        .signal = .{ .pre = .{ .tool = "Read", .input_bytes = 2, .agent_depth = 0, .authoritative = true } },
    }};
    const shadow = try evaluation.evaluateAndRecordShadow(allocator, evidence_dir, evidence_dir, candidate.candidate_id, project, replay.receipt_id, .{'f'} ** 64, config, binding, &shadow_decisions);

    const promoted = try bundle.promote(allocator, .{
        .evidence_dir = evidence_dir,
        .project_rules_dir = rules_dir,
        .candidate_id = candidate.candidate_id,
        .project_sha256 = project,
        .shadow_receipt_id = shadow.receipt_id,
        .promoter_sha256 = .{'7'} ** 64,
        .trusted_build_files = trusted,
        .config = config,
    });
    try std.testing.expectEqual(@as(u64, 1), promoted.revision);
}

test "RunControl and RunGate load real active bundle from separate state_root and block Write" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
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
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{base});
    defer allocator.free(evidence_dir);
    try @import("metacodes-base").util.fs.mkdirParents(project_root);

    const checker = try installDeterministicWriteDenyChecker(allocator, base);
    defer allocator.free(checker.path);
    const checker_z = try allocator.dupeZ(u8, checker.path);
    defer allocator.free(checker_z);
    const sha_z = try allocator.dupeZ(u8, &checker.sha256);
    defer allocator.free(sha_z);

    const ppaths = @import("platform").paths;
    ppaths.setEnv("METACODES_LEAN_KERNEL_PATH", checker_z.ptr);
    ppaths.setEnv("METACODES_LEAN_KERNEL_SHA256", sha_z.ptr);
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_PATH");
    defer ppaths.unsetEnv("METACODES_LEAN_KERNEL_SHA256");

    const hash = try transcript.sessionCwdHash(allocator, project_root);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    defer allocator.free(rules_dir);
    try promoteWriteDenyBundle(allocator, evidence_dir, rules_dir, project_root, .{
        .checker_path = checker.path,
        .expected_sha256 = checker.sha256,
    });

    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef0123456a").?;
    const session_dir = try transcript.sessionDir(allocator, .{ .path = sessions_root }, project_root, sid);
    defer allocator.free(session_dir);
    try @import("metacodes-base").util.fs.mkdirParents(session_dir);

    const control = try RunControl.initWithOptions(allocator, session_dir, sid, .{
        .project_root = project_root,
        .abandoned_run = .record_abandoned,
        .state_root = state_root,
        .require_state_root = true,
    });
    defer control.deinit();

    const gate = control.formalGate() orelse return error.MissingFormalGate;
    const write_pre = gate.pre(.{
        .dispatch_id = "d-write-1",
        .tool = "Write",
        .input_bytes = 32,
        .agent_depth = 0,
        .authoritative = true,
    });
    try std.testing.expect(write_pre == .block);

    const read_signal = protocol.PreSignal{
        .dispatch_id = "d-read-1",
        .tool = "Read",
        .input_bytes = 8,
        .agent_depth = 0,
        .authoritative = true,
    };
    const read_pre = gate.pre(read_signal);
    try std.testing.expect(read_pre == .admit);
    const sink = control.observer();
    try std.testing.expect(sink.emit(.{ .dispatch_started = .{
        .id = "d-read-1",
        .requested_name = "Read",
        .dispatched_name = "Read",
        .origin = .authoritative,
        .agent_depth = 0,
        .input_bytes = 8,
        .input_sha256 = observation.sha256Hex("{}"),
    } }));
    try std.testing.expectEqual(protocol.Result.admit, gate.post(.{
        .pre = read_signal,
        .outcome = .succeeded,
        .effect = null,
        .effect_valid = true,
    }));
    try std.testing.expect(sink.emit(.{ .dispatch_finished = .{
        .id = "d-read-1",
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
    try std.testing.expect(control.operationalObservationId() != null);
}

test "split sessions_root and state_root finds active.json and triggers silent prefetch while missing state_root and absent rules do zero network" {
    const net = @import("platform").net;
    const thread = @import("platform").thread;
    const ppaths = @import("platform").paths;
    const archive_fixture = @import("metacodes-base").util.archive_fixture;
    const base_version = @import("metacodes-base").version;
    const kernel_fixtures = @import("metacodes-guard").formal.kernel_test_fixtures;
    const lean_config = @import("../formal/lean_config.zig");
    const lean_installer = @import("../formal/lean_installer.zig");

    ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
    ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
    ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_TIMEOUT_MS", null) catch {};
    ppaths.setEnvUtf8(lean_config.env_auto_download, null) catch {};
    ppaths.setEnvUtf8(lean_installer.env_primary_base, null) catch {};
    ppaths.setEnvUtf8(lean_installer.env_fallback_base, null) catch {};
    defer {
        ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
        ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
        ppaths.setEnvUtf8("METACODES_LEAN_KERNEL_TIMEOUT_MS", null) catch {};
        ppaths.setEnvUtf8(lean_config.env_auto_download, null) catch {};
        ppaths.setEnvUtf8(lean_installer.env_primary_base, null) catch {};
        ppaths.setEnvUtf8(lean_installer.env_fallback_base, null) catch {};
    }

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ base, "prefix" });
    const state_root = try std.fs.path.join(arena, &.{ base, "state" });
    const sessions_root = try std.fs.path.join(arena, &.{ base, "sessions" });
    const project_root = try std.fs.path.join(arena, &.{ base, "work" });
    try @import("metacodes-base").util.fs.mkdirParents(prefix);
    try @import("metacodes-base").util.fs.mkdirParents(state_root);
    try @import("metacodes-base").util.fs.mkdirParents(project_root);

    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef0123456d").?;
    const session_dir = try transcript.sessionDir(arena, .{ .path = sessions_root }, project_root, sid);
    try @import("metacodes-base").util.fs.mkdirParents(session_dir);

    const binary_data = "activation-split-prefetch";
    var bin_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(binary_data, &bin_digest, .{});
    const bin_sha = std.fmt.bytesToHex(bin_digest, .lower);
    const root_name = try std.fmt.allocPrint(arena, "metacodes-lean-kernel-{s}-test", .{base_version.semver});
    const archive_name = try std.fmt.allocPrint(arena, "{s}.tar.gz", .{root_name});
    const bin_member = try std.fmt.allocPrint(arena, "{s}/libexec/metacodes/{s}", .{ root_name, lean_installer.kernel_binary_name });
    const manifest = try kernel_fixtures.leanKernelManifest(arena, &bin_sha, binary_data.len);
    const receipt = try kernel_fixtures.leanKernelBuildReceipt(arena, manifest, &bin_sha);
    const archive_bytes = try archive_fixture.tarGz(arena, &.{
        .{ .name = try std.fmt.allocPrint(arena, "{s}/", .{root_name}), .kind = .directory },
        .{ .name = try std.fmt.allocPrint(arena, "{s}/libexec/", .{root_name}), .kind = .directory },
        .{ .name = try std.fmt.allocPrint(arena, "{s}/libexec/metacodes/", .{root_name}), .kind = .directory },
        .{ .name = bin_member, .kind = .executable, .data = binary_data },
        .{ .name = try std.fmt.allocPrint(arena, "{s}.provenance.json", .{bin_member}), .data = manifest },
        .{ .name = try std.fmt.allocPrint(arena, "{s}.build-receipt.json", .{bin_member}), .data = receipt },
    });
    var arch_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(archive_bytes, &arch_digest, .{});
    const pin = lean_installer.Pin{
        .version = base_version.semver,
        .binary_sha256 = bin_sha,
        .binary_bytes = binary_data.len,
        .archive = .{
            .name = archive_name,
            .sha256 = std.fmt.bytesToHex(arch_digest, .lower),
            .bytes = archive_bytes.len,
        },
    };

    const Server = struct {
        listener: net.Listener,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        requests: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        bytes: []const u8,
        handle: ?std.Thread = null,
        fn serve(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                const conn = net.acceptConn(self.listener.sock) orelse continue;
                defer net.closeSocket(conn);
                if (self.stop.load(.acquire)) return;
                net.setRecvTimeoutMs(conn, 2000);
                var req_buf: [2048]u8 = undefined;
                if (net.recv(conn, &req_buf) <= 0) continue;
                _ = self.requests.fetchAdd(1, .monotonic);
                var hdr_buf: [256]u8 = undefined;
                const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.bytes.len}) catch return;
                var off: usize = 0;
                while (off < hdr.len) {
                    const n = net.send(conn, hdr[off..]);
                    if (n <= 0) return;
                    off += @intCast(n);
                }
                off = 0;
                while (off < self.bytes.len) {
                    const n = net.send(conn, self.bytes[off..]);
                    if (n <= 0) return;
                    off += @intCast(n);
                }
            }
        }
        fn deinit(self: *@This()) void {
            self.stop.store(true, .release);
            if (net.connectLoopback(self.listener.port)) |s| net.closeSocket(s) else |_| {}
            if (self.handle) |t| t.join();
            net.closeSocket(self.listener.sock);
        }
    };
    var server = Server{ .listener = try net.listenLoopback(0, 16), .bytes = archive_bytes };
    server.handle = try thread.spawn(.waiter, Server.serve, .{&server});
    defer server.deinit();
    const base_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});

    const opts = lean_trigger.EnsureOptions{
        .prefix_dir = prefix,
        .state_root = state_root,
        .pin_override = pin,
        .primary_base_override = base_url,
        .fallback_base_override = base_url,
        .use_env_overrides = false,
        .inject_fallback_path = false,
    };

    var prefetcher = lean_trigger.Prefetcher{};
    defer prefetcher.deinit();

    try std.testing.expect(!prefetchActiveRules(&prefetcher, std.testing.allocator, session_dir, state_root, project_root, true, opts));
    try std.testing.expectEqual(lean_trigger.EnsureResult.not_needed, try ensureActiveRulesLean(std.testing.allocator, std.testing.io, session_dir, state_root, project_root, true, opts));
    try std.testing.expect(!prefetchActiveRules(&prefetcher, std.testing.allocator, session_dir, null, project_root, true, opts));
    try std.testing.expectError(error.ProjectRulesStateRootUnavailable, ensureActiveRulesLean(std.testing.allocator, std.testing.io, session_dir, null, project_root, true, opts));
    try std.testing.expectEqual(@as(u32, 0), server.requests.load(.acquire));

    const cwd_hash = try transcript.sessionCwdHash(arena, project_root);
    const rules_dir = try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ state_root, cwd_hash[0..] });
    try @import("metacodes-base").util.fs.mkdirParents(rules_dir);
    const active_path = try std.fs.path.join(arena, &.{ rules_dir, bundle.ACTIVE_FILE });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = active_path, .data = "{}" });

    try std.testing.expect(prefetchActiveRules(&prefetcher, std.testing.allocator, session_dir, state_root, project_root, true, opts));
    prefetcher.join();
    try std.testing.expect(server.requests.load(.acquire) >= 1);
    const installed = try std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes", lean_installer.kernel_binary_name });
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, installed, .{});
}

const LookupVectorPaths = struct {
    arena: std.mem.Allocator,
    base: []const u8,

    fn expand(self: LookupVectorPaths, raw: []const u8) ![]const u8 {
        if (raw.len == 0 or raw[0] != '@') return raw;
        return std.fmt.allocPrint(self.arena, "{s}{s}", .{ self.base, raw[1..] });
    }

    fn optional(self: LookupVectorPaths, value: std.json.Value) !?[]const u8 {
        return switch (value) {
            .null => null,
            .string => |text| try self.expand(text),
            else => error.InvalidVector,
        };
    }

    fn hashedDir(self: LookupVectorPaths, object: std.json.ObjectMap, leaf: []const u8) ![]const u8 {
        const root = try self.expand(object.get("root").?.string);
        const hash = transcript.hashCwd(try self.expand(object.get("hash_input").?.string));
        return std.fmt.allocPrint(self.arena, "{s}/projects/{s}/{s}", .{ root, hash[0..], leaf });
    }

    fn sessionDir(self: LookupVectorPaths, value: std.json.Value) ![]const u8 {
        const object = value.object;
        if (object.get("exact")) |exact| return self.expand(exact.string);
        return self.hashedDir(object, object.get("sid").?.string);
    }

    fn location(self: LookupVectorPaths, value: std.json.Value, session_dir: []const u8) ![]const u8 {
        const object = value.object;
        if (object.get("beside_session") != null) {
            return std.fmt.allocPrint(self.arena, "{s}/project-rules", .{std.fs.path.dirname(session_dir).?});
        }
        return self.hashedDir(object, "project-rules");
    }
};

fn readLookupVectorFixture(allocator: std.mem.Allocator) ![]u8 {
    const pfs = @import("platform").fs;
    const fd = pfs.openReadShared("tests/fixtures/project_rules_lookup_vectors.json");
    if (fd < 0) return error.FileNotFound;
    defer _ = pfs.close(fd);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..@intCast(n)]);
    }
    return out.toOwnedSlice(allocator);
}

fn writeActivePointerFile(arena: std.mem.Allocator, dir: []const u8) !void {
    const pfs = @import("platform").fs;
    try @import("metacodes-base").util.fs.mkdirParents(dir);
    const active = try std.fmt.allocPrintSentinel(arena, "{s}/active.json", .{dir}, 0);
    const fd = pfs.open(active.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.TestOpenFailed;
    defer pfs.close(fd);
    if (!pfs.writeAll(fd, "{}\n")) return error.TestWriteFailed;
}

test "project_rules_lookup_vectors.json selects the first candidate with active rules" {
    const is_windows = @import("builtin").os.tag == .windows;
    const bytes = try readLookupVectorFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("metacodes-project-rules-lookup-vectors-v1", parsed.value.object.get("schema").?.string);
    const vectors = parsed.value.object.get("vectors").?.array.items;
    try std.testing.expect(vectors.len > 0);

    var ran: usize = 0;
    for (vectors) |vector_value| {
        const vector = vector_value.object;
        const name = vector.get("name").?.string;
        const style = std.meta.stringToEnum(HashStyle, vector.get("hash_style").?.string) orelse return error.InvalidVector;
        if (style == .host and is_windows) continue;

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const base = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const paths = LookupVectorPaths{ .arena = arena_state.allocator(), .base = base };

        const project_root = try paths.expand(vector.get("project_root").?.string);
        const cwd = try paths.expand(vector.get("cwd").?.string);
        if (style == .host) {
            try @import("metacodes-base").util.fs.mkdirParents(project_root);
            try @import("metacodes-base").util.fs.mkdirParents(cwd);
        }
        const session_dir = try paths.sessionDir(vector.get("session_dir").?);
        try @import("metacodes-base").util.fs.mkdirParents(session_dir);
        for (vector.get("active").?.array.items) |active| {
            try writeActivePointerFile(paths.arena, try paths.location(active, session_dir));
        }

        const found = try findActiveRulesDirectoryForStyle(std.testing.allocator, .{
            .session_dir = session_dir,
            .state_root = try paths.optional(vector.get("state_root").?),
            .project_root = project_root,
            .cwd = cwd,
            .legacy_root = try paths.optional(vector.get("legacy_root").?),
        }, style);
        defer if (found) |dir| std.testing.allocator.free(dir);

        const expected_value = vector.get("expected").?;
        if (expected_value == .null) {
            if (found) |dir| {
                std.debug.print("vector {s}: expected no rules, found {s}\n", .{ name, dir });
                return error.TestUnexpectedResult;
            }
        } else {
            const expected = try paths.location(expected_value, session_dir);
            const actual = found orelse {
                std.debug.print("vector {s}: expected {s}, found none\n", .{ name, expected });
                return error.TestUnexpectedResult;
            };
            if (!std.mem.eql(u8, expected, actual)) {
                std.debug.print("vector {s}: expected {s}, found {s}\n", .{ name, expected, actual });
                return error.TestUnexpectedResult;
            }
        }
        ran += 1;
    }
    try std.testing.expect(ran > 0);
}

test "findActiveRulesDirectory fails closed on a candidate it cannot look up" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const pfs = @import("platform").fs;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const project_root = try std.fmt.allocPrint(arena, "{s}/work", .{base});
    const state_root = try std.fmt.allocPrint(arena, "{s}/state", .{base});
    const sessions_root = try std.fmt.allocPrint(arena, "{s}/sessions", .{base});
    try @import("metacodes-base").util.fs.mkdirParents(project_root);
    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef01234617").?;
    const session_dir = try transcript.sessionDir(arena, .{ .path = sessions_root }, project_root, sid);
    try @import("metacodes-base").util.fs.mkdirParents(session_dir);

    const hash = try transcript.sessionCwdHash(arena, project_root);
    const guarded = try std.fmt.allocPrintSentinel(arena, "{s}/projects/{s}", .{ state_root, hash[0..] }, 0);
    const state_rules_dir = try std.fmt.allocPrint(arena, "{s}/project-rules", .{guarded});
    try writeActivePointerFile(arena, state_rules_dir);

    const lookup: RulesLookup = .{
        .session_dir = session_dir,
        .state_root = state_root,
        .project_root = project_root,
        .cwd = project_root,
        .legacy_root = null,
    };
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(guarded.ptr, 0));
    defer _ = pfs.chmod(guarded.ptr, 0o700);
    try std.testing.expect(bundle.hasActive(state_rules_dir));
    const found = (try findActiveRulesDirectory(allocator, lookup)).?;
    defer allocator.free(found);
    try std.testing.expectEqualStrings(state_rules_dir, found);
}

test "findActiveRulesDirectory on Windows finds rules beside the session under the backslash hash of a real directory" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const project_root = try std.fs.path.join(arena, &.{ base, "work" });
    const state_root = try std.fs.path.join(arena, &.{ base, "state" });
    const sessions_root = try std.fs.path.join(arena, &.{ base, "custom-sessions" });
    try @import("metacodes-base").util.fs.mkdirParents(project_root);
    try @import("metacodes-base").util.fs.mkdirParents(state_root);
    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef01234618").?;
    const session_dir = try transcript.sessionDir(arena, .{ .path = sessions_root }, project_root, sid);
    try @import("metacodes-base").util.fs.mkdirParents(session_dir);

    const canonical = try transcript.canonicalSessionCwd(arena, project_root);
    const backslash = try arena.dupe(u8, canonical);
    for (backslash) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }
    const backslash_hash = transcript.hashCwd(backslash);
    try std.testing.expect(!std.mem.eql(u8, &backslash_hash, &transcript.hashCwd(canonical)));
    const rules_dir = try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ sessions_root, backslash_hash[0..] });
    try writeActivePointerFile(arena, rules_dir);

    const found = (try findActiveRulesDirectory(allocator, .{
        .session_dir = session_dir,
        .state_root = state_root,
        .project_root = project_root,
        .cwd = project_root,
        .legacy_root = null,
    })).?;
    defer allocator.free(found);
    try std.testing.expectEqualStrings(rules_dir, found);
}
