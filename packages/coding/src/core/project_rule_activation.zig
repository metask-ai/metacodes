//! Per-Run production loader for an optional active project rule bundle.
//! Missing `active.json` preserves legacy behavior. Once an active pointer is
//! present, missing/invalid kernel configuration or any artifact drift fails
//! before the provider request and before tool side effects.

const std = @import("std");
const bundle = @import("project_rule_bundle.zig");
const rules_layout = @import("metacodes-base").util.project_rules_layout;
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
const log = @import("metacodes-base").util.log;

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

    pub const LoadOptions = struct {
        state_root: ?[]const u8 = null,
        require_state_root: bool = false,
        cwd: ?[]const u8 = null,
        legacy_root: ?[]const u8 = null,
    };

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
        var found = try lookupActiveRules(allocator, .{
            .session_dir = session_dir,
            .state_root = options.state_root,
            .project_root = project_root,
            .cwd = options.cwd orelse project_root,
            .legacy_root = options.legacy_root,
        });
        var rules = switch (found) {
            .none => return null,
            .unavailable => |path| {
                log.warn("project-rules", lookup_unavailable_format, .{path});
                found.deinit(allocator);
                return error.ProjectRulesLookupUnavailable;
            },
            .found => |value| value,
        };
        errdefer rules.deinit(allocator);
        if (rules.shadowed) |other| switch (rules.shadow_kind) {
            .different => log.warn("project-rules", shadowed_rules_format, .{ rules.directory, other }),
            .unavailable => log.warn("project-rules", shadowed_unavailable_format, .{ rules.directory, other }),
        };
        if (observation_sink == null) return error.ProjectObservationSinkMissing;
        const config = switch (kernel.loadConfig()) {
            .configured => |value| value,
            .missing => return error.ProjectKernelConfigurationMissing,
            .invalid => return error.ProjectKernelConfigurationInvalid,
        };
        const project = bundle.projectIdentity(rules.identity_root);
        var active = (try bundle.loadVerifiedActive(
            allocator,
            rules.directory,
            project,
            config,
            abort,
        )) orelse return error.ActivePointerDisappeared;
        errdefer active.deinit();
        const self = try allocator.create(RunGate);
        self.* = .{
            .allocator = allocator,
            .directory = rules.directory,
            .active = active,
            .runtime = undefined,
        };
        allocator.free(rules.identity_root);
        if (rules.shadowed) |other| allocator.free(other);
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

pub const shadowed_rules_format = "note: enforcing the project rules at {s}; the different active project rules at {s} are not enforced";
pub const shadowed_unavailable_format = "note: enforcing the project rules at {s}; {s} could not be checked for other active project rules";

pub fn shadowNotice(allocator: std.mem.Allocator, rules: ActiveRules) !?[]u8 {
    const other = rules.shadowed orelse return null;
    return switch (rules.shadow_kind) {
        .different => try std.fmt.allocPrint(allocator, shadowed_rules_format, .{ rules.directory, other }),
        .unavailable => try std.fmt.allocPrint(allocator, shadowed_unavailable_format, .{ rules.directory, other }),
    };
}
pub const lookup_unavailable_format = "error: ProjectRulesLookupUnavailable: cannot check {s} for active project rules";
pub const isolated_run_refused_format = "error: ProjectRulesUnsupportedForIsolatedRun: the project rules at {s} are active, and a fork Skill runs outside their gate";
pub const teamwork_refused_format = "error: ProjectRulesUnsupportedForTeamwork: the project rules at {s} are active, and Teamwork seats run outside their gate";

pub fn prefetchActiveRules(
    prefetcher: *lean_trigger.Prefetcher,
    allocator: std.mem.Allocator,
    lookup: RulesLookup,
    require_state_root: bool,
    lean_opts: lean_trigger.EnsureOptions,
) bool {
    if (require_state_root and nonEmptyRoot(lookup.state_root) == null) return false;
    var found = lookupActiveRules(allocator, lookup) catch return false;
    defer found.deinit(allocator);
    const rules = switch (found) {
        .found => |value| value,
        .none, .unavailable => return false,
    };
    var opts = lean_opts;
    if (opts.state_root.len == 0) {
        if (nonEmptyRoot(lookup.state_root)) |sr| opts.state_root = sr;
    }
    return prefetcher.startForResolvedRules(rules.directory, opts);
}

pub fn ensureActiveRulesLean(
    allocator: std.mem.Allocator,
    io: std.Io,
    lookup: RulesLookup,
    require_state_root: bool,
    lean_opts: lean_trigger.EnsureOptions,
) (error{ ProjectRulesStateRootUnavailable, ProjectRulesLookupUnavailable, InvalidSessionDirectory } || lean_trigger.Error)!lean_trigger.EnsureResult {
    if (require_state_root and nonEmptyRoot(lookup.state_root) == null) return error.ProjectRulesStateRootUnavailable;
    var found = try lookupActiveRules(allocator, lookup);
    defer found.deinit(allocator);
    const rules = switch (found) {
        .none => return .not_needed,
        .unavailable => return error.ProjectRulesLookupUnavailable,
        .found => |value| value,
    };
    var opts = lean_opts;
    if (opts.state_root.len == 0) {
        if (nonEmptyRoot(lookup.state_root)) |sr| opts.state_root = sr;
    }
    return lean_trigger.ensureForResolvedRules(allocator, io, rules.directory, opts);
}

pub fn anyActiveRules(io: std.Io, allocator: std.mem.Allocator, state_root: []const u8, sessions_root: ?[]const u8, legacy_root: ?[]const u8) error{OutOfMemory}!bool {
    for ([_]?[]const u8{ state_root, sessions_root, legacy_root }) |candidate| {
        const root = nonEmptyRoot(candidate) orelse continue;
        if (try anyProjectHasActiveRules(io, allocator, root)) return true;
    }
    return false;
}

fn anyProjectHasActiveRules(io: std.Io, allocator: std.mem.Allocator, root: []const u8) error{OutOfMemory}!bool {
    const projects = try rules_layout.projectsOf(allocator, root);
    defer allocator.free(projects);
    var dir = std.Io.Dir.cwd().openDir(io, projects, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const rules_dir = try rules_layout.inProjects(allocator, projects, entry.name);
        defer allocator.free(rules_dir);
        if (probeActive(rules_dir) != .absent) return true;
    }
    return false;
}

