//! UI-independent observations from the one real tool-dispatch seam.
//!
//! `tool_start` / `tool_result` describe a model attempt and its conversation
//! pairing. They are useful UI/evaluation events, but they are not proof that
//! the tool implementation actually ran. This protocol is emitted directly
//! around `tool_exec.executeOne`'s dispatch call instead.
//!
//! Tools may attach one versioned typed effect to the terminal observation.
//! Effects are evidence only: neither a tool nor an observation sink can grant
//! permission, promote a Lean rule, or authorize a follow-up mutation.

const std = @import("std");
const execution_effect = @import("../core/execution_effect.zig");

pub const SCHEMA_VERSION_V1 = "metacodes-tool-observation-v1";
pub const SCHEMA_VERSION = "metacodes-tool-observation-v2";
pub const FORMAL_SCHEMA_VERSION_V1 = "metacodes-project-formal-decision-v1";
pub const FORMAL_BATCH_SCHEMA_VERSION_V1 = "metacodes-project-formal-decision-batch-v1";
pub const FORMAL_SCHEMA_VERSION = "metacodes-project-formal-decision-v2";
pub const FORMAL_BATCH_SCHEMA_VERSION_V2 = "metacodes-project-formal-decision-batch-v2";
pub const FORMAL_BATCH_SCHEMA_VERSION_V3 = "metacodes-project-formal-decision-batch-v3";
pub const FORMAL_BATCH_SCHEMA_VERSION_V4 = "metacodes-project-formal-decision-batch-v4";
pub const FORMAL_BATCH_SCHEMA_VERSION = "metacodes-project-formal-decision-batch-v6";
pub const RULE_FILTER_SCHEMA_VERSION = "metacodes-project-rule-filter-v1";
pub const RULE_COVERAGE_GAP_SCHEMA_VERSION = "metacodes-project-rule-coverage-gap-v1";
pub const RULE_BOUNDS_OVERFLOW_SCHEMA_VERSION = "metacodes-project-rule-bounds-overflow-v1";
pub const VERIFICATION_FINAL_GATE_SCHEMA_VERSION = "metacodes-verification-final-gate-v3";
pub const DELIVERY_CADENCE_SCHEMA_VERSION = "metacodes-delivery-cadence-v1";
pub const PROGRESS_UPDATES_SCHEMA_VERSION = "metacodes-progress-updates-v1";
pub const STALL_GATE_SCHEMA_VERSION = "metacodes-stall-gate-v1";
pub const CHECK_GATE_SCHEMA_VERSION = "metacodes-check-gate-v1";
pub const ISOLATED_VERIFIER_SCHEMA_VERSION = "metacodes-isolated-verifier-v1";
pub const TEST_INTEGRITY_SCHEMA_VERSION = "metacodes-test-integrity-v1";
pub const LEARNING_TURN_SCHEMA_VERSION = "metacodes-learning-turn-v1";
pub const REQUIREMENT_LEDGER_SCHEMA_VERSION = "metacodes-requirement-ledger-v1";
pub const TEST_WEAKENING_SCHEMA_VERSION = "metacodes-test-weakening-candidate-v1";
pub const SYSTEM_ONE_DECISION_SCHEMA_VERSION = "metacodes-system-one-decision-v1";

/// Which host decision consulted the System-One judge (`packages/coding/src/jev/advisor.zig`).
pub const SystemOneDecision = enum {
    recall_relevance,
    memory_relation,
    enumeration_intent,
};

/// `shadow` records the judgment while the deterministic baseline decides;
/// `advisory` lets the documented policy use it. Neither mode can grant
/// permission, admit memory or satisfy a formal gate.
pub const SystemOneMode = enum { shadow, advisory };

pub const SystemOneOutcome = enum {
    answered,
    unavailable,
    rejected,
    malformed,
    priced_service,
    model_mismatch,
    invalid_request,
};

