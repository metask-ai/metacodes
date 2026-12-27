//! host-run 裁决:收尾时 host 进程亲自执行**开工即钉住**的检查命令,把
//! (exit code, 输出) 经 verdict codec(raw 兜底)解析成 outcome 行直接入库。
//!
//! 权威内化的核心:模型无权改写命令、无权解读输出——"概念上已验证"绕不过
//! 一次 host 亲手跑的检查。诚实半边:检查涉及的文件若在本次运行被改动,
//! 行降级 host_run_tainted(机械检测,git status 交集),溯源策略
//! (Lean VerdictProvenance)保证污染行在同分下绝不压过干净行。
//!
//! 钉住协议:METACODES_HOST_CHECK 在进程启动时读取并**内容哈希固定**;
//! 收尾执行前重读环境比对哈希,不匹配即拒跑(fail-closed,防运行期被
//! 篡改——模型工具面能 export 环境变量的话就是攻击面)。

const std = @import("std");
const verdict = @import("verdict.zig");
const kg_client_mod = @import("../kg/client.zig");
const self_evolution = @import("self_evolution.zig");
const check_gate = @import("check_gate.zig");
const learning_turn = @import("learning_turn.zig");
const isolated_verifier = @import("isolated_verifier.zig");
const log = @import("metacodes-base").util.log;
const platform_paths = @import("platform").paths;
const GitConfinement = @import("../sandbox/git_confinement.zig").GitConfinement;

pub const CHECK_ENV = "METACODES_HOST_CHECK";
pub const MAX_OUTPUT_BYTES: usize = 256 * 1024;
pub const TIMEOUT_MS: u32 = 180_000;

/// 开工钉住:命令 + 内容哈希。启动期调用一次,收尾执行时比对。
pub const Pin = struct {
    command: [512]u8 = undefined,
    command_len: usize = 0,
    sha256: [32]u8 = undefined,

    pub fn fromEnv() ?Pin {
        var pin = Pin{};
        const cmd = switch (platform_paths.envRaw(CHECK_ENV, &pin.command)) {
            .value => |value| value,
            .unset, .empty, .too_long => return null,
        };
        pin.command_len = cmd.len;
        std.crypto.hash.sha2.Sha256.hash(cmd, &pin.sha256, .{});
        return pin;
    }

    pub fn commandSlice(self: *const Pin) []const u8 {
        return self.command[0..self.command_len];
    }

    /// 收尾校验:环境里的命令仍与钉住哈希一致。不一致 → 拒跑(fail-closed)。
    pub fn stillIntact(self: *const Pin) bool {
        var buf: [512]u8 = undefined;
        const cmd: []const u8 = switch (platform_paths.envRaw(CHECK_ENV, &buf)) {
            .value => |value| value,
            .empty => "",
            .unset, .too_long => return false,
        };
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(cmd, &digest, .{});
        return std.mem.eql(u8, &digest, &self.sha256);
    }
};

/// The end-of-run verdict source of a print-mode learning turn is armed:
/// self-evolution on, a pinnable check, and a task hint (`runAndIngest` runs
/// nothing without one). `main.resolveLearningTurn` refuses the learning flags
/// when neither this nor the check gate is armed.
pub fn endOfRunArmedFromEnv() bool {
    if (!self_evolution.enabledFromEnv()) return false;
    if (Pin.fromEnv() == null) return false;
    var hint: [200]u8 = undefined;
    return platform_paths.envRaw(learning_turn.TASK_HINT_ENV, &hint) == .value;
}

/// What the end-of-run check established, for the end-of-run learning turn
/// (`learning_end_of_run.zig`): the grounding and the verdict rendered the way
/// the in-run learning turn quotes a check-gate verdict.
pub const Evidence = struct {
    /// `unchecked` until the check runs; `unavailable` when it was refused
    /// (pin mismatch) or produced no verdict.
    grounding: learning_turn.Grounding = .unchecked,
    /// Owned; null unless the check produced a verdict.
    verdict_text: ?[]u8 = null,

    pub fn deinit(self: *Evidence, allocator: std.mem.Allocator) void {
        if (self.verdict_text) |text| allocator.free(text);
        self.verdict_text = null;
    }
};

pub const Summary = struct {
    passed: u32,
    total: u32,
    tainted: bool,
    ingested: usize,
};

fn workspaceGit(allocator: std.mem.Allocator, args: []const []const u8, confinement: GitConfinement) ?[]u8 {
    const out = confinement.walk(allocator, ".", args, .whole_repository, .{ .timeout_ms = TIMEOUT_MS, .max_bytes = MAX_OUTPUT_BYTES, .lookup = .session_path }, null) catch return null;
    allocator.free(out.stderr);
    return out.stdout;
}