test "anyActiveRules finds the active rules that need the Lean kernel wherever the rules lookup looks: the state root, beside a custom sessions root, the legacy root and the 0.18.2 layout" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const project = try std.fmt.allocPrint(arena, "{s}/work", .{base});
    const state_root = try std.fmt.allocPrint(arena, "{s}/state", .{base});
    const sessions_root = try std.fmt.allocPrint(arena, "{s}/custom-sessions", .{base});
    const legacy_root = try std.fmt.allocPrint(arena, "{s}/home/.metacodes", .{base});
    try @import("metacodes-base").util.fs.mkdirParents(project);
    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef01234567").?;
    const session_dir = try transcript.sessionDir(arena, .{ .path = sessions_root }, project, sid);
    const legacy_session_dir = try transcript.sessionDir(arena, .{ .path = legacy_root }, project, sid);

    const Case = struct { lookup: RulesLookup, state: []const u8, sessions: ?[]const u8, legacy: ?[]const u8 };
    const cases = [_]Case{
        .{ .lookup = .{ .session_dir = session_dir, .state_root = state_root, .project_root = project, .cwd = project, .legacy_root = legacy_root }, .state = state_root, .sessions = sessions_root, .legacy = legacy_root },
        .{ .lookup = .{ .session_dir = "", .state_root = state_root, .project_root = project, .cwd = project, .legacy_root = legacy_root, .sessions_root = sessions_root }, .state = state_root, .sessions = sessions_root, .legacy = legacy_root },
        .{ .lookup = .{ .session_dir = legacy_session_dir, .state_root = legacy_root, .project_root = project, .cwd = project, .legacy_root = null }, .state = "", .sessions = null, .legacy = legacy_root },
    };
    var saw_state = false;
    var saw_sessions = false;
    var saw_legacy = false;
    for (cases) |case| {
        const plan = try rulesPlan(arena, case.lookup, .host);
        for (plan.candidates) |candidate| {
            try std.testing.expect(!try anyActiveRules(std.testing.io, allocator, case.state, case.sessions, case.legacy));
            try @import("metacodes-base").util.fs.mkdirParents(candidate.directory);
            const active = try std.fmt.allocPrint(arena, "{s}/{s}", .{ candidate.directory, bundle.ACTIVE_FILE });
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = active, .data = "{}" });
            var found = try lookupActiveRules(allocator, case.lookup);
            defer found.deinit(allocator);
            try std.testing.expect(found == .found);
            try std.testing.expect(try anyActiveRules(std.testing.io, allocator, case.state, case.sessions, case.legacy));
            try std.Io.Dir.cwd().deleteFile(std.testing.io, active);
            saw_state = saw_state or std.mem.startsWith(u8, candidate.directory, state_root);
            saw_sessions = saw_sessions or std.mem.startsWith(u8, candidate.directory, sessions_root);
            saw_legacy = saw_legacy or std.mem.startsWith(u8, candidate.directory, legacy_root);
        }
    }
    try std.testing.expect(saw_state and saw_sessions and saw_legacy);
    try std.testing.expect(!try anyActiveRules(std.testing.io, allocator, "", null, null));
}

pub const RulesLookup = struct {
    session_dir: []const u8,
    state_root: ?[]const u8,
    project_root: []const u8,
    cwd: []const u8,
    legacy_root: ?[]const u8,
    sessions_root: ?[]const u8 = null,
};

pub const HashStyle = enum { host, posix, windows };

pub const ShadowKind = enum { different, unavailable };

pub const ActiveRules = struct {
    directory: []u8,
    identity_root: []u8,
    shadowed: ?[]u8,
    shadow_kind: ShadowKind = .different,

    pub fn deinit(self: *ActiveRules, allocator: std.mem.Allocator) void {
        allocator.free(self.directory);
        allocator.free(self.identity_root);
        if (self.shadowed) |other| allocator.free(other);
        self.* = undefined;
    }
};

pub const RulesLookupResult = union(enum) {
    none,
    found: ActiveRules,
    unavailable: []u8,

    pub fn deinit(self: *RulesLookupResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .none => {},
            .found => |*rules| rules.deinit(allocator),
            .unavailable => |path| allocator.free(path),
        }
        self.* = .none;
    }
};

pub const RulesCandidate = struct {
    directory: []const u8,
    root_index: ?usize,
};

pub const RulesPlan = struct {
    roots: []const []const u8,
    candidates: []const RulesCandidate,
};

pub fn lookupActiveRules(allocator: std.mem.Allocator, lookup: RulesLookup) !RulesLookupResult {
    return lookupActiveRulesForStyle(allocator, lookup, .host);
}

pub fn lookupActiveRulesForStyle(allocator: std.mem.Allocator, lookup: RulesLookup, style: HashStyle) !RulesLookupResult {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const repo_root = switch (try probeRepoRoot(arena, lookup, style)) {
        .unknown => |path| switch (try anyActiveRulesForLookup(allocator, lookup)) {
            .absent => return .none,
            .present, .unknown => return .{ .unavailable = try allocator.dupe(u8, path) },
        },
        .found => |root| root,
        .none => null,
    };
    const plan = try planFor(arena, lookup, style, repo_root);
    var first: ?RulesCandidate = null;
    var shadowed: ?[]const u8 = null;
    var shadow_kind: ShadowKind = .different;
    for (plan.candidates) |candidate| {
        switch (probeActive(candidate.directory)) {
            .absent => continue,
            .unknown => {
                if (first == null) return .{ .unavailable = try allocator.dupe(u8, candidate.directory) };
                shadowed = candidate.directory;
                shadow_kind = .unavailable;
                break;
            },
            .present => {
                const hit = first orelse {
                    first = candidate;
                    continue;
                };
                if (!bundle.sameActivePointer(arena, hit.directory, candidate.directory)) {
                    shadowed = candidate.directory;
                    break;
                }
            },
        }
    }
    const hit = first orelse return .none;
    const directory = try allocator.dupe(u8, hit.directory);
    errdefer allocator.free(directory);
    const identity_root = try allocator.dupe(u8, identityRootFor(arena, plan.roots, hit));
    errdefer allocator.free(identity_root);
    const shadowed_owned: ?[]u8 = if (shadowed) |other| try allocator.dupe(u8, other) else null;
    return .{ .found = .{ .directory = directory, .identity_root = identity_root, .shadowed = shadowed_owned, .shadow_kind = shadow_kind } };
}

fn anyActiveRulesForLookup(allocator: std.mem.Allocator, lookup: RulesLookup) error{OutOfMemory}!Probe {
    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    const io = io_runtime.io();
    if (nonEmptyRoot(lookup.state_root)) |state_root| {
        switch (try probeProjectsForActiveRules(io, allocator, state_root)) {
            .absent => {},
            .present => return .present,
            .unknown => return .unknown,
        }
    }
    if (lookup.session_dir.len > 0) {
        const session_parent = std.fs.path.dirname(lookup.session_dir) orelse return .unknown;
        const beside_dir = try rules_layout.beside(allocator, session_parent);
        defer allocator.free(beside_dir);
        switch (probeActive(beside_dir)) {
            .absent => {},
            .present => return .present,
            .unknown => return .unknown,
        }
        if (isCwdHash(std.fs.path.basename(session_parent))) {
            if (std.fs.path.dirname(session_parent)) |projects_dir| {
                switch (try probeProjectsDirForActiveRules(io, allocator, projects_dir)) {
                    .absent => {},
                    .present => return .present,
                    .unknown => return .unknown,
                }
            }
        }
    } else if (nonEmptyRoot(lookup.sessions_root)) |sessions_root| {
        switch (try probeProjectsForActiveRules(io, allocator, sessions_root)) {
            .absent => {},
            .present => return .present,
            .unknown => return .unknown,
        }
    }
    if (nonEmptyRoot(lookup.legacy_root)) |legacy_root| {
        switch (try probeProjectsForActiveRules(io, allocator, legacy_root)) {
            .absent => {},
            .present => return .present,
            .unknown => return .unknown,
        }
    }
    return .absent;
}