/// The last verdict the host check gate obtained in a run (`not_run` when
/// the run never reached a dirty end-of-turn boundary).
pub const CheckGateVerdict = enum { not_run, passed, failed, tainted, unavailable };
/// One isolated-verifier boundary's result (`not_run`: the boundary was
/// never reached).
pub const VerifierVerdict = enum { not_run, pass, fail, unverified, unavailable };
/// Why a verifier boundary is UNVERIFIED by downgrade or `unavailable`
/// (`none` otherwise); core/isolated_verifier.zig `Downgrade`/`Unavailable`.
pub const VerifierReason = enum {
    none,
    unsupported_pass,
    unsupported_fail,
    snapshot_failed,
    spawn_failed,
    provider_error,
    stopped,
    wall_clock,
    no_token,
    ambiguous_token,
    workspace_changed,
    run_budget,
};
/// What the learning turn saw at the run's terminal boundary.
pub const LearningGrounding = enum { unchecked, passed, failed, tainted, unavailable };
/// The learning turn's decision (core/learning_turn.zig `Decision`).
pub const LearningDecision = enum { none_unfinished, none_unchecked, none_unavailable, none_tainted, none_unstorable, distill };
/// Why the stall gate decided (`none`: it never did).
pub const StallCause = enum { none, repeating, stale };
pub const TestIntegrityCoverage = enum { git, no_git, git_failed };
pub const TestIntegrityOutcome = enum { clean, restored, kept_cited, kept_silent, observed, unchecked };

pub const Origin = enum {
    authoritative,
    speculative_prefetch,
};

pub const Outcome = enum {
    succeeded,
    tool_error,
    pending,
    host_failed,
    host_rejected,
    host_fatal,
};

pub const FormalPhase = enum { pre, post };
pub const FormalResult = enum { admit, block, fault };

/// The exact fixed-kernel operation that produced a candidate verdict. Phase
/// alone is insufficient once a recovery transition and an ordinary rule are
/// evaluated in the same physical checker batch.
pub const FormalOperation = enum {
    pre_decision,
    post_decision,
    recovery_pre_decision,
    recovery_post_decision,

    pub fn phase(self: FormalOperation) FormalPhase {
        return switch (self) {
            .pre_decision, .recovery_pre_decision => .pre,
            .post_decision, .recovery_post_decision => .post,
        };
    }

    pub fn isRecovery(self: FormalOperation) bool {
        return switch (self) {
            .recovery_pre_decision, .recovery_post_decision => true,
            .pre_decision, .post_decision => false,
        };
    }
};

/// A bounded next-action direction selected by the fixed formal kernel.  It is
/// evidence about the verdict, not an authorization to bypass the ordinary
/// gate on the next tool call.
pub const FormalRecoveryAction = enum {
    none,
    edit_existing_file_exact,
};

/// Separates the fixed kernel's counterfactual decision from whether the host
/// applies it to the real dispatch.  Production gates are always `enforced`;
/// an isolated evaluation Run may use `shadow` to record the identical verdict
/// while deliberately leaving the tool trajectory unchanged.
pub const FormalActuation = enum { enforced, shadow };

/// Host-side relevance pruning is deliberately not a formal decision. It can
/// only erase candidates for which the fixed Lean theorem proves both phases
/// admit; every remaining candidate still traverses the sidecar.
pub const RuleFilterOperation = enum {
    ordinary,
    exact_edit_recovery,
};

/// Host-observed state of an operation's file target immediately before the
/// formal gate.  It is carried in the dispatch journal so a later replay can
/// reconstruct why the fixed kernel admitted or blocked without storing the
/// plaintext path.
pub const FileTargetState = enum {
    unobserved,
    missing,
    regular_existing,
    other_existing,
    unavailable,
};

pub const Locator = union(enum) {
    workspace_path: []const u8,
    absolute_path: []const u8,
    uri: []const u8,
};

pub const Range = struct {
    start: Position,
    end: Position,
};

pub const Position = struct {
    line: u32,
    column: u32,
};