fn runShell(allocator: std.mem.Allocator, command: []const u8) ?struct { output: []u8, exit_code: i64 } {
    const common = @import("metacodes-guard").tools.common;
    const cmd_z = allocator.dupeZ(u8, command) catch return null;
    defer allocator.free(cmd_z);
    const argv = [_]?[*:0]const u8{ "/bin/sh", "-c", cmd_z.ptr, null };
    const result = common.spawnCaptureWithStderrTimed(&argv, allocator, null, TIMEOUT_MS, null, MAX_OUTPUT_BYTES, null) catch return null;
    defer allocator.free(result.stderr);
    // stderr 并入 stdout 尾部(pytest 摘要走 stdout,编译器/rust 走 stderr;
    // raw 兜底需要两者)。
    var merged = std.array_list.Managed(u8).init(allocator);
    merged.appendSlice(result.stdout) catch {
        allocator.free(result.stdout);
        return null;
    };
    allocator.free(result.stdout);
    if (result.stderr.len > 0) {
        merged.appendSlice("\n") catch {};
        merged.appendSlice(result.stderr) catch {};
    }
    const output = merged.toOwnedSlice() catch return null;
    return .{ .output = output, .exit_code = result.exit_code };
}

/// 收尾执行:跑钉住检查 → 解析 → 污染检测 → git 工件 → 合成行 → 入库。
/// 任何一步失败降级为 null(绝不放倒 Run;host 裁决是增强不是门)。
pub fn runAndIngest(
    allocator: std.mem.Allocator,
    kg: *kg_client_mod.KgClient,
    pin: *const Pin,
    task_hint: []const u8,
    final_note: []const u8,
    attempt_seed_ns: u64,
) ?Summary {
    return runAndIngestWithEvidence(allocator, kg, pin, task_hint, final_note, attempt_seed_ns, null);
}

/// `runAndIngest` that also fills `evidence` for the end-of-run learning
/// turn. The verdict classes are the check gate's: exit 126/127 (the shell
/// could not run the command) and an unparseable run are `unavailable`; a pass
/// is exit 0 with no failing result; the git-status taint rule wins over both.
pub fn runAndIngestWithEvidence(
    allocator: std.mem.Allocator,
    kg: *kg_client_mod.KgClient,
    pin: *const Pin,
    task_hint: []const u8,
    final_note: []const u8,
    attempt_seed_ns: u64,
    evidence: ?*Evidence,
) ?Summary {
    return runAndIngestVerified(allocator, kg, pin, task_hint, final_note, attempt_seed_ns, evidence, null, .{});
}

/// The end-of-run isolated verifier (doc/ISOLATED_VERIFIER_DESIGN.md §3.4):
/// after a green, untainted pinned check, one verifier spawn on a snapshot of
/// `repo`. It annotates the `host_run` row only (there is no conversation to
/// continue, so no leads round). Enforce writes the qualifier; observe only
/// logs it, so the next attempt's selector sees the same rows as without it.
pub const EndOfRunVerifier = struct {
    mode: isolated_verifier.Mode,
    deps: isolated_verifier.Deps,
    /// The run's prompt, verbatim.
    task_statement: []const u8,
    /// The workspace the check ran in.
    repo: []const u8,
    model: ?[]const u8 = null,
};

/// What the row carries for a verifier result, if anything.
pub const RowQualifier = struct {
    verifier: ?verdict.VerifierQualifier = null,
    /// Owned by the caller's allocator when non-empty.
    tree: []u8 = &.{},
};

/// Run the end-of-run verifier when the pinned verdict is a clean pass.
/// Never fails the caller: an allocation failure is `unavailable`.
pub fn verifyForRow(allocator: std.mem.Allocator, v: *const EndOfRunVerifier, command: []const u8, passed: u32, total: u32) RowQualifier {
    var result = isolated_verifier.verify(allocator, v.deps, .{
        .task_statement = v.task_statement,
        .workspace = .{ .git = .{ .repo = v.repo } },
        .pinned_check = .{ .command = command, .passed = passed, .total = total },
        .model = v.model,
    }) catch return .{ .verifier = .unavailable };
    defer result.deinit();
    const q = result.qualifier();
    log.warn("verdict", "end-of-run verifier {s} mode={s} tree={s}", .{ @tagName(q), @tagName(v.mode), result.record.tree });
    if (v.mode != .enforce) return .{};
    return .{ .verifier = q, .tree = allocator.dupe(u8, result.record.tree) catch &.{} };
}