fn probeProjectsForActiveRules(io: std.Io, allocator: std.mem.Allocator, root: []const u8) error{OutOfMemory}!Probe {
    const projects = try rules_layout.projectsOf(allocator, root);
    defer allocator.free(projects);
    return probeProjectsDirForActiveRules(io, allocator, projects);
}

fn probeProjectsDirForActiveRules(io: std.Io, allocator: std.mem.Allocator, projects: []const u8) error{OutOfMemory}!Probe {
    var dir = std.Io.Dir.cwd().openDir(io, projects, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return probePathAncestry(projects),
        else => return .unknown,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (true) {
        const entry = (it.next(io) catch return .unknown) orelse break;
        if (entry.kind != .directory and entry.kind != .sym_link and entry.kind != .unknown) continue;
        const rules_dir = try rules_layout.inProjects(allocator, projects, entry.name);
        defer allocator.free(rules_dir);
        switch (probeActive(rules_dir)) {
            .absent => continue,
            .present => return .present,
            .unknown => return .unknown,
        }
    }
    return .absent;
}

const Probe = enum { absent, present, unknown };

fn isAncestryRoot(prefix: []const u8, windows_style: bool) bool {
    if (windows_style) return prefix.len <= windowsVolumeLen(prefix);
    return std.mem.eql(u8, prefix, "/");
}

fn probePathAncestry(path: []const u8) Probe {
    const pfs = @import("platform").fs;
    const windows_style = @import("builtin").os.tag == .windows;
    if (path.len == 0) return .absent;
    var current: ?[]const u8 = trimRepoDir(path, windows_style);
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    var resolved_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    while (current) |prefix| : (current = parentRepoDir(prefix, windows_style)) {
        if (isAncestryRoot(prefix, windows_style)) break;
        const prefix_z = std.fmt.bufPrintZ(&buf, "{s}", .{prefix}) catch return .unknown;
        if (pfs.isSymlink(prefix_z.ptr)) {
            if (pfs.finalPathAnyVolume(prefix_z.ptr, &resolved_buf) == null) return .unknown;
            continue;
        }
        switch (pfs.presence(prefix_z.ptr)) {
            .present, .absent => {},
            .unknown => return .unknown,
        }
    }
    return .absent;
}

fn probeActive(directory: []const u8) Probe {
    const pfs = @import("platform").fs;
    var path_buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}\x00", .{ directory, bundle.ACTIVE_FILE }) catch return .unknown;
    const path_z: [*:0]const u8 = @ptrCast(path.ptr);
    if (pfs.isSymlink(path_z)) return .present;
    return switch (pfs.presence(path_z)) {
        .present => .present,
        .absent => probePathAncestry(directory),
        .unknown => .unknown,
    };
}

fn identityRootFor(arena: std.mem.Allocator, roots: []const []const u8, hit: RulesCandidate) []const u8 {
    if (bundle.activeProjectSha256(arena, hit.directory)) |recorded| {
        for (roots) |root| {
            if (std.mem.eql(u8, &bundle.projectIdentity(root), &recorded)) return root;
        }
    }
    if (hit.root_index) |index| return roots[index];
    return if (roots.len > 0) roots[0] else "";
}

const RepoRootProbe = union(enum) { found: []const u8, none, unknown: []const u8 };

fn probeRepoRoot(arena: std.mem.Allocator, lookup: RulesLookup, style: HashStyle) !RepoRootProbe {
    if (style != .host) return .none;
    const start = if (lookup.cwd.len > 0) lookup.cwd else lookup.project_root;
    if (start.len == 0) return .none;
    const windows_style = @import("builtin").os.tag == .windows;
    var dir = trimRepoDir(start, windows_style);
    while (true) {
        const git = try repoMarkerPath(arena, dir, windows_style);
        switch (@import("platform").fs.presence(git.ptr)) {
            .present => return .{ .found = dir },
            .unknown => return .{ .unknown = git },
            .absent => {},
        }
        dir = parentRepoDir(dir, windows_style) orelse return .none;
    }
}

fn isRepoSep(ch: u8, windows_style: bool) bool {
    return ch == '/' or (windows_style and ch == '\\');
}

fn windowsVolumeLen(path: []const u8) usize {
    var index: usize = 0;
    if (path.len >= 4 and isRepoSep(path[0], true) and isRepoSep(path[1], true) and (path[2] == '?' or path[2] == '.') and isRepoSep(path[3], true)) {
        index = 4;
        if (path.len >= index + 4 and std.ascii.eqlIgnoreCase(path[index .. index + 3], "UNC") and isRepoSep(path[index + 3], true))
            return skipWindowsComponents(path, index + 4, 2);
        if (path.len >= index + 7 and std.ascii.eqlIgnoreCase(path[index .. index + 7], "Volume{"))
            return skipWindowsComponents(path, index, 1);
    } else if (path.len >= 2 and isRepoSep(path[0], true) and isRepoSep(path[1], true)) {
        return skipWindowsComponents(path, 2, 2);
    }
    if (path.len >= index + 2 and std.ascii.isAlphabetic(path[index]) and path[index + 1] == ':') return index + 2;
    return index;
}

fn skipWindowsComponents(path: []const u8, start: usize, count: usize) usize {
    var index = start;
    var left = count;
    while (left > 0) : (left -= 1) {
        while (index < path.len and !isRepoSep(path[index], true)) index += 1;
        if (left > 1 and index < path.len) index += 1;
    }
    return index;
}

fn trimRepoDir(dir: []const u8, windows_style: bool) []const u8 {
    const floor: usize = if (windows_style) @max(windowsVolumeLen(dir), 1) else 1;
    var end = dir.len;
    while (end > floor and isRepoSep(dir[end - 1], windows_style)) end -= 1;
    return dir[0..end];
}

fn repoMarkerPath(arena: std.mem.Allocator, dir: []const u8, windows_style: bool) ![:0]u8 {
    const ends_with_sep = dir.len > 0 and isRepoSep(dir[dir.len - 1], windows_style);
    const sep: []const u8 = if (ends_with_sep) "" else if (windows_style) "\\" else "/";
    return std.fmt.allocPrintSentinel(arena, "{s}{s}.git", .{ dir, sep }, 0);
}