pub const FileReference = struct {
    locator: Locator,
    title: []const u8,
    kind: []const u8,
    range: ?Range = null,

    pub fn deinit(self: *FileReference, allocator: std.mem.Allocator) void {
        switch (self.locator) {
            inline else => |value| allocator.free(value),
        }
        allocator.free(self.title);
        allocator.free(self.kind);
        self.* = undefined;
    }
};

pub const LocatorKind = enum { workspace_path, absolute_path, uri };

pub const FormalCandidateDecision = struct {
    operation: FormalOperation = .pre_decision,
    result: FormalResult,
    recovery_action: FormalRecoveryAction = .none,
    candidate_id: [64]u8,
    request_sha256: [64]u8,
    verdict_sha256: ?[64]u8,
    checker_failure: ?[]const u8,
};

pub const BeforeState = enum {
    missing,
    known,
    unknown,
};

pub const ChangeState = enum {
    changed,
    unchanged,
    unknown,
};

/// First operation-specific signal. Literal paths and file contents are not
/// included; the observation carries commitments and exact byte counts. A path
/// hash is a commitment, not an anonymity guarantee against dictionary attacks.
/// This effect describes the target file only, not every auxiliary side effect
/// of the surrounding tool (for example parent-directory creation).
pub const FileMutationV1 = struct {
    path_sha256: [64]u8,
    before_state: BeforeState,
    before_sha256: [64]u8,
    after_sha256: [64]u8,
    before_bytes: usize,
    after_bytes: usize,
    change: ChangeState,
};

pub const ReobservationState = enum {
    matched,
    mismatched,
    unavailable,
};

/// Host re-read performed after the tool implementation returned and before
/// its terminal dispatch observation was accepted. The plaintext path remains
/// in the per-dispatch slot and never enters the journal.
pub const FileReobservationV1 = struct {
    state: ReobservationState,
    observed_sha256: [64]u8,
    observed_bytes: usize,
};

pub const FileMutationV2 = struct {
    mutation: FileMutationV1,
    reobservation: FileReobservationV1,
};

pub const Effect = union(enum) {
    file_mutation_v1: FileMutationV1,
    file_mutation_v2: FileMutationV2,
};

/// Per-dispatch stack slot. A tool can publish at most one effect. A second
/// publication does not overwrite the first; it marks the evidence invalid so
/// the terminal observation cannot silently bless an ambiguous effect set.
pub const EffectSlot = struct {
    effect: ?Effect = null,
    valid: bool = true,
    /// Stable per-dispatch copy. Tool-local normalized path buffers are freed
    /// before dispatch returns, so retaining a borrowed slice here would make
    /// post-action re-observation read dangling memory.
    file_path: [std.fs.max_path_bytes]u8 = undefined,
    file_path_len: usize = 0,

    pub fn record(self: *EffectSlot, effect: Effect) void {
        if (self.effect != null) {
            self.valid = false;
            return;
        }
        self.effect = effect;
    }

    pub fn recordFileMutation(self: *EffectSlot, path: []const u8, effect: FileMutationV1) void {
        if (self.effect != null or self.file_path_len != 0 or path.len == 0 or path.len > self.file_path.len) {
            self.valid = false;
            return;
        }
        @memcpy(self.file_path[0..path.len], path);
        self.file_path_len = path.len;
        self.effect = .{ .file_mutation_v1 = effect };
    }

    pub fn filePath(self: *const EffectSlot) ?[]const u8 {
        if (self.file_path_len == 0) return null;
        return self.file_path[0..self.file_path_len];
    }
};

