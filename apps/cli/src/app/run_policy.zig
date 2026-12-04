const std = @import("std");
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const RunOptions = @import("../session_service.zig").RunOptions;
const evaluation = @import("metacodes-internal").core.evaluation_backend;
const project = @import("metacodes-internal").core.project_rule_activation;
const cadence = @import("metacodes-internal").core.delivery_cadence;
const check = @import("metacodes-internal").core.check_gate;
const verifier = @import("metacodes-internal").core.isolated_verifier;
const learning = @import("metacodes-internal").core.learning_turn;
const integrity = @import("metacodes-internal").core.test_integrity;
const stall = @import("metacodes-internal").core.stall_gate;

pub const journal = @import("metacodes-internal").core.tool_observation_journal;
pub const EvaluationRuntime = evaluation.RuntimeConfig;
pub const EvaluationBackend = evaluation.EvaluationBackend;
pub const IntegrityReport = integrity.Report;
pub const ProjectControl = project.RunControl;
pub const renderStallStopNotice = stall.renderStopNotice;

pub const Source = enum {
    prompt,
    skill,
    macro,

    pub fn primary(self: Source) bool {
        return self == .prompt;
    }

    pub fn projectRules(self: Source) bool {
        return self != .macro;
    }

    pub fn openProject(self: Source, gpa: std.mem.Allocator, session_dir: ?[]const u8, session_id: anytype, project_root: []const u8, abort: *AbortSignal, report: *journal.OpenReport) !?*ProjectControl {
        if (!self.projectRules()) return null;
        const dir = session_dir orelse return null;
        return try ProjectControl.init(gpa, dir, session_id, project_root, abort, report);
    }

    pub fn evaluationRuntime(self: Source, runtime: ?*EvaluationRuntime) ?*EvaluationRuntime {
        return if (self.primary()) runtime else null;
    }

    pub fn userContext(self: Source, scoped_recall: ?[]const u8, synthetic_input: ?[]const u8) ?[]const u8 {
        return if (self.primary()) scoped_recall else synthetic_input;
    }
};

pub const ModelContext = struct {
    provider: []const u8,
    model: []const u8,
    permission_mode: []const u8,
    max_input_tokens: u64,
    max_output_tokens: u64,
};

pub fn beginEvaluation(gpa: std.mem.Allocator, runtime: *EvaluationRuntime, model: ModelContext) !EvaluationBackend {
    runtime.configureBudgetReserve(model.max_input_tokens, model.max_output_tokens, model.model);
    return runtime.initEvaluation(gpa, runtime.nextMetadata(model.provider, model.model, model.permission_mode));
}

pub const Limits = struct {
    max_turns: u32,
    cost_budget_usd: ?f64,
};

pub const Bindings = struct {
    project: ?*ProjectControl = null,
    evaluation: ?*EvaluationRuntime = null,
    abort: *AbortSignal,
    integrity_report: *IntegrityReport,
    limits: Limits,
};

pub const Constraints = struct {
    control: @FieldType(RunOptions, "control"),
    gates: @FieldType(RunOptions, "gates"),

    pub fn apply(self: Constraints, options: *RunOptions) void {
        options.control = self.control;
        options.gates = self.gates;
    }
};

pub fn assemble(source: Source, config: anytype, bindings: Bindings) Constraints {
    const control = if (source.projectRules()) bindings.project else null;
    var out: Constraints = .{
        .control = .{
            .max_turns = bindings.limits.max_turns,
            .cost_budget_usd = bindings.limits.cost_budget_usd,
            .execution_boundary = if (control) |c| c.executionBoundary() else null,
            .tool_observer = if (control) |c| c.observer() else null,
            .project_rule_gate = if (control) |c| c.formalGate() else null,
        },
        .gates = .{},
    };
    if (!source.primary()) return out;
    if (source.evaluationRuntime(bindings.evaluation)) |runtime| {
        out.control.request_gate = runtime.requestGate(bindings.abort);
        out.control.execution_policy = runtime.toolExecutionPolicy();
    }
    out.gates.delivery_cadence = config.delivery_cadence;
    out.gates.delivery_cadence_observe = config.delivery_cadence_observe;
    out.gates.delivery_cadence_thresholds = .{
        .first = config.delivery_cadence_first orelse cadence.DEFAULT_FIRST_THRESHOLD,
        .second = config.delivery_cadence_second orelse cadence.DEFAULT_SECOND_THRESHOLD,
    };
    out.gates.progress_updates = config.progress_updates;
    out.gates.progress_updates_observe = config.progress_updates_observe;
    out.gates.stall_gate = stall.modeFor(config.stall_gate, .interactive);
    out.gates.check_gate = check.optionsFromFlags(config.host_check_command, config.check_gate, config.check_gate_observe, config.check_gate_max);
    out.gates.isolated_verifier = if (out.gates.check_gate != null)
        verifier.optionsFromFlags(config.verifier, config.verifier_observe, config.verifier_model)
    else
        null;
    out.gates.learning_turn = learning.labelled(learning.inRunOptions(
        learning.modeFromFlags(config.learning_turn, config.learning_turn_observe),
        out.gates.check_gate != null,
        learning.taskHintFromEnv(),
    ), control);
    out.gates.test_integrity = integrity.optionsFromFlags(config.test_integrity, config.test_integrity_observe);
    if (out.gates.test_integrity) |*options| options.report = bindings.integrity_report;
    return out;
}