fn parentRepoDir(dir: []const u8, windows_style: bool) ?[]const u8 {
    if (windows_style) {
        const volume = windowsVolumeLen(dir);
        if (dir.len <= volume) return null;
        const parent = std.fs.path.dirnameWindows(dir) orelse return null;
        if (parent.len < volume or parent.len >= dir.len) return null;
        return trimRepoDir(parent, true);
    }
    const parent = std.fs.path.dirnamePosix(dir) orelse return null;
    return if (parent.len < dir.len) parent else null;
}

pub fn rulesPlan(arena: std.mem.Allocator, lookup: RulesLookup, style: HashStyle) !RulesPlan {
    return switch (try probeRepoRoot(arena, lookup, style)) {
        .unknown => error.ProjectRulesLookupUnavailable,
        .found => |root| planFor(arena, lookup, style, root),
        .none => planFor(arena, lookup, style, null),
    };
}

fn planFor(arena: std.mem.Allocator, lookup: RulesLookup, style: HashStyle, repo_root: ?[]const u8) !RulesPlan {
    const session_parent: ?[]const u8 = if (lookup.session_dir.len == 0)
        null
    else
        std.fs.path.dirname(lookup.session_dir) orelse return error.InvalidSessionDirectory;
    var roots: std.ArrayList([]const u8) = .empty;
    if (repo_root) |root| try appendUniqueRoot(arena, &roots, root);
    try appendUniqueRoot(arena, &roots, lookup.project_root);
    try appendUniqueRoot(arena, &roots, lookup.cwd);

    const TaggedHash = struct { hash: [16]u8, root_index: usize };
    var hashes: std.ArrayList(TaggedHash) = .empty;
    const per_root = try arena.alloc(transcript.CwdHashes, roots.items.len);
    for (roots.items, 0..) |root, index| {
        per_root[index] = switch (style) {
            .host => try transcript.sessionCwdHashes(arena, root),
            .posix => try transcript.sessionCwdHashesForStyle(arena, root, null, false),
            .windows => try transcript.sessionCwdHashesForStyle(arena, root, null, true),
        };
    }
    for (per_root, 0..) |entry, index| {
        if (!containsHash(hashes.items, entry.canonical)) try hashes.append(arena, .{ .hash = entry.canonical, .root_index = index });
    }
    for (per_root, 0..) |*entry, index| {
        for (entry.legacySlice()) |legacy_hash| {
            if (!containsHash(hashes.items, legacy_hash)) try hashes.append(arena, .{ .hash = legacy_hash, .root_index = index });
        }
    }

    var candidates: std.ArrayList(RulesCandidate) = .empty;
    if (nonEmptyRoot(lookup.state_root)) |state_root| {
        for (hashes.items) |tagged| {
            try appendUniqueCandidate(arena, &candidates, .{ .directory = try rules_layout.underRoot(arena, state_root, tagged.hash[0..]), .root_index = tagged.root_index });
        }
    }
    const session_hash = if (session_parent) |parent| std.fs.path.basename(parent) else "";
    const session_hash_is_cwd_hash = isCwdHash(session_hash);
    if (session_parent) |parent| {
        try appendUniqueCandidate(arena, &candidates, .{ .directory = try rules_layout.beside(arena, parent), .root_index = null });
    }
    const sessions_projects: ?[]const u8 = if (session_parent) |parent|
        (if (session_hash_is_cwd_hash) std.fs.path.dirname(parent) else null)
    else if (nonEmptyRoot(lookup.sessions_root)) |sessions_root|
        try rules_layout.projectsOf(arena, sessions_root)
    else
        null;
    if (sessions_projects) |projects_dir| {
        for (hashes.items) |tagged| {
            try appendUniqueCandidate(arena, &candidates, .{ .directory = try rules_layout.inProjects(arena, projects_dir, tagged.hash[0..]), .root_index = tagged.root_index });
        }
    }
    if (nonEmptyRoot(lookup.legacy_root)) |legacy_root| {
        if (session_hash_is_cwd_hash) {
            try appendUniqueCandidate(arena, &candidates, .{ .directory = try rules_layout.underRoot(arena, legacy_root, session_hash), .root_index = null });
        }
        for (hashes.items) |tagged| {
            try appendUniqueCandidate(arena, &candidates, .{ .directory = try rules_layout.underRoot(arena, legacy_root, tagged.hash[0..]), .root_index = tagged.root_index });
        }
    }
    return .{ .roots = try roots.toOwnedSlice(arena), .candidates = try candidates.toOwnedSlice(arena) };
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

fn containsHash(hashes: anytype, hash: [16]u8) bool {
    for (hashes) |existing| if (std.mem.eql(u8, &existing.hash, &hash)) return true;
    return false;
}

fn appendUniqueRoot(arena: std.mem.Allocator, roots: *std.ArrayList([]const u8), root: []const u8) !void {
    if (root.len == 0) return;
    for (roots.items) |existing| if (std.mem.eql(u8, existing, root)) return;
    try roots.append(arena, root);
}

fn appendUniqueCandidate(arena: std.mem.Allocator, candidates: *std.ArrayList(RulesCandidate), candidate: RulesCandidate) !void {
    for (candidates.items) |existing| if (std.mem.eql(u8, existing.directory, candidate.directory)) return;
    try candidates.append(arena, candidate);
}

fn testLookup(session_dir: []const u8, state_root: ?[]const u8, project_root: []const u8) RulesLookup {
    return .{ .session_dir = session_dir, .state_root = state_root, .project_root = project_root, .cwd = project_root, .legacy_root = null };
}

fn testResolveDir(allocator: std.mem.Allocator, session_dir: []const u8, state_root: ?[]const u8, project_root: []const u8) !?[]u8 {
    var found = try lookupActiveRules(allocator, testLookup(session_dir, state_root, project_root));
    switch (found) {
        .none => return null,
        .unavailable => {
            found.deinit(allocator);
            return error.ProjectRulesLookupUnavailable;
        },
        .found => |rules| {
            allocator.free(rules.identity_root);
            if (rules.shadowed) |other| allocator.free(other);
            return rules.directory;
        },
    }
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

    const none_without_state = try testResolveDir(allocator, session_dir, null, project_root);
    try std.testing.expect(none_without_state == null);

    const found = (try testResolveDir(allocator, session_dir, state_root, project_root)).?;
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
    const loaded = try RunGate.loadWithOptions(std.testing.allocator, session, root_buffer[0..root_len], null, null, .{});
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
    const control = try RunControl.initWithOptions(std.testing.allocator, session_dir, session, .{ .project_root = root, .abandoned_run = .record_abandoned });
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

    const chosen = (try testResolveDir(allocator, session_dir, state_root, project_root)).?;
    defer allocator.free(chosen);
    try std.testing.expectEqualStrings(state_rules_dir, chosen);

    const fallback = (try testResolveDir(allocator, session_dir, null, project_root)).?;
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

    const with_explicit_state = (try testResolveDir(allocator, session_dir, empty_state_root, project_root)).?;
    defer allocator.free(with_explicit_state);
    try std.testing.expectEqualStrings(beside_dir, with_explicit_state);

    const with_null_state = (try testResolveDir(allocator, session_dir, null, project_root)).?;
    defer allocator.free(with_null_state);
    try std.testing.expectEqualStrings(beside_dir, with_null_state);

    const with_empty_state = (try testResolveDir(allocator, session_dir, "", project_root)).?;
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

const STAND_IN_KERNEL_TIMEOUT_MS: u64 = 30_000;

const StandInKernelTimeoutEnv = struct {
    const name = "METACODES_LEAN_KERNEL_TIMEOUT_MS";
    saved: ?[:0]u8,

    fn set() !StandInKernelTimeoutEnv {
        const ppaths = @import("platform").paths;
        const saved = try ppaths.envOwnedZ(std.testing.allocator, name);
        errdefer if (saved) |value| std.testing.allocator.free(value);
        try ppaths.setEnvUtf8(name, std.fmt.comptimePrint("{d}", .{STAND_IN_KERNEL_TIMEOUT_MS}));
        return .{ .saved = saved };
    }

    fn restore(self: StandInKernelTimeoutEnv) void {
        @import("platform").paths.setEnvUtf8(name, self.saved) catch {};
        if (self.saved) |value| std.testing.allocator.free(value);
    }
};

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
    const kernel_timeout = try StandInKernelTimeoutEnv.set();
    defer kernel_timeout.restore();

    const hash = try transcript.sessionCwdHash(allocator, project_root);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    defer allocator.free(rules_dir);
    try promoteWriteDenyBundle(allocator, evidence_dir, rules_dir, project_root, .{
        .checker_path = checker.path,
        .expected_sha256 = checker.sha256,
        .timeout_ms = STAND_IN_KERNEL_TIMEOUT_MS,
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

    try std.testing.expect(!prefetchActiveRules(&prefetcher, std.testing.allocator, testLookup(session_dir, state_root, project_root), true, opts));
    try std.testing.expectEqual(lean_trigger.EnsureResult.not_needed, try ensureActiveRulesLean(std.testing.allocator, std.testing.io, testLookup(session_dir, state_root, project_root), true, opts));
    try std.testing.expect(!prefetchActiveRules(&prefetcher, std.testing.allocator, testLookup(session_dir, null, project_root), true, opts));
    try std.testing.expectError(error.ProjectRulesStateRootUnavailable, ensureActiveRulesLean(std.testing.allocator, std.testing.io, testLookup(session_dir, null, project_root), true, opts));
    try std.testing.expectEqual(@as(u32, 0), server.requests.load(.acquire));

    const cwd_hash = try transcript.sessionCwdHash(arena, project_root);
    const rules_dir = try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ state_root, cwd_hash[0..] });
    try @import("metacodes-base").util.fs.mkdirParents(rules_dir);
    const active_path = try std.fs.path.join(arena, &.{ rules_dir, bundle.ACTIVE_FILE });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = active_path, .data = "{}" });

    try std.testing.expect(prefetchActiveRules(&prefetcher, std.testing.allocator, testLookup(session_dir, state_root, project_root), true, opts));
    prefetcher.join();
    try std.testing.expect(server.requests.load(.acquire) >= 1);
    const installed = try std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes", lean_installer.kernel_binary_name });
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, installed, .{});
}