pub fn runAndIngestVerified(
    allocator: std.mem.Allocator,
    kg: *kg_client_mod.KgClient,
    pin: *const Pin,
    task_hint: []const u8,
    final_note: []const u8,
    attempt_seed_ns: u64,
    evidence: ?*Evidence,
    verifier: ?*const EndOfRunVerifier,
    confinement: GitConfinement,
) ?Summary {
    if (task_hint.len == 0 or task_hint.len > 200) return null;
    if (evidence) |e| e.grounding = .unavailable;
    if (!pin.stillIntact()) {
        log.warn("verdict", "host check pin mismatch — refusing to execute (fail-closed)", .{});
        return null;
    }
    const run = runShell(allocator, pin.commandSlice()) orelse return null;
    defer allocator.free(run.output);
    var parsed = verdict.parseAuto(allocator, run.output, run.exit_code) catch return null;
    defer parsed.deinit();

    // 污染检测 + 工件(best-effort;git 不在或非仓库 → 空)。
    var tainted = false;
    if (workspaceGit(allocator, &.{ "status", "--porcelain" }, confinement)) |status| {
        defer allocator.free(status);
        tainted = verdict.taintedByWorkspaceEdits(&parsed, status);
    }
    if (confinement.changedHidden(allocator, ".", null)) |changed| {
        if (changed) |paths| {
            defer allocator.free(paths);
            tainted = true;
            if (@import("check_gate.zig").hiddenChangeText(allocator, paths)) |text| {
                defer allocator.free(text);
                log.warn("verdict", "{s}", .{text});
            } else |_| {}
        }
    } else |_| tainted = true;
    if (evidence) |e| captureEvidence(allocator, e, pin.commandSlice(), run.output, run.exit_code, &parsed, tainted);
    var artifact: []u8 = &.{};
    defer if (artifact.len > 0) allocator.free(artifact);
    if (workspaceGit(allocator, &.{ "diff", "HEAD" }, confinement)) |diff| {
        defer allocator.free(diff);
        artifact = verdict.extractNewFileArtifact(allocator, diff) catch &.{};
    }

    var attempt_buffer: [32]u8 = undefined;
    const attempt_key = std.fmt.bufPrint(&attempt_buffer, "host{x:0>16}", .{attempt_seed_ns}) catch return null;
    const provenance: verdict.Provenance = if (tainted) .host_run_tainted else .host_run;
    // Only a green, untainted pinned check is audited (§5.1); the verifier
    // can then only demote the row (§4).
    var qualifier = RowQualifier{};
    defer if (qualifier.tree.len > 0) allocator.free(qualifier.tree);
    if (verifier) |v| if (cleanPass(run.exit_code, &parsed, tainted)) {
        qualifier = verifyForRow(allocator, v, pin.commandSlice(), parsed.passed, parsed.total);
    };
    const json = verdict.composeOutcomesJson(allocator, &parsed, .{
        .task = task_hint,
        .attempt_key = attempt_key,
        .provenance = provenance,
        .final_note = final_note,
        .best_artifact = artifact,
        .verifier = qualifier.verifier,
        .verifier_tree = qualifier.tree,
    }) catch return null;
    defer allocator.free(json);
    const ingested = self_evolution.ingestOutcomesFromText(allocator, kg, json);
    log.warn("verdict", "host check verdict: {d}/{d} passed prov={s} ingested={d}", .{
        parsed.passed, parsed.total, @tagName(provenance), ingested,
    });
    return .{ .passed = parsed.passed, .total = parsed.total, .tainted = tainted, .ingested = ingested };
}

/// The check gate's `passed` class for an end-of-run check.
fn cleanPass(exit_code: i64, parsed: *const verdict.ParseOutcome, tainted: bool) bool {
    if (tainted or exit_code != 0) return false;
    for (parsed.results) |result| {
        if (result.kind == .failed) return false;
    }
    return true;
}

fn captureEvidence(
    allocator: std.mem.Allocator,
    evidence: *Evidence,
    command: []const u8,
    output: []u8,
    exit_code: i64,
    parsed: *const verdict.ParseOutcome,
    tainted: bool,
) void {
    var any_failed = false;
    for (parsed.results) |result| {
        if (result.kind == .failed) any_failed = true;
    }
    const code: i32 = std.math.cast(i32, exit_code) orelse -1;
    const grounded: check_gate.Verdict = if (code == 126 or code == 127)
        .unavailable
    else if (tainted)
        .tainted
    else if (code == 0 and !any_failed)
        .passed
    else
        .failed;
    // A borrowed view: the caller owns `output` and `parsed`, so this value
    // is never deinit'ed.
    const view = check_gate.Outcome{
        .verdict = grounded,
        .exit_code = code,
        .passed = parsed.passed,
        .total = parsed.total,
        .output = output,
        .parsed = parsed.*,
    };
    evidence.grounding = learning_turn.groundingOf(grounded);
    if (grounded == .unavailable) return;
    evidence.deinit(allocator);
    evidence.verdict_text = learning_turn.renderVerdict(allocator, command, &view) catch null;
}

// ── 测试 ─────────────────────────────────────────────────────────────

test "pin: content hash fixed at start, mismatch refuses (fail-closed)" {
    const ppaths = @import("platform").paths;
    ppaths.setEnv(CHECK_ENV, "pytest -q");
    var pin = Pin.fromEnv() orelse return error.TestExpectedPin;
    try std.testing.expect(pin.stillIntact());
    ppaths.setEnv(CHECK_ENV, "echo tampered");
    try std.testing.expect(!pin.stillIntact());
    ppaths.unsetEnv(CHECK_ENV);
    try std.testing.expect(!pin.stillIntact());
}