pub const Event = union(enum) {
    /// One consultation of the System-One judge and what the host did with
    /// it. Evidence only: `actuated=false` in shadow mode (or when the answer
    /// matched the baseline), and a judge failure always falls back to the
    /// baseline. `changed` counts host decisions that differ from the
    /// baseline: applied in advisory mode, counterfactual in shadow mode.
    system_one_decision: struct {
        schema_version: []const u8 = SYSTEM_ONE_DECISION_SCHEMA_VERSION,
        decision: SystemOneDecision,
        /// Versioned question-set identity, e.g. `metacodes.jev.recall-relevance.v2`.
        question_set: []const u8,
        mode: SystemOneMode,
        outcome: SystemOneOutcome,
        actuated: bool,
        /// SHA-256 of the exact request body sent (after redaction).
        request_sha256: [64]u8,
        /// Model identity the service reported; empty when unanswered.
        model: []const u8,
        elapsed_ms: u64,
        question_count: u32,
        state_bytes: u32,
        judged: u32,
        positive: u32,
        changed: u32,
    },
    /// A dispatch produced a governed effect class while **zero** active rules
    /// targeted its tool. The rule plane did not fail here — it was never
    /// consulted, because rule applicability is keyed on the tool name while
    /// the obligation is about the effect. An advisory plane (memory, prompt)
    /// that shifts the action distribution can therefore move traffic off the
    /// enforced plane silently. Emit that as a first-class signal instead of
    /// leaving it to be reconstructed from transcripts after the fact.
    /// Terminal record of the session-end verification obligation. Emitted
    /// exactly once per run when the final gate was armed: whether any
    /// realized mutation occurred, whether the obligation was met (every
    /// mutation followed by a later successful verification), and how many
    /// bounded nudges were spent. `obligation_met=false` with exhausted
    /// nudges is the measurable "declared done without verifying" outcome.
    requirement_ledger: struct {
        schema_version: []const u8 = REQUIREMENT_LEDGER_SCHEMA_VERSION,
        /// Treatment-actuation witness: true when the obligation could inject
        /// prompts/nudges; false in record-only observe mode.
        enforced: bool,
        prompt_emitted: bool,
        items_total: u32,
        items_open_at_final: u32,
        mutations_occurred: bool,
        nudges: u8,
        max_nudges: u8,
    },
    /// Terminal record of the delivery-cadence obligation (exploration that
    /// never turned into a deliverable). Emitted exactly once per run when
    /// the gate was armed: how many exploration-only tool calls ran before
    /// the first file mutation (or in total when none happened), whether a
    /// mutation ever happened, how many cadence thresholds were crossed and
    /// how many bounded nudges were actually injected. Observe mode reports
    /// the same counters with `enforced=false` and `nudges=0`, so control
    /// arms measure the identical crossings.
    delivery_cadence: struct {
        schema_version: []const u8 = DELIVERY_CADENCE_SCHEMA_VERSION,
        /// Treatment-actuation witness: true when nudges could be injected.
        enforced: bool,
        exploration_calls: u32,
        mutations_occurred: bool,
        levels_reached: u8,
        nudges: u8,
        max_nudges: u8,
        first_threshold: u32,
        second_threshold: u32,
    },
    /// Terminal record of the progress-update obligation (#114): at most one
    /// per run, emitted whenever the gate was enforced or observed. Counters
    /// only. `decisions` = boundaries where the policy fired (would-have-fired
    /// in observe mode); `nudges` = injections actually made (0 in observe
    /// mode, ≤ decisions ≤ max_nudges).
    progress_updates: struct {
        schema_version: []const u8 = PROGRESS_UPDATES_SCHEMA_VERSION,
        /// Treatment-actuation witness: true when nudges could be injected.
        enforced: bool,
        silent_rounds_threshold: u32,
        min_silent_ms: u64,
        max_silent_rounds: u32,
        decisions: u8,
        nudges: u8,
        max_nudges: u8,
    },
    /// Terminal record of the stall gate (StallGate.lean): at most one per
    /// run, emitted whenever the gate was armed (enforced or observed).
    /// Counters only, no keys or tool names. `rounds` counts tool rounds in
    /// which something ran, of which `progress_rounds` returned something new.
    /// `decided_round` is the round of the decision (0 when `cause` is
    /// `none`). An enforced decision ended the run there. An observed one
    /// marks where it would have ended. `forgotten` counts remembered answers
    /// dropped because the model could no longer see them.
    stall_gate: struct {
        schema_version: []const u8 = STALL_GATE_SCHEMA_VERSION,
        /// Treatment-actuation witness: true when a decision ends the run.
        enforced: bool,
        repeat_rounds_threshold: u32,
        repeat_calls_threshold: u32,
        stale_rounds_threshold: u32,
        rounds: u32,
        progress_rounds: u32,
        max_stale_rounds: u32,
        max_repeats: u32,
        forgotten: u32,
        decisions: u8,
        max_decisions: u8,
        cause: StallCause,
        decided_round: u32,
    },
    /// Terminal record of the host check gate (CheckGate.lean): emitted once
    /// per run whenever the gate was armed (enforced or observed). `checks`
    /// counts host runs of the pinned command, `continuations` the runs that
    /// were sent back to work (always 0 in observe mode, never above
    /// `max_continuations`); the final verdict is the last one obtained.
    /// `unchecked_changes` = a delivery-capable action happened after the last
    /// check, so the final workspace was never checked (e.g. the run ended on
    /// its turn cap). `stop_hook_blocks` counts Stop-hook continuations.
    check_gate: struct {
        schema_version: []const u8 = CHECK_GATE_SCHEMA_VERSION,
        /// Treatment-actuation witness: true when continuations were possible.
        enforced: bool,
        /// SHA-256 of the pinned command bytes; the command itself stays out.
        command_sha256: [64]u8,
        checks: u8,
        continuations: u8,
        max_continuations: u8,
        final_verdict: CheckGateVerdict,
        final_passed: u32,
        final_total: u32,
        unchecked_changes: bool,
        stop_hook_blocks: u8,
    },
    /// Terminal record of the isolated verifier
    /// (doc/ISOLATED_VERIFIER_DESIGN.md §7): one per run whenever it was
    /// armed beside the check gate. Counts, verdicts, reasons and hashes only;
    /// the evidence text stays out. `tree_*` is the first 16 hex digits of the
    /// snapshot tree id **T** ("0" × 16 when the boundary was not reached).
    isolated_verifier: struct {
        schema_version: []const u8 = ISOLATED_VERIFIER_SCHEMA_VERSION,
        /// Treatment-actuation witness: true when a FAIL could continue the run.
        enforced: bool,
        boundaries: u8,
        spawns: u8,
        leads_rounds: u8,
        verdict_1: VerifierVerdict,
        reason_1: VerifierReason,
        tree_1: [16]u8,
        verdict_2: VerifierVerdict,
        reason_2: VerifierReason,
        tree_2: [16]u8,
        charter_sha256: [64]u8,
        same_model: bool,
        turns: u32,
        cost_microusd: u64,
        wall_ms: u64,
        probes_cited: u32,
        probes_matched: u32,
        lead_probes: u32,
        cleanup_complete: bool,
    },
    /// Terminal record of the learning turn (doc/LEARNING_TURN_DESIGN.md §6):
    /// one per run whenever it was armed. `decision` is the policy's answer at
    /// the terminal boundary (`none_unfinished` when the run never reached
    /// it); in observe mode a `distill` decision runs no pass (`passes` = 0).
    /// Counts only; lesson text and node ids stay out.
    learning_turn: struct {
        schema_version: []const u8 = LEARNING_TURN_SCHEMA_VERSION,
        /// Treatment-actuation witness: true when a pass could run.
        enforced: bool,
        grounding: LearningGrounding,
        decision: LearningDecision,
        passes: u8,
        distill_turns: u32,
        reconcile_turns: u32,
        lessons_accepted: u8,
        lessons_refused: u32,
        reconciled: u32,
        truncated: bool,
    },
    /// Terminal record of the test integrity obligation (TestIntegrity.lean):
    /// the suite as it was at run start compared with the end state. Counts
    /// only; paths stay out (the user-facing report carries them).
    test_integrity: struct {
        schema_version: []const u8 = TEST_INTEGRITY_SCHEMA_VERSION,
        /// Treatment-actuation witness: true when a message was possible.
        enforced: bool,
        coverage: TestIntegrityCoverage,
        scans: u32,
        nudges: u8,
        max_nudges: u8,
        outcome: TestIntegrityOutcome,
        /// Weakened files at the final scan, and the most at any scan.
        files_weakened: u32,
        files_weakened_peak: u32,
        removed_lines: u32,
        removed_assert_lines: u32,
        skip_markers_added: u32,
        deleted_files: u32,
        support_files_changed: u32,
        /// Most weakened files at a scan after the message that it did not name.
        post_nudge_new_files: u32,
        /// Existing test files a file tool changed that had no baseline (git
        /// ignores them, or they lie outside the repository): never messaged,
        /// but they taint a check-gate pass.
        unverified_files: u32,
        /// Some suite files were not compared (too many, too large).
        overflow: bool,
    },
    verification_final_gate: struct {
        schema_version: []const u8 = VERIFICATION_FINAL_GATE_SCHEMA_VERSION,
        /// True when the obligation was enforced (nudges possible); false in
        /// record-only observe mode. This is the treatment-actuation witness:
        /// an evaluation arm claiming enforcement must show it here.
        enforced: bool,
        mutations_occurred: bool,
        obligation_met: bool,
        nudges: u8,
        max_nudges: u8,
        /// v2 sensor tiers: canonical test-runner evidence vs validating
        /// re-observation of a mutated artifact. Together they explain HOW an
        /// obligation was satisfied instead of a bare met bit.
        tier1_verifications: u32,
        tier2_verifications: u32,
        /// v3 sensors(PO-V2 M4,observe):义务已闭合状态下的验证事件计数
        /// (freshness nudge 的橡皮图章面),与最终闭合靠的证据级
        /// (0=未闭合,1=tier1 测试命令,2=tier2 变更面重观察)。
        /// 无默认值:发射点必须显式赋值(within_root 恒 true 事故的教训)。
        redundant_verifications: u32,
        final_closure_tier: u8,
        /// Churn shadow counter: realized mutations that landed while the
        /// session was in a verified state.
        reopened_after_verification: u32,
        /// Negative evidence at session end: the last verification-shaped
        /// attempt after the final mutation failed.
        known_failing: bool,
    },
    /// A matched verify-only rule admitted a dispatch whose input or agent
    /// depth exceeds the rule's authored envelope. The envelope is a
    /// reasoning bound, not a safety verdict — enforcement here produced a
    /// reproducible false intervention — so overflow is reported, never
    /// blocked. Repeated overflows are the signal to re-author the rule.
    rule_bounds_overflow: struct {
        schema_version: []const u8 = RULE_BOUNDS_OVERFLOW_SCHEMA_VERSION,
        dispatch_id: []const u8,
        tool: []const u8,
        candidate_id: []const u8,
        input_bytes: u64,
        max_input_bytes: u64,
        agent_depth: u8,
        max_agent_depth: u8,
        project_sha256: [64]u8,
        bundle_sha256: [64]u8,
        bundle_revision: u64,
    },
    /// PO-V2 M2(observe-only):最近一次验证尝试失败之后,对测试分类文件的
    /// 已实现编辑。候选信号——不判定、不拦截;观察期先测底率与误报率
    /// (fstack-r2 两起同向事件:改断言迁就 bug 代码/迁就自己输出)。
    /// 隐私:只发路径哈希与布尔,不发原文。
    test_weakening_candidate: struct {
        schema_version: []const u8 = TEST_WEAKENING_SCHEMA_VERSION,
        dispatch_id: []const u8,
        path_sha256: [64]u8,
        tool: []const u8,
        assert_tokens_touched: bool,
        last_verification_failed: bool,
    },
    rule_coverage_gap: struct {
        schema_version: []const u8 = RULE_COVERAGE_GAP_SCHEMA_VERSION,
        dispatch_id: []const u8,
        tool: []const u8,
        effect_class: []const u8,
        project_sha256: [64]u8,
        bundle_sha256: [64]u8,
        bundle_revision: u64,
        active_rule_count: u32,
        /// Always zero when this event is emitted; kept explicit so a reader
        /// never has to infer the absence.
        matching_rule_count: u32 = 0,
    },
    rule_filter: struct {
        schema_version: []const u8 = RULE_FILTER_SCHEMA_VERSION,
        dispatch_id: []const u8,
        phase: FormalPhase,
        operation: RuleFilterOperation,
        project_sha256: [64]u8,
        bundle_sha256: [64]u8,
        bundle_revision: u64,
        kernel_sha256: [64]u8,
        active_rule_count: u32,
        checker_rule_count: u32,
        /// During exact-Edit recovery the source Write rule is deliberately
        /// retained despite its ordinary target mismatch. This is therefore a
        /// prune count, not the raw number of mismatching targets.
        statically_pruned_rule_count: u32,
        proof: []const u8 = "MetaCodesControl.ProjectRule.target_mismatch_admits_both",
    },
    formal_decision: struct {
        // This is an additive journal event with a separate schema. Reusing
        // the dispatch-v1 label made a new authority-bearing payload look like
        // an old observation record and obscured forward-compatibility audits.
        schema_version: []const u8 = FORMAL_SCHEMA_VERSION,
        dispatch_id: []const u8,
        phase: FormalPhase,
        actuation: FormalActuation = .enforced,
        file_target_state: FileTargetState = .unobserved,
        within_root: bool = true,
        result: FormalResult,
        candidate_id: [64]u8,
        project_sha256: [64]u8,
        bundle_sha256: [64]u8,
        bundle_revision: u64,
        kernel_sha256: [64]u8,
        request_sha256: [64]u8,
        /// Identity and cardinality of the physical checker process call.
        /// Single-request legacy events omit the identity and default to one;
        /// batch consumers deduplicate latency by this hash instead of
        /// incorrectly summing the same process time once per candidate.
        checker_call_sha256: ?[64]u8 = null,
        checker_verdict_sha256: ?[64]u8 = null,
        checker_batch_size: u32 = 1,
        verdict_sha256: ?[64]u8,
        checker_failure: ?[]const u8,
        checker_elapsed_ns: u64,
        checker_bytes: u64,
    },
    formal_decision_batch: struct {
        schema_version: []const u8 = FORMAL_BATCH_SCHEMA_VERSION,
        dispatch_id: []const u8,
        phase: FormalPhase,
        actuation: FormalActuation = .enforced,
        file_target_state: FileTargetState = .unobserved,
        within_root: bool = true,
        project_sha256: [64]u8,
        bundle_sha256: [64]u8,
        bundle_revision: u64,
        kernel_sha256: [64]u8,
        checker_call_sha256: [64]u8,
        checker_verdict_sha256: ?[64]u8,
        checker_batch_size: u32,
        checker_elapsed_ns: u64,
        checker_bytes: u64,
        decisions: []const FormalCandidateDecision,
    },
    dispatch_started: struct {
        schema_version: []const u8 = SCHEMA_VERSION,
        id: []const u8,
        requested_name: []const u8,
        dispatched_name: []const u8,
        origin: Origin,
        agent_depth: u8,
        input_bytes: usize,
        input_sha256: [64]u8,
        replay: execution_effect.ReplayPolicy = .never,
        file_target_state: FileTargetState = .unobserved,
        within_root: bool = true,
    },
    dispatch_finished: struct {
        schema_version: []const u8 = SCHEMA_VERSION,
        id: []const u8,
        requested_name: []const u8,
        dispatched_name: []const u8,
        origin: Origin,
        agent_depth: u8,
        outcome: Outcome,
        error_code: ?[]const u8,
        elapsed_ms: u64,
        result_present: bool,
        result_bytes: usize,
        result_sha256: [64]u8,
        effect: ?Effect,
        effect_valid: bool,
    },
};