const LookupVectorPaths = struct {
    arena: std.mem.Allocator,
    base: []const u8,
    style: HashStyle,

    fn expand(self: LookupVectorPaths, raw: []const u8) ![]const u8 {
        if (raw.len == 0 or raw[0] != '@') return raw;
        const joined = try std.fmt.allocPrint(self.arena, "{s}{s}", .{ self.base, raw[1..] });
        if (std.fs.path.sep != '/') {
            for (joined[self.base.len..]) |*ch| {
                if (ch.* == '/') ch.* = std.fs.path.sep;
            }
        }
        return joined;
    }

    fn optional(self: LookupVectorPaths, value: std.json.Value) !?[]const u8 {
        return switch (value) {
            .null => null,
            .string => |text| try self.expand(text),
            else => error.InvalidVector,
        };
    }

    fn hashOf(self: LookupVectorPaths, object: std.json.ObjectMap) ![16]u8 {
        if (object.get("raw_hash_input")) |raw| return transcript.hashCwd(try self.expand(raw.string));
        const input = try self.expand(object.get("hash_input").?.string);
        if (self.style != .host) return transcript.hashCwd(input);
        const canonical = transcript.canonicalSessionCwd(self.arena, input) catch return transcript.hashCwd(input);
        return transcript.hashCwd(canonical);
    }

    fn hashedDir(self: LookupVectorPaths, object: std.json.ObjectMap, leaf: []const u8) ![]const u8 {
        const root = try self.expand(object.get("root").?.string);
        const hash = try self.hashOf(object);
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

fn writeFileUnderForTest(arena: std.mem.Allocator, dir: []const u8, name: []const u8, bytes: []const u8) !void {
    const pfs = @import("platform").fs;
    try @import("metacodes-base").util.fs.mkdirParents(dir);
    const path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, name }, 0);
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.TestOpenFailed;
    defer pfs.close(fd);
    if (!pfs.writeAll(fd, bytes)) return error.TestWriteFailed;
}

fn writeActivePointerFile(arena: std.mem.Allocator, dir: []const u8) !void {
    try writeFileUnderForTest(arena, dir, bundle.ACTIVE_FILE, "{}\n");
}

fn writeActivePointerForIdentity(arena: std.mem.Allocator, dir: []const u8, identity_root: []const u8) !void {
    const identity = bundle.projectIdentity(identity_root);
    const bytes = try std.fmt.allocPrint(arena, "{{\"body\":{{\"project_sha256\":\"{s}\"}}}}\n", .{identity[0..]});
    try writeFileUnderForTest(arena, dir, bundle.ACTIVE_FILE, bytes);
}

test "project_rules_lookup_vectors.json selects the first candidate with active rules and its identity root" {
    const is_windows = @import("builtin").os.tag == .windows;
    const bytes = try readLookupVectorFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("metacodes-project-rules-lookup-vectors-v1", parsed.value.object.get("schema").?.string);
    const vectors = parsed.value.object.get("vectors").?.array.items;

    var expected_runs: usize = 0;
    for (vectors) |vector_value| {
        const posix_only = if (vector_value.object.get("posix_only")) |flag| flag.bool else false;
        if (!(posix_only and is_windows)) expected_runs += 1;
    }
    try std.testing.expect(expected_runs > 0);

    var ran: usize = 0;
    for (vectors) |vector_value| {
        const vector = vector_value.object;
        const name = vector.get("name").?.string;
        const posix_only = if (vector.get("posix_only")) |flag| flag.bool else false;
        if (posix_only and is_windows) continue;
        const style = std.meta.stringToEnum(HashStyle, vector.get("hash_style").?.string) orelse return error.InvalidVector;

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const base = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const paths = LookupVectorPaths{ .arena = arena_state.allocator(), .base = base, .style = style };

        if (vector.get("dirs")) |dirs| for (dirs.array.items) |dir| {
            try @import("metacodes-base").util.fs.mkdirParents(try paths.expand(dir.string));
        };
        if (vector.get("git_dirs")) |dirs| for (dirs.array.items) |dir| {
            try @import("metacodes-base").util.fs.mkdirParents(try std.fs.path.join(paths.arena, &.{ try paths.expand(dir.string), ".git" }));
        };
        if (vector.get("git_files")) |dirs| for (dirs.array.items) |dir| {
            try writeFileUnderForTest(paths.arena, try paths.expand(dir.string), ".git", "gitdir: elsewhere\n");
        };
        if (vector.get("symlinks")) |links| for (links.array.items) |link| {
            const target = try paths.expand(link.object.get("target").?.string);
            try @import("metacodes-base").util.fs.mkdirParents(target);
            try std.Io.Dir.cwd().symLink(std.testing.io, target, try paths.expand(link.object.get("link").?.string), .{ .is_directory = true });
        };
        const project_root = try paths.expand(vector.get("project_root").?.string);
        const cwd = try paths.expand(vector.get("cwd").?.string);
        if (style == .host) {
            try @import("metacodes-base").util.fs.mkdirParents(project_root);
            try @import("metacodes-base").util.fs.mkdirParents(cwd);
        }
        const no_session = vector.get("no_session");
        const session_dir = if (no_session == null) try paths.sessionDir(vector.get("session_dir").?) else "";
        if (session_dir.len > 0) try @import("metacodes-base").util.fs.mkdirParents(session_dir);
        const sessions_root: ?[]const u8 = if (no_session) |value| try paths.optional(value.object.get("sessions_root").?) else null;
        for (vector.get("active").?.array.items) |active| {
            const dir = try paths.location(active, session_dir);
            if (active.object.get("identity_of")) |identity| {
                try writeActivePointerForIdentity(paths.arena, dir, try paths.expand(identity.string));
            } else {
                try writeActivePointerFile(paths.arena, dir);
            }
        }

        var found = try lookupActiveRulesForStyle(std.testing.allocator, .{
            .session_dir = session_dir,
            .state_root = try paths.optional(vector.get("state_root").?),
            .project_root = project_root,
            .cwd = cwd,
            .legacy_root = try paths.optional(vector.get("legacy_root").?),
            .sessions_root = sessions_root,
        }, style);
        defer found.deinit(std.testing.allocator);

        const expected_value = vector.get("expected").?;
        if (expected_value == .null) {
            if (found != .none) {
                std.debug.print("vector {s}: expected no rules, got {s}\n", .{ name, @tagName(found) });
                return error.TestUnexpectedResult;
            }
            ran += 1;
            continue;
        }
        const expected = try paths.location(expected_value, session_dir);
        const rules = switch (found) {
            .found => |value| value,
            else => {
                std.debug.print("vector {s}: expected {s}, got {s}\n", .{ name, expected, @tagName(found) });
                return error.TestUnexpectedResult;
            },
        };
        if (!std.mem.eql(u8, expected, rules.directory)) {
            std.debug.print("vector {s}: expected {s}, found {s}\n", .{ name, expected, rules.directory });
            return error.TestUnexpectedResult;
        }
        if (vector.get("expected_identity")) |identity_value| {
            const identity = try paths.expand(identity_value.string);
            if (!std.mem.eql(u8, identity, rules.identity_root)) {
                std.debug.print("vector {s}: expected identity {s}, got {s}\n", .{ name, identity, rules.identity_root });
                return error.TestUnexpectedResult;
            }
        }
        const expected_shadowed: ?[]const u8 = if (vector.get("expected_shadowed")) |value| try paths.location(value, session_dir) else null;
        const shadowed_matches = if (expected_shadowed) |want|
            rules.shadowed != null and std.mem.eql(u8, want, rules.shadowed.?)
        else
            rules.shadowed == null;
        if (!shadowed_matches) {
            std.debug.print("vector {s}: expected shadowed {s}, got {s}\n", .{ name, expected_shadowed orelse "none", rules.shadowed orelse "none" });
            return error.TestUnexpectedResult;
        }
        ran += 1;
    }
    try std.testing.expectEqual(expected_runs, ran);
}

test "lookupActiveRules reports the candidate it cannot look up instead of treating it as absent" {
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

    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(guarded.ptr, 0));
    defer _ = pfs.chmod(guarded.ptr, 0o700);
    try std.testing.expect(bundle.hasActive(state_rules_dir));
    var found = try lookupActiveRules(allocator, testLookup(session_dir, state_root, project_root));
    defer found.deinit(allocator);
    try std.testing.expectEqualStrings(state_rules_dir, found.unavailable);
    try std.testing.expectError(error.ProjectRulesLookupUnavailable, RunGate.loadWithOptions(allocator, session_dir, project_root, null, null, .{ .state_root = state_root }));
}

test "lookupActiveRules without a session directory derives the location beside a session from the sessions root" {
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
    try @import("metacodes-base").util.fs.mkdirParents(project_root);

    var nothing = try lookupActiveRules(allocator, testLookup("", state_root, project_root));
    defer nothing.deinit(allocator);
    try std.testing.expect(nothing == .none);
    var missing_sessions = testLookup("", state_root, project_root);
    missing_sessions.sessions_root = try std.fs.path.join(arena, &.{ base, "no-such-sessions" });
    var still_nothing = try lookupActiveRules(allocator, missing_sessions);
    defer still_nothing.deinit(allocator);
    try std.testing.expect(still_nothing == .none);

    const hash = try transcript.sessionCwdHash(arena, project_root);
    const state_rules_dir = try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    try writeActivePointerFile(arena, state_rules_dir);
    var found = try lookupActiveRules(allocator, testLookup("", state_root, project_root));
    defer found.deinit(allocator);
    try std.testing.expectEqualStrings(state_rules_dir, found.found.directory);

    const sessions_root = try std.fs.path.join(arena, &.{ base, "sessions" });
    const beside_rules_dir = try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ sessions_root, hash[0..] });
    try writeActivePointerFile(arena, beside_rules_dir);
    var beside_only = testLookup("", null, project_root);
    beside_only.sessions_root = sessions_root;
    var derived = try lookupActiveRules(allocator, beside_only);
    defer derived.deinit(allocator);
    try std.testing.expectEqualStrings(beside_rules_dir, derived.found.directory);
}

test "lookupActiveRules on Windows finds rules beside the session under the backslash hash of a real directory" {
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

    var found = try lookupActiveRules(allocator, testLookup(session_dir, state_root, project_root));
    defer found.deinit(allocator);
    try std.testing.expectEqualStrings(rules_dir, found.found.directory);
}