/// The callback can be invoked concurrently by tool workers and speculative
/// prefetch. Implementations must synchronize their own state and consume all
/// borrowed slices before returning. `false` is a fail-closed control signal:
/// a rejected start prevents dispatch; a rejected finish poisons the run after
/// the already-observed real-world outcome.
pub const Sink = struct {
    ctx: *anyopaque,
    emitFn: *const fn (ctx: *anyopaque, event: Event) bool,
    /// Optional plaintext tap, called once per dispatch right after its
    /// `dispatch_finished` was accepted. Null for every serializing sink:
    /// see `DispatchTap`.
    tapFn: ?*const fn (ctx: *anyopaque, record: DispatchTap) void = null,

    pub fn emit(self: Sink, event: Event) bool {
        return self.emitFn(self.ctx, event);
    }

    pub fn tap(self: Sink, record: DispatchTap) void {
        if (self.tapFn) |f| f(self.ctx, record);
    }
};

/// The plaintext of one finished dispatch, for an in-process consumer that
/// must check what a tool actually ran rather than what a model says it ran
/// (the teamwork reviewer's evidence check, `teamwork/reviewer.zig`). It is
/// deliberately not an `Event`: journals serialize every event and keep only
/// commitments, while this carries the raw input and result bytes. Every
/// slice is borrowed for the duration of the call; the tap may run on a tool
/// worker thread and must synchronize its own state. It cannot veto anything.
pub const DispatchTap = struct {
    id: []const u8,
    dispatched_name: []const u8,
    origin: Origin,
    agent_depth: u8,
    outcome: Outcome,
    /// The input the tool implementation received.
    input: []const u8,
    /// The rendered result, when the tool produced one.
    result: ?[]const u8,
};