test "lookupActiveRules refuses when it cannot tell whether an ancestor of cwd is the repository root" {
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

    const repo = try std.fmt.allocPrintSentinel(arena, "{s}/repo", .{base}, 0);
    const sub = try std.fmt.allocPrint(arena, "{s}/sub", .{repo});
    const state_root = try std.fmt.allocPrint(arena, "{s}/state", .{base});
    const sessions_root = try std.fmt.allocPrint(arena, "{s}/sessions", .{base});
    try @import("metacodes-base").util.fs.mkdirParents(try std.fmt.allocPrint(arena, "{s}/.git", .{repo}));
    try @import("metacodes-base").util.fs.mkdirParents(sub);
    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef01234618").?;
    const session_dir = try transcript.sessionDir(arena, .{ .path = sessions_root }, sub, sid);
    try @import("metacodes-base").util.fs.mkdirParents(session_dir);
    const repo_hash = try transcript.sessionCwdHash(arena, repo);
    try writeActivePointerFile(arena, try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ state_root, repo_hash[0..] }));

    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(repo.ptr, 0o600));
    defer _ = pfs.chmod(repo.ptr, 0o755);
    var found = try lookupActiveRules(allocator, testLookup(session_dir, state_root, sub));
    defer found.deinit(allocator);
    try std.testing.expect(found == .unavailable);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}/.git", .{sub}), found.unavailable);
    try std.testing.expectError(error.ProjectRulesLookupUnavailable, RunGate.loadWithOptions(allocator, session_dir, sub, null, null, .{ .state_root = state_root, .cwd = sub }));
}

test "lookupActiveRules does not block when an ancestor of cwd is unreadable and no project rules are active" {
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

    const repo = try std.fmt.allocPrintSentinel(arena, "{s}/repo", .{base}, 0);
    const sub = try std.fmt.allocPrint(arena, "{s}/sub", .{repo});
    const state_root = try std.fmt.allocPrint(arena, "{s}/state", .{base});
    const sessions_root = try std.fmt.allocPrint(arena, "{s}/sessions", .{base});
    try @import("metacodes-base").util.fs.mkdirParents(try std.fmt.allocPrint(arena, "{s}/.git", .{repo}));
    try @import("metacodes-base").util.fs.mkdirParents(sub);
    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef01234620").?;
    const session_dir = try transcript.sessionDir(arena, .{ .path = sessions_root }, sub, sid);
    try @import("metacodes-base").util.fs.mkdirParents(session_dir);
    const projects_dir = try std.fmt.allocPrintSentinel(arena, "{s}/projects", .{state_root}, 0);
    try @import("metacodes-base").util.fs.mkdirParents(projects_dir);

    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(repo.ptr, 0o600));
    defer _ = pfs.chmod(repo.ptr, 0o755);
    var found = try lookupActiveRules(allocator, testLookup(session_dir, state_root, sub));
    defer found.deinit(allocator);
    try std.testing.expect(found == .none);
    try std.testing.expect((try RunGate.loadWithOptions(allocator, session_dir, sub, null, null, .{ .state_root = state_root, .cwd = sub })) == null);

    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(projects_dir.ptr, 0));
    defer _ = pfs.chmod(projects_dir.ptr, 0o700);
    var unreadable = try lookupActiveRules(allocator, testLookup(session_dir, state_root, sub));
    defer unreadable.deinit(allocator);
    try std.testing.expect(unreadable == .unavailable);
}

test "lookupActiveRules treats dangling symlinks along rule directories as unavailable while keeping non-rule setups unblocked" {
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

    const repo = try std.fmt.allocPrintSentinel(arena, "{s}/repo", .{base}, 0);
    const sub = try std.fmt.allocPrint(arena, "{s}/sub", .{repo});
    const sessions_root = try std.fmt.allocPrint(arena, "{s}/sessions", .{base});
    const missing_target = try std.fmt.allocPrintSentinel(arena, "{s}/unmounted-volume", .{base}, 0);
    try @import("metacodes-base").util.fs.mkdirParents(try std.fmt.allocPrint(arena, "{s}/.git", .{repo}));
    try @import("metacodes-base").util.fs.mkdirParents(sub);
    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef01234621") orelse return error.TestUnexpectedResult;
    const session_dir = try transcript.sessionDir(arena, .{ .path = sessions_root }, sub, sid);
    try @import("metacodes-base").util.fs.mkdirParents(session_dir);

    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(repo.ptr, 0o600));
    defer _ = pfs.chmod(repo.ptr, 0o755);

    const absent_state = try std.fmt.allocPrint(arena, "{s}/absent-state", .{base});
    var absent_res = try lookupActiveRules(allocator, testLookup(session_dir, absent_state, sub));
    defer absent_res.deinit(allocator);
    try std.testing.expect(absent_res == .none);

    const real_mount = try std.fmt.allocPrintSentinel(arena, "{s}/mounted-state", .{base}, 0);
    try @import("metacodes-base").util.fs.mkdirParents(real_mount);
    const healthy_link = try std.fmt.allocPrintSentinel(arena, "{s}/healthy-state-link", .{base}, 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(real_mount.ptr, healthy_link.ptr));
    var healthy_res = try lookupActiveRules(allocator, testLookup(session_dir, healthy_link, sub));
    defer healthy_res.deinit(allocator);
    try std.testing.expect(healthy_res == .none);

    const ancestor_link = try std.fmt.allocPrintSentinel(arena, "{s}/dangling-ancestor", .{base}, 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(missing_target.ptr, ancestor_link.ptr));
    const nested_state = try std.fmt.allocPrint(arena, "{s}/state", .{ancestor_link});
    var anc_res = try lookupActiveRules(allocator, testLookup(session_dir, nested_state, sub));
    defer anc_res.deinit(allocator);
    try std.testing.expect(anc_res == .unavailable);

    const state_link = try std.fmt.allocPrintSentinel(arena, "{s}/dangling-state", .{base}, 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(missing_target.ptr, state_link.ptr));
    var state_res = try lookupActiveRules(allocator, testLookup(session_dir, state_link, sub));
    defer state_res.deinit(allocator);
    try std.testing.expect(state_res == .unavailable);

    const state_proj_dangling = try std.fmt.allocPrint(arena, "{s}/state-proj-dangling", .{base});
    try @import("metacodes-base").util.fs.mkdirParents(state_proj_dangling);
    const proj_link = try std.fmt.allocPrintSentinel(arena, "{s}/projects", .{state_proj_dangling}, 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(missing_target.ptr, proj_link.ptr));
    var proj_res = try lookupActiveRules(allocator, testLookup(session_dir, state_proj_dangling, sub));
    defer proj_res.deinit(allocator);
    try std.testing.expect(proj_res == .unavailable);

    const state_entry_dangling = try std.fmt.allocPrint(arena, "{s}/state-entry-dangling", .{base});
    const entry_projects = try std.fmt.allocPrint(arena, "{s}/projects", .{state_entry_dangling});
    try @import("metacodes-base").util.fs.mkdirParents(entry_projects);
    const entry_link = try std.fmt.allocPrintSentinel(arena, "{s}/0123456789abcdef", .{entry_projects}, 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(missing_target.ptr, entry_link.ptr));
    var entry_res = try lookupActiveRules(allocator, testLookup(session_dir, state_entry_dangling, sub));
    defer entry_res.deinit(allocator);
    try std.testing.expect(entry_res == .unavailable);

    const state_rules_dangling = try std.fmt.allocPrint(arena, "{s}/state-rules-dangling", .{base});
    const rules_parent = try std.fmt.allocPrint(arena, "{s}/projects/0123456789abcdef", .{state_rules_dangling});
    try @import("metacodes-base").util.fs.mkdirParents(rules_parent);
    const rules_link = try std.fmt.allocPrintSentinel(arena, "{s}/project-rules", .{rules_parent}, 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(missing_target.ptr, rules_link.ptr));
    var rules_res = try lookupActiveRules(allocator, testLookup(session_dir, state_rules_dangling, sub));
    defer rules_res.deinit(allocator);
    try std.testing.expect(rules_res == .unavailable);

    const session_parent = std.fs.path.dirname(session_dir) orelse return error.TestUnexpectedResult;
    const beside_link = try std.fmt.allocPrintSentinel(arena, "{s}/project-rules", .{session_parent}, 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(missing_target.ptr, beside_link.ptr));
    defer pfs.unlinkPath(beside_link.ptr) catch {};
    var beside_res = try lookupActiveRules(allocator, testLookup(session_dir, absent_state, sub));
    defer beside_res.deinit(allocator);
    try std.testing.expect(beside_res == .unavailable);
}

test "lookupActiveRules enforces the first active rules and reports a later candidate it cannot look up" {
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
    const sid = session_id_mod.SessionId.fromSlice("0123456789abcdef01234619").?;
    const session_dir = try transcript.sessionDir(arena, .{ .path = sessions_root }, project_root, sid);
    try @import("metacodes-base").util.fs.mkdirParents(session_dir);
    const hash = try transcript.sessionCwdHash(arena, project_root);
    const state_rules_dir = try std.fmt.allocPrint(arena, "{s}/projects/{s}/project-rules", .{ state_root, hash[0..] });
    try writeActivePointerFile(arena, state_rules_dir);
    const beside = try std.fmt.allocPrintSentinel(arena, "{s}/project-rules", .{std.fs.path.dirname(session_dir).?}, 0);
    try writeActivePointerFile(arena, beside);

    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(beside.ptr, 0));
    defer _ = pfs.chmod(beside.ptr, 0o700);
    var found = try lookupActiveRules(allocator, testLookup(session_dir, state_root, project_root));
    defer found.deinit(allocator);
    try std.testing.expect(found == .found);
    try std.testing.expectEqualStrings(state_rules_dir, found.found.directory);
    try std.testing.expectEqualStrings(beside, found.found.shadowed.?);
    try std.testing.expectEqual(ShadowKind.unavailable, found.found.shadow_kind);
}

fn expectRepoMarkers(start: []const u8, windows_style: bool, expected: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var markers: std.ArrayList([]const u8) = .empty;
    var dir: ?[]const u8 = trimRepoDir(start, windows_style);
    while (dir) |current| : (dir = parentRepoDir(current, windows_style)) {
        try markers.append(arena, try repoMarkerPath(arena, current, windows_style));
        try std.testing.expect(markers.items.len <= expected.len);
    }
    try std.testing.expectEqual(expected.len, markers.items.len);
    for (expected, markers.items) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "the repository-root walk spells each .git probe with the platform separator and stops at the volume root" {
    try expectRepoMarkers("\\\\?\\C:\\repo\\sub\\", true, &.{ "\\\\?\\C:\\repo\\sub\\.git", "\\\\?\\C:\\repo\\.git", "\\\\?\\C:\\.git" });
    try expectRepoMarkers("\\\\?\\UNC\\server\\share\\repo", true, &.{ "\\\\?\\UNC\\server\\share\\repo\\.git", "\\\\?\\UNC\\server\\share\\.git" });
    try expectRepoMarkers("\\\\server\\share\\repo", true, &.{ "\\\\server\\share\\repo\\.git", "\\\\server\\share\\.git" });
    try expectRepoMarkers("C:\\repo\\sub", true, &.{ "C:\\repo\\sub\\.git", "C:\\repo\\.git", "C:\\.git" });
    try expectRepoMarkers("C:/repo", true, &.{ "C:/repo\\.git", "C:\\.git" });
    try expectRepoMarkers("/repo/sub/", false, &.{ "/repo/sub/.git", "/repo/.git", "/.git" });
}

fn expectAncestryPrefixes(start: []const u8, windows_style: bool, expected: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prefixes: std.ArrayList([]const u8) = .empty;
    var current: ?[]const u8 = trimRepoDir(start, windows_style);
    while (current) |prefix| : (current = parentRepoDir(prefix, windows_style)) {
        if (isAncestryRoot(prefix, windows_style)) break;
        try prefixes.append(arena, prefix);
        try std.testing.expect(prefixes.items.len <= expected.len);
    }
    try std.testing.expectEqual(expected.len, prefixes.items.len);
    for (expected, prefixes.items) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "probePathAncestry prefix walk stops at POSIX root and Windows drive, UNC, and volume GUID roots" {
    const vol = "\\\\?\\Volume{01234567-89ab-cdef-0123-456789abcdef}";
    try std.testing.expectEqual(@as(usize, 2), windowsVolumeLen("C:\\foo\\bar"));
    try std.testing.expectEqual(@as(usize, 2), windowsVolumeLen("c:/foo"));
    try std.testing.expectEqual(@as(usize, 6), windowsVolumeLen("\\\\?\\C:\\foo"));
    try std.testing.expectEqual(@as(usize, 14), windowsVolumeLen("\\\\server\\share\\foo"));
    try std.testing.expectEqual(@as(usize, 20), windowsVolumeLen("\\\\?\\UNC\\server\\share\\foo"));
    try std.testing.expectEqual(vol.len, windowsVolumeLen(vol ++ "\\foo\\bar"));

    try expectAncestryPrefixes("C:\\foo\\bar", true, &.{ "C:\\foo\\bar", "C:\\foo" });
    try expectAncestryPrefixes("c:/foo", true, &.{"c:/foo"});
    try expectAncestryPrefixes("\\\\?\\C:\\foo", true, &.{"\\\\?\\C:\\foo"});
    try expectAncestryPrefixes("\\\\server\\share\\foo", true, &.{"\\\\server\\share\\foo"});
    try expectAncestryPrefixes("\\\\?\\UNC\\server\\share\\foo", true, &.{"\\\\?\\UNC\\server\\share\\foo"});
    try expectAncestryPrefixes(vol ++ "\\foo\\bar", true, &.{ vol ++ "\\foo\\bar", vol ++ "\\foo" });
    try expectAncestryPrefixes(vol ++ "\\", true, &.{});
    try expectAncestryPrefixes("/foo/bar", false, &.{ "/foo/bar", "/foo" });
    try expectAncestryPrefixes("/", false, &.{});
}