pub const BeforeContent = union(BeforeState) {
    missing,
    known: []const u8,
    unknown,
};

pub fn fileMutation(path: []const u8, before: BeforeContent, after: []const u8) Effect {
    var before_sha256 = [_]u8{'0'} ** 64;
    var before_bytes: usize = 0;
    const change: ChangeState = switch (before) {
        .missing => .changed,
        .unknown => .unknown,
        .known => |bytes| blk: {
            before_sha256 = sha256Hex(bytes);
            before_bytes = bytes.len;
            break :blk if (std.mem.eql(u8, bytes, after)) .unchanged else .changed;
        },
    };
    return .{ .file_mutation_v1 = .{
        .path_sha256 = sha256Hex(path),
        .before_state = std.meta.activeTag(before),
        .before_sha256 = before_sha256,
        .after_sha256 = sha256Hex(after),
        .before_bytes = before_bytes,
        .after_bytes = after.len,
        .change = change,
    } };
}

pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "tool observation: file mutation evidence preserves unknown pre-state" {
    const created = fileMutation("/private/a", .missing, "new").file_mutation_v1;
    try std.testing.expect(created.before_state == .missing);
    try std.testing.expect(created.change == .changed);
    try std.testing.expectEqual(@as(usize, 3), created.after_bytes);

    const unchanged = fileMutation("/private/a", .{ .known = "same" }, "same").file_mutation_v1;
    try std.testing.expect(unchanged.before_state == .known);
    try std.testing.expect(unchanged.change == .unchanged);
    try std.testing.expectEqualSlices(u8, &unchanged.before_sha256, &unchanged.after_sha256);

    const unknown = fileMutation("/private/a", .unknown, "new").file_mutation_v1;
    try std.testing.expect(unknown.before_state == .unknown);
    try std.testing.expect(unknown.change == .unknown);
}

test "tool observation: effect slot rejects ambiguous double publication" {
    var slot = EffectSlot{};
    slot.record(fileMutation("/a", .missing, "one"));
    slot.record(fileMutation("/a", .missing, "two"));
    try std.testing.expect(slot.effect != null);
    try std.testing.expect(!slot.valid);
}
