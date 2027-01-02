//! Task* 工具族：共享一份 args 解析 + 序列化代码，5 个 execute 函数分别注册。
//!
//! 5 件套：
//! - TaskCreate(subject, description, active_form?) → `{task:{id,subject}}`
//! - TaskGet(taskId) → 完整 Task JSON
//! - TaskList() → `[{id,subject,status,owner?,blockedBy}]`
//! - TaskUpdate(taskId, status?|subject?|description?|active_form?|owner?|addBlocks?|addBlockedBy?) → `{ok:true}`
//!   (关闭任务时另附 `still_in_progress`:其它仍为进行中的任务,见 appendStillInProgress)
//! - TaskStop(taskId) → 等价于 TaskUpdate(taskId, status=completed)
//!
//! 所有工具都需要 ctx.tasks 非空；未挂载返 error.TaskStoreUnavailable。

const std = @import("std");
const ToolContext = @import("context.zig").ToolContext;
const task_store = @import("../core/task_store.zig");
const task_verification = @import("../core/task_verification.zig");
const TaskStatus = task_store.TaskStatus;
const Task = task_store.Task;
const util_json = @import("metacodes-base").util.json;
const utf8 = @import("metacodes-base").util.utf8;
const common = @import("metacodes-guard").tools.common;
const log = @import("metacodes-base").util.log;
const KgClient = @import("../kg/client.zig").KgClient;
const task_evidence = @import("../core/task_evidence.zig");
const execution_knowledge = @import("../kg/execution_knowledge.zig");

const TASK_PACKET_LIMIT: usize = 12;
const TASK_PACKET_MAX_CHARS: usize = 8_000;
const MAX_PROJECTION_CANDIDATES: usize = 128;

fn kgAgentIdent(ctx: *const ToolContext) []const u8 {
    return ctx.kg_agent_ident orelse ctx.agent_ident.asSlice();
}

/// Append a trusted same-version TinyKG JSON envelope as a nested value.
/// Failure is represented by the caller; never pretend a title-only TaskGet
/// is a complete recovery packet.
fn appendTaskPacketField(
    ctx: *const ToolContext,
    kg: *KgClient,
    task_node: u64,
    out: *std.ArrayList(u8),
) !bool {
    const packet = kg.taskPacketMeta(task_node, TASK_PACKET_LIMIT, TASK_PACKET_MAX_CHARS) catch return false;
    defer kg.allocator.free(packet);
    try out.appendSlice(ctx.allocator, ",\"task_packet\":");
    try out.appendSlice(ctx.allocator, packet);
    return true;
}

/// U6 A2:任务 DAG frontier 变更 → 经 event_reporter 发 tasks_changed 信号(默认轻量
/// invalidated,UI 重拉 frontier)。无 reporter(headless/子 agent/单测)→ no-op。在每个
/// **成功 mutation** 出口调(create/update/status/delete/stop-todo)。best-effort 不阻塞工具。
fn noteTasksChanged(ctx: *const ToolContext) void {
    if (ctx.event_reporter) |r| r.tasksChanged(.invalidated);
}

const ProjectionReport = struct {
    explicit: usize = 0,
    observed: usize = 0,
    projected: usize = 0,
    failed: usize = 0,
    dropped: usize = 0,
    retained: usize = 0,

    fn partial(self: ProjectionReport) bool {
        return self.failed != 0 or self.dropped != 0 or self.retained != 0;
    }
};

const ProjectionCandidate = struct {
    relation: execution_knowledge.Relation,
    value: []const u8,
    /// Explicit values come from extractStringArray and stay owned here.
    /// Observed values borrow the ledger snapshot until this function returns.
    owned: ?[]const u8 = null,
};

fn candidateExists(candidates: []const ProjectionCandidate, relation: execution_knowledge.Relation, value: []const u8) bool {
    for (candidates) |candidate| {
        if (candidate.relation == relation and std.mem.eql(u8, candidate.value, value)) return true;
    }
    return false;
}

fn validProjectionLabel(value: []const u8) bool {
    if (value.len == 0 or value.len > execution_knowledge.MAX_LABEL_BYTES) return false;
    for (value) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return std.unicode.utf8ValidateSlice(value);
}

/// Task closure is the ontology crystallization point. Explicit model facts
/// and bounded host-observed execution facts are merged and deduplicated, then
/// projected as tentative edges for later human confirm/correct. Closure stays
/// authoritative even if this derived write is partial, but failures and
/// retained facts are returned to the model instead of disappearing in logs.
fn writeClosureProjection(ctx: *const ToolContext, kg: *KgClient, task_node: u64, args: []const u8) ProjectionReport {
    const Field = struct { field: []const u8, relation: execution_knowledge.Relation };
    const fields = [_]Field{
        .{ .field = "acts_on", .relation = .acts_on },
        .{ .field = "uses", .relation = .uses },
        .{ .field = "produces", .relation = .produces },
    };
    var report = ProjectionReport{};
    var candidates: std.ArrayList(ProjectionCandidate) = .empty;
    defer {
        for (candidates.items) |candidate| if (candidate.owned) |owned| ctx.allocator.free(owned);
        candidates.deinit(ctx.allocator);
    }

    // Explicit fields remain supported as useful model assertions, but they no
    // longer constitute the only evidence source.
    for (fields) |field| {
        const maybe_items = extractStringArray(ctx.allocator, args, field.field) catch {
            report.failed +|= 1;
            continue;
        };
        const items = maybe_items orelse continue;
        defer ctx.allocator.free(items);
        for (items) |raw| {
            const value = std.mem.trim(u8, raw, " \t\r\n");
            if (!validProjectionLabel(value) or candidateExists(candidates.items, field.relation, value)) {
                ctx.allocator.free(raw);
                if (!validProjectionLabel(value)) report.dropped +|= 1;
                continue;
            }
            if (candidates.items.len >= MAX_PROJECTION_CANDIDATES) {
                ctx.allocator.free(raw);
                report.dropped +|= 1;
                continue;
            }
            candidates.append(ctx.allocator, .{
                .relation = field.relation,
                .value = value,
                .owned = raw,
            }) catch {
                ctx.allocator.free(raw);
                report.failed +|= 1;
                continue;
            };
            report.explicit +|= 1;
        }
    }

    var snapshot = kg.executionKnowledgeSnapshot(ctx.allocator, task_node) catch {
        report.observed = kg.pendingExecutionFacts(task_node);
        report.failed +|= report.observed;
        report.retained = report.observed;
        return report;
    };
    defer snapshot.deinit(ctx.allocator);
    report.observed = snapshot.facts.len;
    report.dropped +|= snapshot.dropped;
    for (snapshot.facts) |fact| {
        if (candidateExists(candidates.items, fact.relation, fact.value)) continue;
        if (candidates.items.len >= MAX_PROJECTION_CANDIDATES) {
            // The canonical ledger fact remains retained for a terminal retry.
            report.failed +|= 1;
            continue;
        }
        candidates.append(ctx.allocator, .{
            .relation = fact.relation,
            .value = fact.value,
        }) catch {
            // The ledger still owns the canonical fact, so this is observable
            // retryable work rather than silent loss.
            report.failed +|= 1;
        };
    }

    for (candidates.items) |candidate| {
        const concept = kg.ensureConcept(candidate.value) catch |e| {
            log.warn("kg", "closure projection ensureConcept({s}) failed: {s}", .{ candidate.value, @errorName(e) });
            report.failed +|= 1;
            continue;
        };
        kg.addRefEdge(task_node, candidate.relation.label(), concept, false) catch |e| {
            log.warn("kg", "closure projection {s}→{d} failed: {s}", .{ candidate.relation.label(), concept, @errorName(e) });
            report.failed +|= 1;
            continue;
        };
        report.projected +|= 1;
        // This also clears an observed fact that was duplicated by an explicit
        // model field. Failed projections remain available for terminal retry.
        _ = kg.acknowledgeExecutionFact(task_node, candidate.relation, candidate.value);
    }
    report.retained = kg.pendingExecutionFacts(task_node);
    if (report.projected != 0) kg.notePendingRefTask(task_node);
    return report;
}

fn appendProjectionReport(ctx: *const ToolContext, out: *std.ArrayList(u8), report: ProjectionReport) !void {
    const encoded = try std.fmt.allocPrint(
        ctx.allocator,
        ",\"knowledge_projection\":{{\"explicit\":{d},\"observed\":{d},\"projected\":{d},\"failed\":{d},\"dropped\":{d},\"retained\":{d},\"partial\":{s},\"retryable\":{s}}}",
        .{ report.explicit, report.observed, report.projected, report.failed, report.dropped, report.retained, if (report.partial()) "true" else "false", if (report.retained != 0) "true" else "false" },
    );
    defer ctx.allocator.free(encoded);
    try out.appendSlice(ctx.allocator, encoded);
}

fn requireStore(ctx: *const ToolContext) !*task_store.TaskStore {
    return ctx.tasks orelse return error.TaskStoreUnavailable;
}

// ------------------ 参数抽取 helpers ------------------
// JSON 入参，工具 args 已由 client.zig 累积成完整 UTF-8。这里只做"找字段"，不做 strict schema。
//
// 三类 helper：
//   extractString / extractStringOrError —— 返回 raw slice，借 args 底层内存，
//     仅用于 enum 等"保证带引号且无转义"的字段（status）。
//   extractIdOrError —— id 类字段（taskId），容忍裸数字（模型常发 "taskId":1 非 "1"）。
//   extractUnescaped / extractUnescapedOrError —— 返回 owned bytes，已 JSON-unescape，
//     用于模型可能塞 \n \" 的文本字段（subject、description、activeForm、owner）。
//     调用方负责 free。

/// 把 field 名映射到具名 error(对齐 Bash=MissingCommand 约定),让 agent_loop 的
/// "{tool} failed with MissingSubject" 现场告诉模型缺哪个字段,而非笼统 MissingField
/// (模型据此原地空参重试,见 e2e Task/TaskCreate input={} 风暴)。
fn missingFieldError(field: []const u8) anyerror {
    if (std.mem.eql(u8, field, "subject")) return error.MissingSubject;
    if (std.mem.eql(u8, field, "taskId")) return error.MissingTaskId;
    if (std.mem.eql(u8, field, "description")) return error.MissingDescription;
    if (std.mem.eql(u8, field, "status")) return error.MissingStatus;
    return error.MissingField;
}

fn extractString(args: []const u8, field: []const u8) !?[]const u8 {
    return util_json.topLevelStringField(args, field);
}

fn extractStringOrError(args: []const u8, field: []const u8) ![]const u8 {
    return util_json.topLevelStringField(args, field) orelse return missingFieldError(field);
}

/// 取 id 类字段(taskId),**容忍裸数字**:模型常把数字 id 发成 `"taskId":1` 而非 `"1"`
/// (实测:TaskCreate 返 id="1" 后模型调 TaskUpdate 发 `"taskId":1` → 旧版误报 MissingTaskId)。
/// id 永不含 JSON 转义(序列号/slug),故借 raw slice 即可,无需 unescape。
fn extractIdOrError(args: []const u8, field: []const u8) ![]const u8 {
    return util_json.topLevelStringOrNumberField(args, field) orelse return missingFieldError(field);
}

fn extractUnescaped(allocator: std.mem.Allocator, args: []const u8, field: []const u8) !?[]u8 {
    const raw = util_json.topLevelStringField(args, field) orelse return null;
    return try util_json.unescapeString(raw, allocator);
}

fn extractUnescapedOrError(allocator: std.mem.Allocator, args: []const u8, field: []const u8) ![]u8 {
    const raw = util_json.topLevelStringField(args, field) orelse return missingFieldError(field);
    return try util_json.unescapeString(raw, allocator);
}

// ------------------ JSON 输出 helpers ------------------

fn writeString(dst: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try util_json.serializeString(s, dst, allocator);
}

fn writeTaskJson(
    dst: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    t: *const Task,
    full: bool,
) !void {
    try dst.append(allocator, '{');
    try dst.appendSlice(allocator, "\"id\":");
    try writeString(dst, allocator, t.id);
    try dst.appendSlice(allocator, ",\"subject\":");
    try writeString(dst, allocator, t.subject);
    try dst.appendSlice(allocator, ",\"status\":");
    try writeString(dst, allocator, t.status.toString());

    if (t.owner) |o| {
        try dst.appendSlice(allocator, ",\"owner\":");
        try writeString(dst, allocator, o);
    }

    if (full) {
        try dst.appendSlice(allocator, ",\"description\":");
        try writeString(dst, allocator, t.description);
        if (t.active_form) |af| {
            try dst.appendSlice(allocator, ",\"activeForm\":");
            try writeString(dst, allocator, af);
        }
        try dst.appendSlice(allocator, ",\"blocks\":[");
        for (t.blocks.items, 0..) |b, i| {
            if (i > 0) try dst.append(allocator, ',');
            try writeString(dst, allocator, b);
        }
        try dst.appendSlice(allocator, "],\"blockedBy\":[");
        for (t.blocked_by.items, 0..) |b, i| {
            if (i > 0) try dst.append(allocator, ',');
            try writeString(dst, allocator, b);
        }
        try dst.append(allocator, ']');
    } else {
        // list 视图里 blockedBy 影响可调度性，一并返
        try dst.appendSlice(allocator, ",\"blockedBy\":[");
        for (t.blocked_by.items, 0..) |b, i| {
            if (i > 0) try dst.append(allocator, ',');
            try writeString(dst, allocator, b);
        }
        try dst.append(allocator, ']');
    }
    try dst.append(allocator, '}');
}

// ============================================================================
// Verification
// ============================================================================

fn verificationArgument(ctx: *const ToolContext, allocator: std.mem.Allocator, args: []const u8) !?task_verification.Parsed {
    if (!ctx.preview.task_verification) return null;
    const verification = (task_verification.fromArguments(allocator, args) catch |err| {
        common.setErrorDetail(ctx.error_detail, ctx.allocator, "{s}", .{task_verification.explain(err)});
        return err;
    }) orelse return null;
    if (verificationMode(ctx) != .unavailable) {
        errdefer verification.deinit();
        const store = try requireStore(ctx);
        try store.verification_runs.declareCheck(store.allocator, verification.value.command);
        return verification;
    }
    verification.deinit();
    common.setErrorDetail(ctx.error_detail, ctx.allocator, "a verification needs Bash to run its command, and Bash is not available here. Leave verification out", .{});
    return error.VerificationUnavailable;
}

fn taskTextWith(allocator: std.mem.Allocator, body: []const u8, replacement: ?task_verification.Parsed, stored: ?[]const u8) ![]u8 {
    const body_only = task_verification.TaskText.split(body).body;
    if (replacement) |verification| {
        const encoded = try task_verification.encode(allocator, verification.value);
        defer allocator.free(encoded);
        return task_verification.joinText(allocator, body_only, encoded);
    }
    if (stored) |encoded| return task_verification.joinText(allocator, body_only, encoded);
    return allocator.dupe(u8, body);
}

fn revisedDescription(
    ctx: *const ToolContext,
    store: *task_store.TaskStore,
    id: []const u8,
    description: ?[]const u8,
    verification: ?task_verification.Parsed,
) !?[]u8 {
    if (description == null and verification == null) return null;
    try store.loadFromMirror();
    const task = store.get(id) orelse return error.TaskNotFound;
    const current = task_verification.TaskText.split(task.description);
    return try taskTextWith(ctx.allocator, description orelse current.body, verification, current.encoded);
}

const VerificationMode = enum { off, enforced, unavailable };

fn verificationMode(ctx: *const ToolContext) VerificationMode {
    if (!ctx.preview.task_verification) return .off;
    const menu = ctx.request_tools orelse return .off;
    return if (ctx.tasks != null and menu.advertises("Bash")) .enforced else .unavailable;
}

const PassedVerification = struct {
    verification: task_verification.Parsed,
    output: []const u8,
};

fn requirePassedVerification(ctx: *const ToolContext, id: []const u8, task_text: []const u8) !?PassedVerification {
    const split = task_verification.TaskText.split(task_text);
    switch (verificationMode(ctx)) {
        .enforced => {},
        .off => return null,
        .unavailable => {
            if (split.encoded == null) return null;
            common.setErrorDetail(ctx.error_detail, ctx.allocator, "task {s} stays open: its verification command needs Bash, which is not available here. Report the result to an agent that has Bash and let it complete the task", .{id});
            return error.TaskNotVerified;
        },
    }
    const verification = (split.verification(ctx.allocator) catch null) orelse {
        common.setErrorDetail(ctx.error_detail, ctx.allocator, "task {s} stays open: it has no verification. Set one with TaskUpdate(taskId, verification: {{criteria, command}}), run that command with Bash, then complete the task in a later turn. A task that is no longer needed is marked deleted (failed for kg-* tasks), not completed", .{id});
        return error.TaskNotVerified;
    };
    errdefer verification.deinit();
    const command = verification.value.command;
    const store = ctx.tasks.?;
    try store.verification_runs.declareCheck(store.allocator, command);
    const state = store.verification_runs.latest(command) orelse {
        common.setErrorDetail(ctx.error_detail, ctx.allocator, "task {s} stays open: its verification has not run in this session since the last file change. Run exactly this command with Bash, then complete the task in a later turn: {s}\nIf this is no longer the right check, replace it with TaskUpdate(verification) first", .{ id, command });
        return error.TaskNotVerified;
    };
    switch (state) {
        .running => |job_id| {
            common.setErrorDetail(ctx.error_detail, ctx.allocator, "task {s} stays open: its verification is still running as background job {s}. Read it with BashOutput until it has exited, then complete the task in a later turn", .{ id, job_id });
            return error.TaskNotVerified;
        },
        .exited => |exit| {
            if (exit.code == 0) return .{ .verification = verification, .output = exit.output };
            common.setErrorDetail(ctx.error_detail, ctx.allocator, "task {s} stays open: its verification exited with code {d}. Passing means: {s}\nFix the work and run it again: {s}\nIf the check itself is wrong, replace it with TaskUpdate(verification) and run the new command", .{ id, exit.code, verification.value.criteria, command });
            return error.TaskNotVerified;
        },
    }
}

fn verifiedConclusion(ctx: *const ToolContext, kg: *KgClient, node_id: u64, conclusion: []const u8) ![]u8 {
    if (verificationMode(ctx) == .off) return ctx.allocator.dupe(u8, conclusion);
    const text = kg.fetchNodeText(node_id) catch return error.TaskNotFound;
    defer kg.allocator.free(text);
    var idbuf: [24]u8 = undefined;
    const id = std.fmt.bufPrint(&idbuf, "kg-{d}", .{node_id}) catch unreachable;
    const passed = (try requirePassedVerification(ctx, id, text)) orelse return ctx.allocator.dupe(u8, conclusion);
    defer passed.verification.deinit();
    const sanitized_output = try task_verification.sanitizeOutput(ctx.allocator, passed.output);
    defer ctx.allocator.free(sanitized_output);
    return std.fmt.allocPrint(ctx.allocator, "{s}\ncriteria: {s}\ncommand: {s}\nexit code: 0\noutput: {s}", .{
        conclusion,
        passed.verification.value.criteria,
        passed.verification.value.command,
        sanitized_output,
    });
}

fn requireSessionTaskVerified(ctx: *const ToolContext, store: *task_store.TaskStore, id: []const u8) !void {
    try store.loadFromMirror();
    const task = store.get(id) orelse return error.TaskNotFound;
    const passed = (try requirePassedVerification(ctx, id, task.description)) orelse return;
    passed.verification.deinit();
}

// ============================================================================
// TaskCreate
// ============================================================================

const MAX_TASK_OBJECTS: usize = 200;

pub fn executeCreate(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    _ = try requireStore(ctx);

    const subject = try extractUnescapedOrError(ctx.allocator, args, "subject");
    defer ctx.allocator.free(subject);
    // description 必填(对齐 cc TaskCreateTool 的 z.string() + schema required)。
    // 缺字段返具名 MissingDescription(不再 orelse "" 静默吞掉,与 schema 声明一致)。
    const plain_description = try extractUnescapedOrError(ctx.allocator, args, "description");
    defer ctx.allocator.free(plain_description);
    const verification = try verificationArgument(ctx, ctx.allocator, args);
    defer if (verification) |parsed| parsed.deinit();
    const description = try taskTextWith(ctx.allocator, plain_description, verification, null);
    defer ctx.allocator.free(description);
    const active_form = try extractUnescaped(ctx.allocator, args, "activeForm");
    defer if (active_form) |af| ctx.allocator.free(af);

    if (ctx.preview.task_evidence) {
        if (try extractStringArray(ctx.allocator, args, "objects")) |objects| {
            defer freeStringArray(ctx.allocator, objects);
            return createTaskPerObject(ctx, objects, subject, description, active_form);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ctx.allocator);
    try out.appendSlice(ctx.allocator, "{\"task\":");
    try createTask(ctx, &out, subject, description, active_form);
    try out.append(ctx.allocator, '}');
    noteTasksChanged(ctx); // U6:新任务入 frontier
    return try out.toOwnedSlice(ctx.allocator);
}

fn createTaskPerObject(ctx: *const ToolContext, objects: []const []const u8, subject: []const u8, description: []const u8, active_form: ?[]const u8) ![]u8 {
    try validateTaskObjects(ctx, objects);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ctx.allocator);
    try out.appendSlice(ctx.allocator, "{\"tasks\":[");
    for (objects, 0..) |object, index| {
        const object_subject = try std.fmt.allocPrint(ctx.allocator, "{s}: {s}", .{ subject, object });
        defer ctx.allocator.free(object_subject);
        if (index > 0) try out.append(ctx.allocator, ',');
        try createTask(ctx, &out, object_subject, description, active_form);
    }
    try out.appendSlice(ctx.allocator, "]}");
    noteTasksChanged(ctx);
    return out.toOwnedSlice(ctx.allocator);
}

fn validateTaskObjects(ctx: *const ToolContext, objects: []const []const u8) !void {
    if (objects.len == 0 or objects.len > MAX_TASK_OBJECTS) {
        common.setErrorDetail(ctx.error_detail, ctx.allocator, "objects takes 1 to {d} entries, got {d}. No task was created.", .{ MAX_TASK_OBJECTS, objects.len });
        return error.InvalidTaskObjects;
    }
    for (objects, 0..) |object, index| {
        if (isBlank(object)) {
            common.setErrorDetail(ctx.error_detail, ctx.allocator, "objects[{d}] is empty. No task was created.", .{index});
            return error.InvalidTaskObjects;
        }
        for (objects[0..index]) |earlier| {
            if (!std.mem.eql(u8, earlier, object)) continue;
            common.setErrorDetail(ctx.error_detail, ctx.allocator, "objects lists \"{s}\" twice. No task was created.", .{object});
            return error.InvalidTaskObjects;
        }
    }
}

fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len == 0;
}

// KG write-through(设计 v3 §2:图为唯一真相):KG 可用 → todo 直接落图挂 inbox root,
// 返回 id="kg-<node>"(单命名空间——后续 TaskUpdate/Get/Stop 一律走 kg- 路由)。
// 失败(KG 降级/落图错)→ 退内存 store(现状,id="N")。**绝不 brick**:任何 KG 错都不
// 让 TaskCreate 失败,只退内存(KG 是增强非依赖)。
fn createTask(ctx: *const ToolContext, out: *std.ArrayList(u8), subject: []const u8, description: []const u8, active_form: ?[]const u8) !void {
    if (createKgTask(ctx, subject, description, active_form)) |kg_node| {
        try out.print(ctx.allocator, "{{\"id\":\"kg-{d}\",\"subject\":", .{kg_node});
        try writeString(out, ctx.allocator, subject);
        try out.appendSlice(ctx.allocator, ",\"persisted\":true}");
        return;
    }
    const store = try requireStore(ctx);
    const t = try store.create(subject, description, active_form);
    try out.appendSlice(ctx.allocator, "{\"id\":");
    try writeString(out, ctx.allocator, t.id);
    try out.appendSlice(ctx.allocator, ",\"subject\":");
    try writeString(out, ctx.allocator, t.subject);
    try out.append(ctx.allocator, '}');
}

/// TaskCreate write-through:把 todo 落图挂 inbox root。返回 kg node id(成功)或 null(降级/失败)。
/// **best-effort 且绝不 brick**:任何一步失败都返 null → 上层退内存 store。
fn createKgTask(ctx: *const ToolContext, subject: []const u8, description: []const u8, active_form: ?[]const u8) ?u64 {
    const kg = ctx.kg orelse return null;
    if (!kg.ready or ctx.kg_projects_dir.len == 0) return null;

    const inbox = ensureInboxRoot(ctx, kg) orelse return null;

    // 节点文本 = subject + 换行 + description(首行 = 看板标题,firstLineTrunc 只取首行)。
    const text = if (description.len > 0)
        std.fmt.allocPrint(ctx.allocator, "{s}\n{s}", .{ subject, description }) catch return null
    else
        ctx.allocator.dupe(u8, subject) catch return null;
    defer ctx.allocator.free(text);

    // 子任务原语:todo 挂 inbox root(canonical contain),不直挂 project(inbox root 已挂 task 锚,
    // 归属经下钻可达;旧 createTask+addEdge 是双挂拍平)。
    const node = kg.createChildTask(inbox, text, "todo") catch return null;

    // **镜像进内存 store**(PM P0-A 回归修复):图是持久真相,store 是 TaskTab/TaskList 的
    // 同步显示缓存。不镜像 → TaskTab 只读 store → KG ready 时面板全黑(任务落图但面板不读图)。
    if (ctx.tasks) |store| {
        var idbuf: [24]u8 = undefined;
        const kg_id = std.fmt.bufPrint(&idbuf, "kg-{d}", .{node}) catch return node;
        store.createWithId(kg_id, subject, description, .pending) catch return node;
        if (active_form != null) store.updateBorrowed(kg_id, .{ .active_form = active_form }) catch {};
    }
    return node;
}

/// 终态处置(completed/failed/stop-closed)后移除 kg- 镜像,并累进账本终身
/// 计数(TaskTab/TaskList 同步消失,但 ledgerCounts 的 total 语义是"曾登记
/// 过的需求项"——三个调用点全部是终态,取消路径不存在;PO-V2 M1)。
fn removeKgMirror(ctx: *const ToolContext, node_id: u64) void {
    const store = ctx.tasks orelse return;
    var idbuf: [24]u8 = undefined;
    const kg_id = std.fmt.bufPrint(&idbuf, "kg-{d}", .{node_id}) catch return;
    store.updateStatus(kg_id, .deleted) catch {}; // 缺失 → no-op(计数仍进:KG 侧已终态)
    store.noteKgMirrorClosed();
}

/// 懒建 inbox root(会话待办容器)。读 kg_inbox 指针;缺失/stale → 建新 root task + 写指针。
/// 返回 inbox root id 或 null(KG 错)。
fn ensureInboxRoot(ctx: *const ToolContext, kg: *@import("../kg/client.zig").KgClient) ?u64 {
    const inject = @import("../kg/inject.zig");
    if (inject.readIdPointer(ctx.allocator, ctx.kg_projects_dir, "kg_inbox")) |id| {
        // stale 校验:指针指向的必须仍是 task(被 GC/改写则重建)。
        if (kg.nodeIsTask(id) catch false) return id;
        inject.clearIdPointer(ctx.allocator, ctx.kg_projects_dir, "kg_inbox");
    }
    const root = kg.createTask("会话待办(ad-hoc todos)", "inbox_root") catch return null;
    inject.writeIdPointer(ctx.allocator, ctx.kg_projects_dir, "kg_inbox", root) catch {};
    // 12b:inbox root 已挂 task 锚(createTask 路由)——顺手写锚指针(frontier 单入口)。
    if (kg.ensureTaskAnchorId()) |aid| {
        inject.writeIdPointer(ctx.allocator, ctx.kg_projects_dir, "kg_task_anchor", aid) catch {};
    } else |_| {}
    return root;
}

// ============================================================================
// TaskGet
// ============================================================================

pub fn executeGet(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    const id = try extractIdOrError(args, "taskId");

    // KG 任务的本地 TaskStore 只是 UI 镜像，不能成为读取旁路。尤其 claim 后镜像
    // 必然存在，若命中即返会在最需要恢复上下文时丢掉 parent/dependencies/evidence
    // packet。所有 kg-* TaskGet 都回 TinyKG 真源。
    if (std.mem.startsWith(u8, id, "kg-")) {
        return getKgTask(ctx, id["kg-".len..]);
    }

    const store = try requireStore(ctx);
    try store.loadFromMirror();
    const t = store.get(id) orelse return error.TaskNotFound;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ctx.allocator);
    try writeTaskJson(&out, ctx.allocator, t, true);
    if (store.latestClosure(id)) |closure| {
        _ = out.pop();
        try out.appendSlice(ctx.allocator, ",\"closure\":");
        try out.print(ctx.allocator, "{f}", .{std.json.fmt(closure, .{})});
        try out.append(ctx.allocator, '}');
    }
    return try out.toOwnedSlice(ctx.allocator);
}

// ============================================================================
// TaskList
// ============================================================================

pub fn executeList(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    _ = args;
    const store = try requireStore(ctx);
    // KG degraded mirror is a shared cross-process projection. Reopen it at the
    // actual TaskList boundary so a test of TaskStore helpers alone cannot hide
    // missing runtime wiring or stale teammate state.
    try store.loadFromMirror();
    const kg_live = hasLiveKgFrontier(ctx);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ctx.allocator);
    try out.append(ctx.allocator, '[');
    var first = true;
    for (store.tasks.items) |t| {
        // Graph is authoritative whenever a live frontier pointer exists.
        // Local kg-* entries remain a UI/offline fallback only; emitting them
        // here would hide live claimed_by/readiness/status behind stale cache.
        if (kg_live and std.mem.startsWith(u8, t.id, "kg-")) continue;
        if (!first) try out.append(ctx.allocator, ',');
        first = false;
        try writeTaskJson(&out, ctx.allocator, t, false);
    }
    // KG 持久计划步骤(有活跃 kg_root 时,从 frontier 呈现;id="kg-<node>",readiness→status)。
    // 这让模型在同一份任务清单里看到跨会话计划步骤(设计 v3 §2:图为唯一真相)。
    // M3:原子——失败回滚 out 到追加前长度,绝不吐半截坏 JSON。
    const kg_mark = out.items.len;
    const kg_first_before = first;
    const parallel_ready = appendKgFrontier(ctx, &out, &first) catch blk: {
        out.shrinkRetainingCapacity(kg_mark);
        first = kg_first_before;
        // A pointer only says that a graph projection exists; it does not prove
        // that the live frontier subprocess succeeded.  On a transient KG
        // failure, keep the UI usable by falling back to the local kg-* cache.
        // The cache is appended only after the authoritative read has failed,
        // so it can never hide fresh claimed_by/readiness/status on success.
        for (store.tasks.items) |t| {
            if (!std.mem.startsWith(u8, t.id, "kg-")) continue;
            if (!first) try out.append(ctx.allocator, ',');
            first = false;
            try writeTaskJson(&out, ctx.allocator, t, false);
        }
        break :blk 0;
    };
    appendParallelHint(ctx, &out, &first, parallel_ready) catch {};
    try out.append(ctx.allocator, ']');
    return try out.toOwnedSlice(ctx.allocator);
}

fn hasLiveKgFrontier(ctx: *const ToolContext) bool {
    const kg = ctx.kg orelse return false;
    if (!kg.ready or ctx.kg_projects_dir.len == 0) return false;
    const inject = @import("../kg/inject.zig");
    return inject.readIdPointer(ctx.allocator, ctx.kg_projects_dir, "kg_task_anchor") != null or
        inject.readIdPointer(ctx.allocator, ctx.kg_projects_dir, "kg_root") != null or
        inject.readIdPointer(ctx.allocator, ctx.kg_projects_dir, "kg_inbox") != null;
}

/// 并行信号:frontier 的 ready 无主叶子集按定义相互无序(有未闭合排序边就不会 ready)
/// → k≥2 时是天然的 fan-out 候选。提示模型可起 subagent 各认领一叶,防串行浪费。
fn appendParallelHint(ctx: *const ToolContext, out: *std.ArrayList(u8), first: *bool, ready_unclaimed: usize) !void {
    if (ready_unclaimed < 2) return;
    if (!first.*) try out.append(ctx.allocator, ',');
    first.* = false;
    const hint = try std.fmt.allocPrint(
        ctx.allocator,
        "{{\"parallel_hint\":\"{d} 个 ready 任务相互无依赖,可并行:可用 Task 工具起后台 subagent 分别处理;每个 subagent 开工前先 TaskUpdate(status=in_progress)认领(租约防撞车),完成后 status=completed 闭合。\"}}",
        .{ready_unclaimed},
    );
    defer ctx.allocator.free(hint);
    try out.appendSlice(ctx.allocator, hint);
}

/// 把 KG 任务面 frontier 作为任务项追加进 TaskList 输出。
/// 12b 单入口:优先 kg_task_anchor(task 锚=总任务,深遍历一次看全多计划树+inbox);
/// 无锚指针(存量店)退回 kg_root(单计划 legacy)。readiness 是图派生的,必须每次读活值。
/// Live graph rows are authoritative. TaskStore kg-* mirrors are suppressed by
/// executeList and used only if this whole append fails. 空 inbox root 叶(全部
/// todo 闭合后的容器残影)按 kg_inbox 指针滤掉。
/// 返回 ready 且无主的叶子数(并行 fan-out 信号源)。
fn appendKgFrontier(ctx: *const ToolContext, out: *std.ArrayList(u8), first: *bool) !usize {
    const kg = ctx.kg orelse return 0;
    if (!kg.ready or ctx.kg_projects_dir.len == 0) return 0;
    const inject = @import("../kg/inject.zig");
    if (inject.readIdPointer(ctx.allocator, ctx.kg_projects_dir, "kg_task_anchor") != null) {
        const anchor_ready = try appendRootFrontier(ctx, out, first, "kg_task_anchor", true, null);
        // appendRootFrontier clears an authoritative empty/stale pointer. Fall
        // through to legacy roots immediately instead of requiring a restart.
        // A transient error returns above and preserves the anchor, so older
        // projections never masquerade as live truth.
        if (inject.readIdPointer(ctx.allocator, ctx.kg_projects_dir, "kg_task_anchor") != null) return anchor_ready;
    }
    // Legacy two-pointer stores:show both the plan and ad-hoc inbox instead of
    // letting a stale local mirror stand in for one half of the graph. The two
    // roots may overlap, so stable task ids are deduplicated across both reads.
    var seen = std.AutoHashMap(u64, void).init(ctx.allocator);
    defer seen.deinit();
    const plan_ready = try appendRootFrontier(ctx, out, first, "kg_root", true, &seen);
    const inbox_ready = try appendRootFrontier(ctx, out, first, "kg_inbox", false, &seen);
    return plan_ready + inbox_ready;
}

/// 12b frontier 行过滤:空 inbox root 容器残影。kg-* TaskStore mirrors are
/// suppressed at the store iteration, never by discarding authoritative rows.
fn skipFrontierRow(r: @import("../kg/client.zig").FrontierRow, inbox_id: ?u64) bool {
    if (inbox_id) |iid| {
        // inbox root 无开放子时以 leaf 现身——它是容器不是任务,永不该上看板。
        if (r.task_id == iid) return true;
    }
    return false;
}

/// 呈现单个 root 的 frontier。is_plan 标注 plan_step(true)vs inbox todo(false)。
/// 返回 ready 且无主的叶子数(供并行 fan-out 提示)。
fn appendRootFrontier(
    ctx: *const ToolContext,
    out: *std.ArrayList(u8),
    first: *bool,
    pointer_name: []const u8,
    is_plan: bool,
    seen: ?*std.AutoHashMap(u64, void),
) !usize {
    const kg = ctx.kg.?;
    const inject = @import("../kg/inject.zig");
    const root = inject.readIdPointer(ctx.allocator, ctx.kg_projects_dir, pointer_name) orelse return 0;
    // M2:省掉冗余 nodeIsTask spawn。frontier 的 data error 是权威结构失效
    // (NotFound/非 task/坏图)，可清 stale pointer；transient 不是缺席证据，必须
    // 保留 pointer 并上抛，避免旧投影冒充真源。
    const rows = kg.frontier(root, 50) catch |e| {
        if (e == error.Data) {
            inject.clearIdPointer(ctx.allocator, ctx.kg_projects_dir, pointer_name);
            return 0;
        }
        return e;
    };
    if (rows.len == 0) {
        inject.clearIdPointer(ctx.allocator, ctx.kg_projects_dir, pointer_name);
        kg.allocator.free(rows);
        return 0;
    }
    defer {
        // kg 内存契约:rows 是 kg.allocator 分的,必须用它释放(subagent 线程 ctx.allocator 不同源)。
        for (rows) |*r| r.deinit(kg.allocator);
        kg.allocator.free(rows);
    }
    // 12b 过滤器:空 inbox root 叶(容器残影)按 kg_inbox 指针滤。
    const inbox_id: ?u64 = inject.readIdPointer(ctx.allocator, ctx.kg_projects_dir, "kg_inbox");
    var ready_unclaimed: usize = 0;
    for (rows) |r| {
        if (skipFrontierRow(r, inbox_id)) continue;
        // branch = 开放复合节点(靠子树闭合),非可执行项;看板只列叶子/关联,
        // 结构上下文由叶子行的 path 面包屑承担。
        if (r.role == .branch) continue;
        if (seen) |ids| {
            const entry = try ids.getOrPut(r.task_id);
            if (entry.found_existing) continue;
        }
        if (r.role == .leaf and r.status == .open and r.readiness == .ready and r.claimed_by == null) ready_unclaimed += 1;
        if (!first.*) try out.append(ctx.allocator, ',');
        first.* = false;
        const status = switch (r.status) {
            .open => if (r.readiness == .ready) "pending" else "blocked",
            .claimed => "in_progress",
            .completed => "completed", // canonical frontier 不返回 completed；保守兼容。
            .failed => "blocked",
        };
        try out.appendSlice(ctx.allocator, "{\"id\":\"kg-");
        const idbuf = try std.fmt.allocPrint(ctx.allocator, "{d}", .{r.task_id});
        defer ctx.allocator.free(idbuf);
        try out.appendSlice(ctx.allocator, idbuf);
        try out.appendSlice(ctx.allocator, "\",\"subject\":");
        // subject = 首行(标题);write-through 的 todo 文本是 "subject\ndescription",
        // 计划步骤多为单行——两者都取首行做看板标题。
        const nl = std.mem.indexOfScalar(u8, r.text, '\n');
        const title = if (nl) |i| r.text[0..i] else r.text;
        try writeString(out, ctx.allocator, title);
        try out.appendSlice(ctx.allocator, ",\"status\":\"");
        try out.appendSlice(ctx.allocator, status);
        try out.appendSlice(ctx.allocator, "\",\"kg_status\":\"");
        try out.appendSlice(ctx.allocator, @tagName(r.status));
        try out.appendSlice(ctx.allocator, "\",\"");
        try out.appendSlice(ctx.allocator, if (is_plan) "plan_step" else "persisted");
        try out.appendSlice(ctx.allocator, "\":true,\"readiness\":\"");
        try out.appendSlice(ctx.allocator, @tagName(r.readiness));
        try out.appendSlice(ctx.allocator, "\"");
        if (r.path) |p| {
            try out.appendSlice(ctx.allocator, ",\"path\":");
            try writeString(out, ctx.allocator, p);
        }
        if (r.claimed_by) |c| {
            try out.appendSlice(ctx.allocator, ",\"claimed_by\":");
            try writeString(out, ctx.allocator, c);
        }
        try out.appendSlice(ctx.allocator, "}");
    }
    return ready_unclaimed;
}

/// KG 任务查询(TaskGet 的 kg-<node> 路由)。返回节点文本(首行 subject + 全文 description)。
fn getKgTask(ctx: *const ToolContext, node_id_str: []const u8) anyerror![]u8 {
    const kg = ctx.kg orelse return error.KgUnavailable;
    if (!kg.ready) return error.KgUnavailable;
    const node_id = std.fmt.parseInt(u64, node_id_str, 10) catch return error.TaskNotFound;
    const lifecycle = kg.taskStatus(node_id) catch return error.TaskNotFound;
    const text = kg.fetchNodeText(node_id) catch return error.TaskNotFound;
    defer kg.allocator.free(text); // kg 内存契约(见 KgClient 顶注)
    if (text.len == 0) return error.TaskNotFound;
    // 首行 = subject,全文 = description(与 createKgTask 的 subject\ndescription 对称)。
    const nl = std.mem.indexOfScalar(u8, text, '\n');
    const subject = if (nl) |i| text[0..i] else text;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ctx.allocator);
    try out.appendSlice(ctx.allocator, "{\"id\":\"kg-");
    try out.appendSlice(ctx.allocator, node_id_str);
    try out.appendSlice(ctx.allocator, "\",\"subject\":");
    try writeString(&out, ctx.allocator, subject);
    try out.appendSlice(ctx.allocator, ",\"description\":");
    try writeString(&out, ctx.allocator, text);
    try out.appendSlice(ctx.allocator, ",\"status\":\"");
    try out.appendSlice(ctx.allocator, switch (lifecycle) {
        .open => "pending",
        .claimed => "in_progress",
        .completed => "completed",
        .failed => "blocked",
    });
    try out.appendSlice(ctx.allocator, "\",\"kg_status\":\"");
    try out.appendSlice(ctx.allocator, @tagName(lifecycle));
    try out.appendSlice(ctx.allocator, "\",\"persisted\":true");
    if (!(try appendTaskPacketField(ctx, kg, node_id, &out))) {
        try out.appendSlice(ctx.allocator, ",\"task_packet_unavailable\":true");
    }
    try out.append(ctx.allocator, '}');
    return try out.toOwnedSlice(ctx.allocator);
}

fn failKgTask(
    ctx: *const ToolContext,
    kg: *@import("../kg/client.zig").KgClient,
    node_id: u64,
    args: []const u8,
) anyerror![]u8 {
    const evidence = (try extractUnescaped(ctx.allocator, args, "conclusion")) orelse
        (try extractUnescaped(ctx.allocator, args, "evidence")) orelse
        (try extractUnescaped(ctx.allocator, args, "description")) orelse
        try ctx.allocator.dupe(u8, "failed/cancelled");
    defer ctx.allocator.free(evidence);
    kg.failTaskAs(node_id, evidence, kgAgentIdent(ctx)) catch |e| {
        common.setErrorDetail(ctx.error_detail, ctx.allocator, "标记任务失败({s}): {s}", .{ @errorName(e), kg.detail() });
        return error.KgCloseFailed;
    };
    // Authorization precedes every derived write. Stable task kind means the
    // terminal node remains a valid ref-edge source after task-close.
    const projection = writeClosureProjection(ctx, kg, node_id, args);
    removeKgMirror(ctx, node_id);
    noteTasksChanged(ctx);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ctx.allocator);
    try out.appendSlice(ctx.allocator, "{\"ok\":true,\"failed\":true,\"kg_status\":\"failed\",\"preserved\":true");
    try appendProjectionReport(ctx, &out, projection);
    appendStillInProgress(ctx, &out);
    try out.append(ctx.allocator, '}');
    return out.toOwnedSlice(ctx.allocator);
}

/// 关闭提示最多列出的其它进行中任务数。
const STILL_IN_PROGRESS_MAX: usize = 8;
/// 提示里每个任务标题的字节上限(UTF-8 边界截断)。
const STILL_IN_PROGRESS_SUBJECT_BYTES: usize = 120;
pub const STILL_IN_PROGRESS_NOTE = "这些任务仍标为进行中。" ++ task_store.STALE_TASK_GUIDANCE;

/// 结束一个任务时,在结果里附上其它仍为 in_progress 的任务(僵尸任务的确定性防线)。
/// 模型常为每个新思路开一个任务却不关上一个;关闭时刻是复查它们的自然节点。
/// `tasks`:本 agent 自己的,最早认领的在前(最可能已被取代)。`expired_claims`:别人认领、
/// 租约已过期的,只提示先重新认领再处理(和 TinyKG 一样不能直接关)。别人仍持有的认领不列
/// (snapshotOwnInProgress 按认领者与租约过滤):KG 降级的镜像按仓库共享,并发会话和
/// swarm 队友在做的事不能建议本 agent 去动。没有这样的任务 → 一个字节都不加。
/// 尽力而为:调用时状态已提交,失败只回退本段,绝不让已生效的关闭报错或产出半截 JSON。
fn appendStillInProgress(ctx: *const ToolContext, out: *std.ArrayList(u8)) void {
    const mark = out.items.len;
    writeStillInProgress(ctx, out) catch out.shrinkRetainingCapacity(mark);
}

fn writeStillInProgress(ctx: *const ToolContext, out: *std.ArrayList(u8)) !void {
    const store = ctx.tasks orelse return;
    // 自己的(最近认领在前)在前,别人租约已过期的在后。
    const views = try store.snapshotOwnInProgress(ctx.allocator);
    defer task_store.TaskStore.freeTaskViews(ctx.allocator, views);
    if (views.len == 0) return;
    var own: usize = 0;
    while (own < views.len and !views[own].expired_claim) own += 1;
    try out.appendSlice(ctx.allocator, ",\"still_in_progress\":{");
    if (own > 0) {
        try out.appendSlice(ctx.allocator, "\"tasks\":");
        try writeTaskRows(ctx, out, views[0..own], "omitted");
        try out.appendSlice(ctx.allocator, ",\"note\":");
        try writeString(out, ctx.allocator, STILL_IN_PROGRESS_NOTE);
    }
    if (views.len > own) {
        if (own > 0) try out.append(ctx.allocator, ',');
        try out.appendSlice(ctx.allocator, "\"expired_claims\":");
        try writeTaskRows(ctx, out, views[own..], "expired_omitted");
        try out.appendSlice(ctx.allocator, ",\"expired_note\":");
        try writeString(out, ctx.allocator, task_store.EXPIRED_CLAIM_GUIDANCE);
    }
    try out.append(ctx.allocator, '}');
}

/// `[{"id","subject"}...]`,按认领从旧到新(rows 是新 → 旧),最多 STILL_IN_PROGRESS_MAX 条,
/// 多出的条数写进紧随其后的 `omitted_key`(两个列表在同一对象里,键名必须不同)。
fn writeTaskRows(ctx: *const ToolContext, out: *std.ArrayList(u8), newest_first: []const task_store.TaskStore.TaskView, comptime omitted_key: []const u8) !void {
    const listed = @min(newest_first.len, STILL_IN_PROGRESS_MAX);
    try out.append(ctx.allocator, '[');
    for (0..listed) |n| {
        const v = newest_first[newest_first.len - 1 - n];
        if (n > 0) try out.append(ctx.allocator, ',');
        try out.appendSlice(ctx.allocator, "{\"id\":");
        try writeString(out, ctx.allocator, v.id);
        try out.appendSlice(ctx.allocator, ",\"subject\":");
        try writeString(out, ctx.allocator, v.subject[0..utf8.prefixEnd(v.subject, STILL_IN_PROGRESS_SUBJECT_BYTES)]);
        try out.append(ctx.allocator, '}');
    }
    try out.append(ctx.allocator, ']');
    if (newest_first.len > listed) try out.print(ctx.allocator, ",\"" ++ omitted_key ++ "\":{d}", .{newest_first.len - listed});
}

const KgTaskEdit = struct {
    arena: std.heap.ArenaAllocator,
    subject: ?[]const u8,
    description: ?[]const u8,
    verification: ?task_verification.Parsed,
    active_form: ?[]const u8,
    owner: ?[]const u8,
    blocks: []const u64,
    blocked_by: []const u64,

    fn parse(ctx: *const ToolContext, node_id: u64, args: []const u8, closing: bool) !KgTaskEdit {
        var arena = std.heap.ArenaAllocator.init(ctx.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const description = try extractUnescaped(a, args, "description");
        const description_is_evidence = closing and
            util_json.topLevelStringField(args, "conclusion") == null and
            util_json.topLevelStringField(args, "evidence") == null;
        const subject = try extractUnescaped(a, args, "subject");
        const verification = try verificationArgument(ctx, a, args);
        const active_form = try extractUnescaped(a, args, "activeForm");
        const owner = try extractUnescaped(a, args, "owner");
        const blocks = try kgDependencyIds(ctx, a, node_id, args, "addBlocks");
        const blocked_by = try kgDependencyIds(ctx, a, node_id, args, "addBlockedBy");
        return .{
            .arena = arena,
            .subject = subject,
            .description = if (description_is_evidence) null else description,
            .verification = verification,
            .active_form = active_form,
            .owner = owner,
            .blocks = blocks,
            .blocked_by = blocked_by,
        };
    }

    fn deinit(self: *KgTaskEdit) void {
        self.arena.deinit();
    }

    fn changesText(self: KgTaskEdit) bool {
        return self.subject != null or self.description != null or self.verification != null;
    }

    fn changesGraph(self: KgTaskEdit) bool {
        return self.changesText() or
            self.blocks.len > 0 or self.blocked_by.len > 0;
    }

    fn changesAnything(self: KgTaskEdit) bool {
        return self.changesGraph() or self.active_form != null;
    }

    fn applyToGraph(self: *KgTaskEdit, ctx: *const ToolContext, kg: *KgClient, node_id: u64) !void {
        if (!self.changesGraph()) return;
        const lifecycle = kg.taskStatus(node_id) catch return error.TaskNotFound;
        if (lifecycle == .completed or lifecycle == .failed) {
            if (ctx.preview.task_verification) {
                common.setErrorDetail(ctx.error_detail, ctx.allocator, "Task kg-{d} is already {s}; its subject, description, verification and dependencies can no longer change.", .{ node_id, @tagName(lifecycle) });
            } else {
                common.setErrorDetail(ctx.error_detail, ctx.allocator, "Task kg-{d} is already {s}; its subject, description and dependencies can no longer change.", .{ node_id, @tagName(lifecycle) });
            }
            return error.TaskAlreadyClosed;
        }
        for ([_][]const u64{ self.blocks, self.blocked_by }) |dependencies| {
            for (dependencies) |dependency| {
                _ = kg.taskStatus(dependency) catch {
                    common.setErrorDetail(ctx.error_detail, ctx.allocator, "Dependency kg-{d} is not a task. Nothing was changed.", .{dependency});
                    return error.TaskNotFound;
                };
            }
        }
        if (self.changesText()) try self.rewriteText(ctx, kg, node_id);
        for (self.blocked_by) |blocker| try addKgDependency(ctx, kg, node_id, blocker);
        for (self.blocks) |blocked| try addKgDependency(ctx, kg, blocked, node_id);
    }

    fn rewriteText(self: *KgTaskEdit, ctx: *const ToolContext, kg: *KgClient, node_id: u64) !void {
        const current = kg.fetchNodeText(node_id) catch return error.TaskNotFound;
        defer kg.allocator.free(current);
        const stored = task_verification.TaskText.split(current);
        const line_end = std.mem.indexOfScalar(u8, stored.body, '\n') orelse stored.body.len;
        const subject = self.subject orelse stored.body[0..line_end];
        const description = self.description orelse std.mem.trimStart(u8, stored.body[line_end..], "\n");
        const arena = self.arena.allocator();
        const body = if (description.len > 0)
            try std.fmt.allocPrint(arena, "{s}\n{s}", .{ subject, description })
        else
            subject;
        const text = try taskTextWith(arena, body, self.verification, stored.encoded);
        kg.updateTaskText(node_id, text) catch |e| {
            if (ctx.preview.task_verification) {
                common.setErrorDetail(ctx.error_detail, ctx.allocator, "Updating the text of kg-{d} failed ({s}): {s}. Nothing was changed. Status and dependencies can still be updated without subject, description and verification; to change those, create a new task and close this one.", .{ node_id, @errorName(e), kg.detail() });
            } else {
                common.setErrorDetail(ctx.error_detail, ctx.allocator, "Updating the text of kg-{d} failed ({s}): {s}. Nothing was changed. Status and dependencies can still be updated without subject and description; to change those, create a new task and close this one.", .{ node_id, @errorName(e), kg.detail() });
            }
            return error.KgUpdateFailed;
        };
        self.description = std.mem.trimStart(u8, text[subject.len..], "\n");
    }

    fn applyToMirror(self: KgTaskEdit, ctx: *const ToolContext, node_id: u64) void {
        const store = ctx.tasks orelse return;
        if (self.subject == null and self.description == null and self.active_form == null) return;
        var idbuf: [24]u8 = undefined;
        const kg_id = std.fmt.bufPrint(&idbuf, "kg-{d}", .{node_id}) catch unreachable;
        store.updateBorrowed(kg_id, .{
            .subject = self.subject,
            .description = self.description,
            .active_form = self.active_form,
        }) catch {};
    }
};

fn kgDependencyIds(ctx: *const ToolContext, arena: std.mem.Allocator, node_id: u64, args: []const u8, field: []const u8) ![]const u64 {
    const items = (try extractStringArray(arena, args, field)) orelse return &.{};
    const ids = try arena.alloc(u64, items.len);
    for (items, ids) |item, *id| {
        const digits = if (std.mem.startsWith(u8, item, "kg-")) item["kg-".len..] else "";
        id.* = std.fmt.parseInt(u64, digits, 10) catch {
            common.setErrorDetail(ctx.error_detail, ctx.allocator, "{s} on a persistent task takes kg-* task ids, got \"{s}\". Nothing was changed.", .{ field, item });
            return error.InvalidTaskDependency;
        };
        if (id.* == node_id) {
            common.setErrorDetail(ctx.error_detail, ctx.allocator, "Task kg-{d} cannot depend on itself. Nothing was changed.", .{node_id});
            return error.InvalidTaskDependency;
        }
    }
    return ids;
}

fn addKgDependency(ctx: *const ToolContext, kg: *KgClient, dependent: u64, blocker: u64) !void {
    kg.addEdge(dependent, "depends_on", blocker) catch |e| {
        common.setErrorDetail(ctx.error_detail, ctx.allocator, "Making kg-{d} depend on kg-{d} failed ({s}): {s}. The task status was not changed.", .{ dependent, blocker, @errorName(e), kg.detail() });
        return error.InvalidTaskDependency;
    };
}

fn reportOwnerNotApplied(ctx: *const ToolContext, response: []u8) ![]u8 {
    defer ctx.allocator.free(response);
    return std.fmt.allocPrint(ctx.allocator, "{s},\"not_applied\":{{\"owner\":\"a persistent task belongs to the agent that claims it with status=in_progress\"}}}}", .{response[0 .. response.len - 1]});
}

/// KG 计划步骤更新(TaskUpdate 的 kg-<node> 路由)。completed/failed 走 canonical
/// task-close；deleted 是旧兼容别名，在 KG 中也转 failed，绝不物理删除稳定 task id。
fn updateKgTask(ctx: *const ToolContext, node_id_str: []const u8, args: []const u8) anyerror![]u8 {
    const kg = ctx.kg orelse return error.KgUnavailable;
    if (!kg.ready) return error.KgUnavailable;
    const node_id = std.fmt.parseInt(u64, node_id_str, 10) catch return error.TaskNotFound;
    const status = try extractString(args, "status");
    const closing = if (status) |value|
        std.mem.eql(u8, value, "completed") or std.mem.eql(u8, value, "failed") or std.mem.eql(u8, value, "deleted")
    else
        false;

    var edit = try KgTaskEdit.parse(ctx, node_id, args, closing);
    defer edit.deinit();
    if (status) |value| {
        if (!std.mem.eql(u8, value, "failed") and TaskStatus.fromString(value) == null) return error.InvalidStatus;
    } else if (!edit.changesAnything()) {
        if (ctx.preview.task_verification) {
            common.setErrorDetail(ctx.error_detail, ctx.allocator, "Give a status (pending, in_progress, completed, failed or deleted) or a field to change (subject, description, verification, activeForm, addBlocks, addBlockedBy). owner is set by claiming the task.", .{});
        } else {
            common.setErrorDetail(ctx.error_detail, ctx.allocator, "Give a status (pending, in_progress, completed, failed or deleted) or a field to change (subject, description, activeForm, addBlocks, addBlockedBy). owner is set by claiming the task.", .{});
        }
        return error.InvalidStatus;
    }

    try edit.applyToGraph(ctx, kg, node_id);
    if (!closing) edit.applyToMirror(ctx, node_id);
    const response = if (status) |value|
        try setKgTaskStatus(ctx, kg, node_id, value, args)
    else
        try ctx.allocator.dupe(u8, "{\"ok\":true,\"updated\":true}");
    if (status == null) noteTasksChanged(ctx);
    return if (edit.owner == null) response else try reportOwnerNotApplied(ctx, response);
}

fn setKgTaskStatus(ctx: *const ToolContext, kg: *KgClient, node_id: u64, status_str: []const u8, args: []const u8) anyerror![]u8 {
    if (std.mem.eql(u8, status_str, "failed")) return failKgTask(ctx, kg, node_id, args);
    const st = TaskStatus.fromString(status_str) orelse return error.InvalidStatus;
    switch (st) {
        .completed => {
            // 一句话结论优先作闭合证据(改动一的"结晶":闭合时质量最高的一句总结);
            // 无 conclusion 才退回 evidence/description。
            const conclusion = (try supportedConclusion(ctx, args)) orelse
                (try extractUnescaped(ctx.allocator, args, "conclusion")) orelse
                (try extractUnescaped(ctx.allocator, args, "evidence")) orelse
                (try extractUnescaped(ctx.allocator, args, "description")) orelse
                try ctx.allocator.dupe(u8, "completed");
            defer ctx.allocator.free(conclusion);
            const evidence = try verifiedConclusion(ctx, kg, node_id, conclusion);
            defer ctx.allocator.free(evidence);
            kg.closeTaskAs(node_id, evidence, kgAgentIdent(ctx)) catch |e| {
                common.setErrorDetail(ctx.error_detail, ctx.allocator, "闭合计划步骤失败({s}): {s}", .{ @errorName(e), kg.detail() });
                return error.KgCloseFailed;
            };
            // Terminal lifecycle is orthogonal to kind:the stable task remains
            // a valid projection source. Run only after authorization succeeds.
            const projection = writeClosureProjection(ctx, kg, node_id, args);
            removeKgMirror(ctx, node_id); // store 镜像同步消失(TaskTab/TaskList)
            // 搭车:返回更新后的 frontier(刷新看板——设计 §2.2 R2 幂等"看板"非"领任务")。
            // 闭合正是选下一步的时刻:ready 无主叶子 ≥2 时同样给并行提示。
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(ctx.allocator);
            try out.appendSlice(ctx.allocator, "{\"ok\":true,\"closed\":true,\"next\":");
            var first = true;
            try out.append(ctx.allocator, '[');
            const parallel_ready = appendKgFrontier(ctx, &out, &first) catch 0;
            appendParallelHint(ctx, &out, &first, parallel_ready) catch {};
            try out.append(ctx.allocator, ']');
            try appendProjectionReport(ctx, &out, projection);
            appendStillInProgress(ctx, &out);
            try out.appendSlice(ctx.allocator, "}");
            noteTasksChanged(ctx); // U6:闭合 → frontier 变(解锁下游)
            return out.toOwnedSlice(ctx.allocator);
        },
        .deleted => {
            // 兼容旧模型的 deleted 调用；持久任务的生命周期只有四态，删除不是状态。
            return failKgTask(ctx, kg, node_id, args);
        },
        else => {
            // in_progress/pending:状态本身是易失 UI 态(不落图),但**租约落图**——
            // in_progress = 本 session 认领(多 agent 并行防撞车,TTL 读侧过期),
            // pending = 释放租约(放回任务池)。撞他人未过期租约 → 明确报错引导换任务。
            var claimed_packet: ?[]u8 = null;
            defer if (claimed_packet) |packet| kg.allocator.free(packet);
            if (st == .in_progress) {
                kg.claimTask(node_id, kgAgentIdent(ctx)) catch {
                    common.setErrorDetail(ctx.error_detail, ctx.allocator, "任务 {d} 现在不能认领(已被其他 session 认领,或依赖的任务还没完成): {s}。请用 TaskList 选择其他 ready 任务。", .{ node_id, kg.detail() });
                    return error.KgClaimHeld;
                };
                // Claim without recovery context is not a usable state. Match
                // swarm self-assignment semantics: packet failure rolls the
                // just-acquired lease back instead of inviting title-only work.
                claimed_packet = kg.taskPacketMeta(node_id, TASK_PACKET_LIMIT, TASK_PACKET_MAX_CHARS) catch {
                    const packet_detail = try ctx.allocator.dupe(u8, kg.detail());
                    defer ctx.allocator.free(packet_detail);
                    kg.releaseTask(node_id, kgAgentIdent(ctx)) catch |release_err| {
                        common.setErrorDetail(ctx.error_detail, ctx.allocator, "任务 {d} 已认领但 task packet 获取失败，且自动释放也失败({s})；租约可能仍由 {s} 持有。packet 错误: {s}；release 错误: {s}", .{ node_id, @errorName(release_err), kgAgentIdent(ctx), packet_detail, kg.detail() });
                        return error.KgTaskPacketUnavailable;
                    };
                    common.setErrorDetail(ctx.error_detail, ctx.allocator, "任务 {d} 的 task packet 获取失败，刚取得的租约已自动释放；请稍后重试。{s}", .{ node_id, packet_detail });
                    return error.KgTaskPacketUnavailable;
                };
            } else if (st == .pending) {
                kg.releaseTask(node_id, kgAgentIdent(ctx)) catch |e| {
                    common.setErrorDetail(ctx.error_detail, ctx.allocator, "释放任务 {d} 租约失败({s}): {s}。任务仍保持原状态。", .{ node_id, @errorName(e), kg.detail() });
                    return error.KgReleaseFailed;
                };
            }
            if (st == .in_progress) {
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(ctx.allocator);
                // Build the complete response before touching the local mirror.
                // If construction fails, release the lease that the caller
                // never learned it owns; no projection then needs rollback.
                var response_committed = false;
                errdefer if (!response_committed) {
                    kg.releaseTask(node_id, kgAgentIdent(ctx)) catch {};
                };
                try out.appendSlice(ctx.allocator, "{\"ok\":true,\"claimed\":true,\"claimed_by\":");
                try writeString(&out, ctx.allocator, kgAgentIdent(ctx));
                try out.appendSlice(ctx.allocator, ",\"task_packet\":");
                try out.appendSlice(ctx.allocator, claimed_packet.?);
                try out.appendSlice(ctx.allocator, ",\"note\":\"已认领；先按 task_packet 恢复父目标、依赖和证据，再开始工作；完成后 status=completed 闭合\"}");
                const response = try out.toOwnedSlice(ctx.allocator);
                // 认领的计划步骤镜像上板:TaskTab 可见 + activeKgTaskId(溯源锚)
                // 能找到。todo 早有镜像;镜像失败不能推翻已完整构造的真源响应。
                if (ctx.tasks) |store| {
                    var idbuf: [24]u8 = undefined;
                    const kg_id = std.fmt.bufPrint(&idbuf, "kg-{d}", .{node_id}) catch unreachable;
                    if (store.get(kg_id) == null) {
                        if (kg.fetchNodeText(node_id)) |text| {
                            defer kg.allocator.free(text); // kg 内存契约:subagent 线程 ctx.allocator 不同源
                            const nl = std.mem.indexOfScalar(u8, text, '\n');
                            const subject = if (nl) |i| text[0..i] else text;
                            store.createWithId(kg_id, subject, text, .in_progress) catch {};
                        } else |_| {}
                    } else {
                        store.updateStatus(kg_id, .in_progress) catch {};
                    }
                }
                noteTasksChanged(ctx); // U6:claim → frontier 变
                response_committed = true;
                return response;
            }
            if (ctx.tasks) |store| {
                var idbuf: [24]u8 = undefined;
                const kg_id = std.fmt.bufPrint(&idbuf, "kg-{d}", .{node_id}) catch unreachable;
                store.updateStatus(kg_id, .pending) catch {};
            }
            noteTasksChanged(ctx); // U6:release → frontier 变
            return try ctx.allocator.dupe(u8, "{\"ok\":true,\"note\":\"已放回任务池(租约已释放)\"}");
        },
    }
}

// ============================================================================
// TaskUpdate
// ============================================================================

const TaskChange = enum { complete, drop, resume_work, edit };

const EvidenceRequest = struct {
    arena: std.heap.ArenaAllocator,
    change: TaskChange,
    conclusion: ?[]const u8,
    basis: ?[]const u8,
    evidence: ?[]const u8,
    overturned_by: ?[]const u8,

    fn parse(ctx: *const ToolContext, args: []const u8) !EvidenceRequest {
        var arena = std.heap.ArenaAllocator.init(ctx.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const conclusion = try extractStated(a, args, "conclusion");
        const basis = try extractStated(a, args, "basis");
        const evidence = try extractStated(a, args, "evidence");
        const overturned_by = try extractStated(a, args, "overturned_by");
        return .{
            .arena = arena,
            .change = requestedChange(try extractString(args, "status")),
            .conclusion = conclusion,
            .basis = basis,
            .evidence = evidence,
            .overturned_by = overturned_by,
        };
    }

    fn deinit(self: *EvidenceRequest) void {
        self.arena.deinit();
    }

    fn refuse(ctx: *const ToolContext, comptime message: []const u8) error{TaskEvidenceRequired} {
        common.setErrorDetail(ctx.error_detail, ctx.allocator, message ++ " Nothing was changed.", .{});
        return error.TaskEvidenceRequired;
    }

    fn validateFields(self: *const EvidenceRequest, ctx: *const ToolContext) !void {
        const closing = self.change == .complete or self.change == .drop;
        if (!closing and (self.conclusion != null or self.basis != null or self.evidence != null))
            return refuse(ctx, "conclusion, basis and evidence are recorded only when the task is closed; send them with status=completed.");
        if (self.change != .resume_work and self.overturned_by != null)
            return refuse(ctx, "overturned_by reopens a closed task; send it with status=in_progress or pending.");
    }

    fn validateOpenTask(self: *const EvidenceRequest, ctx: *const ToolContext) !void {
        switch (self.change) {
            .complete => {
                if (self.conclusion == null) return refuse(ctx, "status=completed needs conclusion: the conclusion you reached.");
                if (self.basis == null) return refuse(ctx, "status=completed needs basis: the rule or requirement the conclusion rests on, quoted word for word, and where it is written.");
                if (self.evidence == null) return refuse(ctx, "status=completed needs evidence: what you observed that meets the basis, and where.");
            },
            .drop => if (self.conclusion == null) return refuse(ctx, "Dropping a task needs conclusion: why it is dropped."),
            .resume_work, .edit => {},
        }
        if (self.overturned_by != null) return refuse(ctx, "overturned_by applies only to a closed task, and this task is open.");
    }

    fn closure(self: *const EvidenceRequest, id: []const u8, subject: []const u8) task_evidence.Closure {
        return .{
            .task_id = id,
            .subject = subject,
            .conclusion = self.conclusion.?,
            .support = if (self.change == .complete) .{ .basis = self.basis.?, .evidence = self.evidence.? } else null,
        };
    }
};

fn extractStated(allocator: std.mem.Allocator, args: []const u8, field: []const u8) !?[]const u8 {
    const text = (try extractUnescaped(allocator, args, field)) orelse return null;
    return if (isBlank(text)) null else text;
}

fn requestedChange(status: ?[]const u8) TaskChange {
    const value = status orelse return .edit;
    if (std.mem.eql(u8, value, "completed")) return .complete;
    if (std.mem.eql(u8, value, "failed") or std.mem.eql(u8, value, "deleted")) return .drop;
    return .resume_work;
}

fn supportedConclusion(ctx: *const ToolContext, args: []const u8) !?[]u8 {
    if (!ctx.preview.task_evidence) return null;
    var request = try EvidenceRequest.parse(ctx, args);
    defer request.deinit();
    return try std.fmt.allocPrint(ctx.allocator, "{s}\nBasis: {s}\nEvidence: {s}", .{ request.conclusion.?, request.basis.?, request.evidence.? });
}

pub fn executeUpdate(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    if (!ctx.preview.task_evidence) return applyUpdate(ctx, args);

    const store = try requireStore(ctx);
    var request = try EvidenceRequest.parse(ctx, args);
    defer request.deinit();
    const a = request.arena.allocator();
    const id = try a.dupe(u8, try extractIdOrError(args, "taskId"));
    const task = try taskState(ctx, a, id);

    try request.validateFields(ctx);
    if (task.closed) return switch (request.change) {
        .resume_work => reopenTask(ctx, a, id, task, request.overturned_by, args),
        .edit => applyUpdate(ctx, args),
        .complete, .drop => EvidenceRequest.refuse(ctx, "This task is already closed. To change its conclusion, first reopen it with status=in_progress and overturned_by: the new evidence or rule text that overturns the recorded basis."),
    };

    try request.validateOpenTask(ctx);
    const result = try applyUpdate(ctx, args);
    if (request.change == .complete or request.change == .drop) {
        store.recordClosure(request.closure(id, task.subject)) catch |e|
            log.warn("task", "closure of {s} is missing from the final review: {s}", .{ id, @errorName(e) });
    }
    return result;
}

const TaskState = struct { closed: bool, subject: []const u8, description: []const u8 };

fn taskState(ctx: *const ToolContext, arena: std.mem.Allocator, id: []const u8) !TaskState {
    if (!std.mem.startsWith(u8, id, "kg-")) {
        const store = try requireStore(ctx);
        try store.loadFromMirror();
        const task = store.get(id) orelse return error.TaskNotFound;
        return .{
            .closed = task.status == .completed,
            .subject = try arena.dupe(u8, task.subject),
            .description = try arena.dupe(u8, task.description),
        };
    }
    const kg = ctx.kg orelse return error.KgUnavailable;
    if (!kg.ready) return error.KgUnavailable;
    const node_id = std.fmt.parseInt(u64, id["kg-".len..], 10) catch return error.TaskNotFound;
    const status = kg.taskStatus(node_id) catch return error.TaskNotFound;
    const text = kg.fetchNodeText(node_id) catch return error.TaskNotFound;
    defer kg.allocator.free(text);
    const line_end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return .{
        .closed = status == .completed or status == .failed,
        .subject = try arena.dupe(u8, text[0..line_end]),
        .description = try arena.dupe(u8, std.mem.trimStart(u8, text[line_end..], "\n")),
    };
}

fn reopenTask(ctx: *const ToolContext, arena: std.mem.Allocator, id: []const u8, task: TaskState, overturned_by: ?[]const u8, args: []const u8) ![]u8 {
    const reason = overturned_by orelse return EvidenceRequest.refuse(ctx, "Reopening a closed task needs overturned_by: the new evidence or rule text that overturns the recorded basis, and where it is.");
    const store = try requireStore(ctx);
    if (!std.mem.startsWith(u8, id, "kg-")) {
        const result = try applyUpdate(ctx, args);
        try store.noteReopened(id, reason, id);
        return result;
    }

    const previous = store.latestClosure(id);
    if (previous) |closure| if (closure.reopening) |reopening| {
        common.setErrorDetail(ctx.error_detail, ctx.allocator, "{s} was already reopened as {s}; continue there. Nothing was changed.", .{ id, reopening.task_id });
        return error.TaskAlreadyClosed;
    };
    const reopened = task_verification.TaskText.split(task.description);
    const history = try std.fmt.allocPrint(arena, "{s}\n\nReopens {s}.\nPrevious conclusion: {s}\nOverturned by: {s}", .{
        reopened.body, id, if (previous) |closure| closure.conclusion else "see the evidence of that task", reason,
    });
    const description = try taskTextWith(arena, history, null, reopened.encoded);
    const successor = createKgTask(ctx, task.subject, description, null) orelse return error.KgUnavailable;
    const kg = ctx.kg.?;
    const closed_node = std.fmt.parseInt(u64, id["kg-".len..], 10) catch unreachable;
    kg.addEdge(successor, "derived_from", closed_node) catch |e|
        log.warn("kg", "linking reopened task kg-{d} to {s} failed: {s}", .{ successor, id, @errorName(e) });
    const successor_id = try std.fmt.allocPrint(arena, "kg-{d}", .{successor});
    try store.noteReopened(id, reason, successor_id);
    noteTasksChanged(ctx);
    return std.fmt.allocPrint(ctx.allocator, "{{\"ok\":true,\"reopened\":\"{s}\",\"reopened_as\":\"{s}\",\"note\":\"{s} stays closed as a record. Continue on {s}: claim it with status=in_progress; no other field of this call was applied.\"}}", .{ id, successor_id, id, successor_id });
}

fn applyUpdate(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    const id = try extractIdOrError(args, "taskId");

    // KG 计划步骤(id 形如 "kg-<node>",由 TaskList 从 frontier 呈现)→ 路由到 KG。
    // completed → task-close(保留 task kind/id/原文 + verified_by 独立证据,自动解锁 depends_on 链);
    // failed/deleted → failed 终态并保留稳定 task id。
    // 这是"DAG 驱动执行"的闭环:模型领 ready 步骤、干活、TaskUpdate completed → 下一步解锁。
    if (std.mem.startsWith(u8, id, "kg-")) {
        return updateKgTask(ctx, id["kg-".len..], args);
    }

    const store = try requireStore(ctx);
    const status: ?TaskStatus = if (try extractString(args, "status")) |text|
        TaskStatus.fromString(text) orelse return error.InvalidStatus
    else
        null;
    if (status == .deleted) {
        try store.updateStatus(id, .deleted);
        noteTasksChanged(ctx); // U6:frontier 变
        return closedResult(ctx, "{\"ok\":true,\"deleted\":true");
    }

    const subject = try extractUnescaped(ctx.allocator, args, "subject");
    defer if (subject) |s| ctx.allocator.free(s);
    const plain_description = try extractUnescaped(ctx.allocator, args, "description");
    defer if (plain_description) |s| ctx.allocator.free(s);
    const verification = try verificationArgument(ctx, ctx.allocator, args);
    defer if (verification) |parsed| parsed.deinit();
    const description = try revisedDescription(ctx, store, id, plain_description, verification);
    defer if (description) |s| ctx.allocator.free(s);
    const active_form = try extractUnescaped(ctx.allocator, args, "activeForm");
    defer if (active_form) |s| ctx.allocator.free(s);
    const owner = try extractUnescaped(ctx.allocator, args, "owner");
    defer if (owner) |s| ctx.allocator.free(s);

    if (subject != null or description != null or active_form != null or owner != null) {
        try store.updateBorrowed(id, .{
            .subject = subject,
            .description = description,
            .active_form = active_form,
            .owner = owner,
        });
    }

    if (status) |requested| {
        if (requested == .completed) try requireSessionTaskVerified(ctx, store, id);
        try store.updateStatus(id, requested);
    }

    // blocks / blockedBy：期望是 string 数组，简化只支持 addBlocks / addBlockedBy
    if (try extractStringArray(ctx.allocator, args, "addBlocks")) |items| {
        defer freeStringArray(ctx.allocator, items);
        try store.addBlocks(id, items);
    }
    if (try extractStringArray(ctx.allocator, args, "addBlockedBy")) |items| {
        defer freeStringArray(ctx.allocator, items);
        try store.addBlockedBy(id, items);
    }

    noteTasksChanged(ctx); // U6:status/字段/blocks 任一变 → frontier 信号
    if (status == .completed) return closedResult(ctx, "{\"ok\":true");
    return try ctx.allocator.dupe(u8, "{\"ok\":true}");
}

// ============================================================================
// TaskStop（快捷：等价于 update status=completed）
// ============================================================================

// TaskStop（统一分流，对齐 Claude Code 的统一 TaskStop）：
//   - agent_job_id 或 taskId 以 "agent_" 开头 → 终止后台 subagent(abort，非阻塞)。
//   - 否则 → todo 快捷：等价于 update status=completed。
// ============================================================================

pub fn executeStop(ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    // 优先看 agent_job_id;没有再看 taskId 是否带 agent_ 前缀。
    const agent_id: ?[]const u8 = blk: {
        if (@import("metacodes-base").util.json.topLevelStringField(args, "agent_job_id")) |aid| break :blk aid;
        if (@import("metacodes-base").util.json.topLevelStringField(args, "taskId")) |tid| {
            if (std.mem.startsWith(u8, tid, "agent_")) break :blk tid;
        }
        break :blk null;
    };
    if (agent_id) |aid| {
        const reg = ctx.agent_jobs orelse return error.AgentJobsUnavailable;
        reg.killForSession(aid, ctx.session) catch |e| switch (e) {
            error.JobNotFound => return error.JobNotFound,
        };
        var out: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer out.deinit();
        try out.writer.writeAll("{\"agent_job_id\":");
        try util_json.writeJsonString(&out.writer, aid);
        try out.writer.writeAll(",\"status\":\"killing\"}");
        return try out.toOwnedSlice();
    }

    if (ctx.preview.task_evidence) return EvidenceRequest.refuse(ctx, "TaskStop only stops background agent jobs. Close a task with TaskUpdate status=completed and conclusion, basis and evidence.");
    const id = try extractIdOrError(args, "taskId");
    // KG 任务(kg-<node>)→ 闭合(与 TaskUpdate completed 同路径)。
    if (std.mem.startsWith(u8, id, "kg-")) {
        const kg = ctx.kg orelse return error.KgUnavailable;
        if (!kg.ready) return error.KgUnavailable;
        const node_id = std.fmt.parseInt(u64, id["kg-".len..], 10) catch return error.TaskNotFound;
        // conclusion 优先作闭合证据(与 updateKgTask 对齐)。
        const conclusion = (try extractUnescaped(ctx.allocator, args, "conclusion")) orelse
            try ctx.allocator.dupe(u8, "completed");
        defer ctx.allocator.free(conclusion);
        const evidence = try verifiedConclusion(ctx, kg, node_id, conclusion);
        defer ctx.allocator.free(evidence);
        kg.closeTaskAs(node_id, evidence, kgAgentIdent(ctx)) catch |e| {
            common.setErrorDetail(ctx.error_detail, ctx.allocator, "闭合任务失败({s})", .{@errorName(e)});
            return error.KgCloseFailed;
        };
        // TaskStop 自称"等价 TaskUpdate completed"——投影与闭合顺序也必须同路径。
        const projection = writeClosureProjection(ctx, kg, node_id, args);
        removeKgMirror(ctx, node_id); // store 镜像同步消失
        noteTasksChanged(ctx); // U6:TaskStop 闭合 → frontier 变
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(ctx.allocator);
        try out.appendSlice(ctx.allocator, "{\"ok\":true,\"status\":\"completed\"");
        try appendProjectionReport(ctx, &out, projection);
        appendStillInProgress(ctx, &out);
        try out.append(ctx.allocator, '}');
        return out.toOwnedSlice(ctx.allocator);
    }
    const store = try requireStore(ctx);
    try requireSessionTaskVerified(ctx, store, id);
    try store.updateStatus(id, .completed);
    noteTasksChanged(ctx); // U6:TaskStop 闭合 → frontier 变
    return closedResult(ctx, "{\"ok\":true,\"status\":\"completed\"");
}

/// 本地清单关闭的结果:`head` 是未闭合的 JSON 对象前缀,补上其它进行中任务的提示后闭合。
fn closedResult(ctx: *const ToolContext, head: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ctx.allocator);
    try out.appendSlice(ctx.allocator, head);
    appendStillInProgress(ctx, &out);
    try out.append(ctx.allocator, '}');
    return out.toOwnedSlice(ctx.allocator);
}

// ============================================================================
// String array 解析（"addBlocks":["a","b","c"]）
// ============================================================================

fn freeStringArray(allocator: std.mem.Allocator, items: [][]const u8) void {
    for (items) |s| allocator.free(s);
    allocator.free(items);
}

/// 返回 owned 切片（每个元素 owned）或 null（字段缺失）。语法错误返空数组。
fn extractStringArray(
    allocator: std.mem.Allocator,
    data: []const u8,
    field: []const u8,
) !?[][]const u8 {
    // 定位 "field":[...]
    var buf: [128]u8 = undefined;
    if (field.len > 100) return null;
    buf[0] = '"';
    @memcpy(buf[1..][0..field.len], field);
    buf[1 + field.len] = '"';
    buf[2 + field.len] = ':';
    const pat = buf[0 .. 3 + field.len];
    const idx = std.mem.indexOf(u8, data, pat) orelse return null;

    var p = idx + pat.len;
    while (p < data.len and (data[p] == ' ' or data[p] == '\t')) : (p += 1) {}
    if (p >= data.len or data[p] != '[') return null;
    p += 1;

    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |s| allocator.free(s);
        list.deinit(allocator);
    }

    while (p < data.len) {
        while (p < data.len and (data[p] == ' ' or data[p] == '\t' or data[p] == ',')) : (p += 1) {}
        if (p >= data.len) break;
        if (data[p] == ']') break;
        if (data[p] == '"') {
            // 带引号字符串元素:读到下一个非转义 "。
            p += 1;
            const start = p;
            while (p < data.len) : (p += 1) {
                if (data[p] == '\\') {
                    p += 1;
                    continue;
                }
                if (data[p] == '"') break;
            }
            if (p >= data.len) return error.MalformedArray;
            // unescape:把 \n \" \\ \uXXXX 转回来(与文本字段处理一致)
            const s = try util_json.unescapeString(data[start..p], allocator);
            errdefer allocator.free(s);
            try list.append(allocator, s);
            p += 1;
        } else {
            // 裸元素(数字 id 等):模型常把 id 数组发成 `"addBlocks":[1,2]` 而非 `["1","2"]`
            // (同 taskId 裸数字 bug,见 extractStringOrNumberField)。取到 ,/]/空白前的 token。
            const start = p;
            while (p < data.len) : (p += 1) {
                const c = data[p];
                if (c == ',' or c == ']' or c == ' ' or c == '\t' or c == '\n' or c == '\r') break;
            }
            if (p == start) return error.MalformedArray;
            const s = try allocator.dupe(u8, data[start..p]);
            errdefer allocator.free(s);
            try list.append(allocator, s);
        }
    }

    return try list.toOwnedSlice(allocator);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn testCtx(store: *task_store.TaskStore) ToolContext {
    return ToolContext{ .allocator = testing.allocator, .tasks = store };
}

test "U6 A2: tasks_changed 经 event_reporter 在 create/update/stop 各发一次(DoD 端到端接线)" {
    const ui_event = @import("metacodes-guard").core.protocol.ui_event;
    // 记录型 reporter:数 tasksChanged 次数;agentLifecycle 不该被 task 工具触发。
    const Rec = struct {
        tasks: usize = 0,
        agents: usize = 0,
        fn tasksCb(c: *anyopaque, ev: ui_event.TasksChanged) void {
            _ = ev;
            const self: *@This() = @ptrCast(@alignCast(c));
            self.tasks += 1;
        }
        fn agentCb(c: *anyopaque, ev: ui_event.AgentLifecycle) void {
            _ = ev;
            const self: *@This() = @ptrCast(@alignCast(c));
            self.agents += 1;
        }
        fn reporter(self: *@This()) ui_event.EventReporter {
            return .{ .ctx = @ptrCast(self), .agentFn = &agentCb, .tasksFn = &tasksCb };
        }
    };
    var rec = Rec{};
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    var ctx = testCtx(&store);
    ctx.event_reporter = rec.reporter();

    testing.allocator.free(try executeCreate(&ctx, "{\"subject\":\"A\",\"description\":\"Da\"}"));
    try testing.expectEqual(@as(usize, 1), rec.tasks); // create → 1

    testing.allocator.free(try executeUpdate(&ctx, "{\"taskId\":\"1\",\"status\":\"in_progress\"}"));
    try testing.expectEqual(@as(usize, 2), rec.tasks); // update → 2

    testing.allocator.free(try executeStop(&ctx, "{\"taskId\":\"1\"}"));
    try testing.expectEqual(@as(usize, 3), rec.tasks); // stop → 3

    // 删除也发。
    testing.allocator.free(try executeUpdate(&ctx, "{\"taskId\":\"1\",\"status\":\"deleted\"}"));
    try testing.expectEqual(@as(usize, 4), rec.tasks); // delete → 4

    try testing.expectEqual(@as(usize, 0), rec.agents); // task 工具绝不发 agent_lifecycle
}

test "TaskCreate + TaskList roundtrip" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);

    const r1 = try executeCreate(&ctx, "{\"subject\":\"First\",\"description\":\"D1\"}");
    defer testing.allocator.free(r1);
    try testing.expect(std.mem.indexOf(u8, r1, "\"id\":\"1\"") != null);

    const r2 = try executeCreate(&ctx, "{\"subject\":\"Second\",\"description\":\"D2\",\"activeForm\":\"Seconding\"}");
    defer testing.allocator.free(r2);
    try testing.expect(std.mem.indexOf(u8, r2, "\"id\":\"2\"") != null);

    const list = try executeList(&ctx, "{}");
    defer testing.allocator.free(list);
    try testing.expect(std.mem.indexOf(u8, list, "\"First\"") != null);
    try testing.expect(std.mem.indexOf(u8, list, "\"Second\"") != null);
    try testing.expect(std.mem.indexOf(u8, list, "\"status\":\"pending\"") != null);
}

// e2e triage 修复:缺必需字段返回**具名** error(非笼统 MissingField),
// 让模型从 "TaskCreate failed with MissingSubject" 知道缺哪个字段而非原地空参重试。
test "TaskCreate({}) 缺 subject → 具名 MissingSubject(非 MissingField)" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);
    try testing.expectError(error.MissingSubject, executeCreate(&ctx, "{}"));
}

// 对齐 cc:description 必填。早先实现 `orelse ""` 静默吞掉缺失,与 schema required
// 声明矛盾。现在缺 description(但有 subject)返具名 MissingDescription。
test "TaskCreate 有 subject 缺 description → 具名 MissingDescription" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);
    try testing.expectError(error.MissingDescription, executeCreate(&ctx, "{\"subject\":\"S\"}"));
}

test "TaskGet({}) 缺 taskId → 具名 MissingTaskId" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);
    try testing.expectError(error.MissingTaskId, executeGet(&ctx, "{}"));
}

test "missingFieldError 映射" {
    try testing.expectEqual(error.MissingSubject, missingFieldError("subject"));
    try testing.expectEqual(error.MissingTaskId, missingFieldError("taskId"));
    try testing.expectEqual(error.MissingField, missingFieldError("unknown_field"));
}

test "TaskGet returns full task" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);

    const c = try executeCreate(&ctx, "{\"subject\":\"X\",\"description\":\"Desc\",\"activeForm\":\"Doing\"}");
    testing.allocator.free(c);

    const g = try executeGet(&ctx, "{\"taskId\":\"1\"}");
    defer testing.allocator.free(g);
    try testing.expect(std.mem.indexOf(u8, g, "\"description\":\"Desc\"") != null);
    try testing.expect(std.mem.indexOf(u8, g, "\"activeForm\":\"Doing\"") != null);
    try testing.expect(std.mem.indexOf(u8, g, "\"blocks\":[]") != null);
}

test "TaskGet non-existent errors" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);
    try testing.expectError(error.TaskNotFound, executeGet(&ctx, "{\"taskId\":\"99\"}"));
}

test "TaskUpdate: 裸数字 taskId 容错(真 bug:模型发 \"taskId\":1 非 \"1\" → 旧版误报 MissingTaskId)" {
    // 实测真 tty:TaskCreate 返 id="1" 后,模型调 TaskUpdate 发 {"status":"completed","taskId":1}
    // (数字,非字符串)。旧版 extractStringField 只认带引号值 → null → MissingTaskId。
    // 修:taskId 走 extractStringOrNumberField,裸数字 1 取成 "1",命中 store。
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);
    const c = try executeCreate(&ctx, "{\"subject\":\"X\",\"description\":\"D\"}");
    testing.allocator.free(c);

    // 裸数字 taskId(模型真实发送形态)→ 应成功更新,不再 MissingTaskId。
    const u = try executeUpdate(&ctx, "{\"status\":\"completed\",\"taskId\":1}");
    defer testing.allocator.free(u);
    try testing.expect(std.mem.indexOf(u8, u, "\"ok\":true") != null);
    // 验证确实命中 id="1" 的任务(状态真改成 completed)。
    const g = try executeGet(&ctx, "{\"taskId\":1}"); // Get 也容忍裸数字
    defer testing.allocator.free(g);
    try testing.expect(std.mem.indexOf(u8, g, "\"status\":\"completed\"") != null);
}

test "TaskGet: 裸数字 taskId 容错" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);
    const c = try executeCreate(&ctx, "{\"subject\":\"X\",\"description\":\"D\"}");
    testing.allocator.free(c);
    const g = try executeGet(&ctx, "{\"taskId\":1}"); // 裸数字
    defer testing.allocator.free(g);
    try testing.expect(std.mem.indexOf(u8, g, "\"subject\":\"X\"") != null);
}

test "TaskUpdate keeps all four string fields after the tool scratch memory is reused" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    _ = try store.create("old", "old", null);
    var scratch_bytes: [512]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&scratch_bytes);
    var ctx = testCtx(&store);
    ctx.allocator = scratch.allocator();
    _ = try executeUpdate(&ctx, "{\"taskId\":\"1\",\"subject\":\"updated\",\"description\":\"new description\",\"activeForm\":\"working\",\"owner\":\"worker\"}");
    @memset(&scratch_bytes, 0);
    var snapshot = try store.snapshotLedger(testing.allocator);
    defer snapshot.deinit();
    const task = snapshot.tasks[0];
    try testing.expectEqualStrings("updated", task.subject);
    try testing.expectEqualStrings("new description", task.description);
    try testing.expectEqualStrings("working", task.active_form.?);
    try testing.expectEqualStrings("worker", task.owner.?);
}

test "TaskUpdate status + field + blocks" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);

    testing.allocator.free(try executeCreate(&ctx, "{\"subject\":\"A\",\"description\":\"Da\"}"));
    testing.allocator.free(try executeCreate(&ctx, "{\"subject\":\"B\",\"description\":\"Db\"}"));

    const r = try executeUpdate(&ctx, "{\"taskId\":\"1\",\"status\":\"in_progress\",\"owner\":\"me\",\"addBlocks\":[\"2\"]}");
    defer testing.allocator.free(r);

    try testing.expect(store.get("1").?.status == .in_progress);
    try testing.expectEqualStrings("me", store.get("1").?.owner.?);
    try testing.expect(store.get("1").?.blocks.items.len == 1);
    try testing.expectEqualStrings("2", store.get("1").?.blocks.items[0]);
}

test "TaskUpdate addBlocks: 裸数字数组元素容错(模型发 addBlocks:[2] 非 [\"2\"])" {
    // 同 taskId 裸数字 bug:id 数组里模型也常发裸数字。旧版 extractStringArray 撞非引号元素
    // → MalformedArray → addBlocks 整个失败。修:裸元素也取 token。
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);
    testing.allocator.free(try executeCreate(&ctx, "{\"subject\":\"A\",\"description\":\"Da\"}"));
    testing.allocator.free(try executeCreate(&ctx, "{\"subject\":\"B\",\"description\":\"Db\"}"));
    testing.allocator.free(try executeCreate(&ctx, "{\"subject\":\"C\",\"description\":\"Dc\"}"));

    // 裸数字 taskId + 裸数字数组元素(模型真实形态)。
    const r = try executeUpdate(&ctx, "{\"taskId\":1,\"addBlocks\":[2,3]}");
    defer testing.allocator.free(r);
    try testing.expect(store.get("1").?.blocks.items.len == 2);
    try testing.expectEqualStrings("2", store.get("1").?.blocks.items[0]);
    try testing.expectEqualStrings("3", store.get("1").?.blocks.items[1]);
}

test "TaskStop: 裸数字 taskId 容错" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);
    testing.allocator.free(try executeCreate(&ctx, "{\"subject\":\"A\",\"description\":\"Da\"}"));
    const r = try executeStop(&ctx, "{\"taskId\":1}"); // 裸数字
    defer testing.allocator.free(r);
    try testing.expect(store.get("1").?.status == .completed);
}

test "TaskUpdate delete removes task" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);

    testing.allocator.free(try executeCreate(&ctx, "{\"subject\":\"A\",\"description\":\"Da\"}"));
    const r = try executeUpdate(&ctx, "{\"taskId\":\"1\",\"status\":\"deleted\"}");
    defer testing.allocator.free(r);
    try testing.expect(std.mem.indexOf(u8, r, "\"deleted\":true") != null);
    try testing.expect(store.get("1") == null);
}

test "TaskUpdate on missing id: no leak, no double-free across layers" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);

    // 全字段都提供，走"有字段要更新"的 commit 分支
    try testing.expectError(error.TaskNotFound, executeUpdate(
        &ctx,
        "{\"taskId\":\"999\",\"subject\":\"s\",\"description\":\"d\",\"activeForm\":\"af\",\"owner\":\"o\"}",
    ));
    // 若 double-free / leak，testing.allocator 会在整个 test 结束时 fail
}

test "TaskStop marks completed" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);

    testing.allocator.free(try executeCreate(&ctx, "{\"subject\":\"A\",\"description\":\"\"}"));
    const r = try executeStop(&ctx, "{\"taskId\":\"1\"}");
    defer testing.allocator.free(r);
    try testing.expect(store.get("1").?.status == .completed);
}

fn expectStillInProgressIds(result: []const u8, expected: []const []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, result, .{});
    defer parsed.deinit();
    const hint = parsed.value.object.get("still_in_progress") orelse return error.MissingHint;
    const listed = hint.object.get("tasks").?.array.items;
    try testing.expectEqual(expected.len, listed.len);
    for (expected, listed) |id, row| try testing.expectEqualStrings(id, row.object.get("id").?.string);
    try testing.expectEqualStrings(STILL_IN_PROGRESS_NOTE, hint.object.get("note").?.string);
}

test "关闭任务时列出其它仍进行中的任务(最早认领的在前,不是最早创建的),不列 pending 与刚关的" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);
    for ([_][]const u8{ "v189", "v215", "backlog", "v277" }) |subject| {
        const args = try std.fmt.allocPrint(testing.allocator, "{{\"subject\":\"{s}\",\"description\":\"\"}}", .{subject});
        defer testing.allocator.free(args);
        testing.allocator.free(try executeCreate(&ctx, args));
    }
    for ([_][]const u8{ "2", "1", "4" }) |id| { // 认领顺序与创建顺序不同
        const args = try std.fmt.allocPrint(testing.allocator, "{{\"taskId\":\"{s}\",\"status\":\"in_progress\"}}", .{id});
        defer testing.allocator.free(args);
        const claimed = try executeUpdate(&ctx, args);
        defer testing.allocator.free(claimed);
        // 认领不是结束:不加提示。
        try testing.expectEqualStrings("{\"ok\":true}", claimed);
    }

    const done = try executeUpdate(&ctx, "{\"taskId\":\"4\",\"status\":\"completed\"}");
    defer testing.allocator.free(done);
    try expectStillInProgressIds(done, &.{ "2", "1" });
    try testing.expect(std.mem.indexOf(u8, done, "\"subject\":\"v189\"") != null);
    try testing.expect(std.mem.indexOf(u8, done, "backlog") == null);
    try testing.expect(std.mem.indexOf(u8, done, "omitted") == null);

    const deleted = try executeUpdate(&ctx, "{\"taskId\":\"1\",\"status\":\"deleted\"}");
    defer testing.allocator.free(deleted);
    try testing.expect(std.mem.indexOf(u8, deleted, "\"deleted\":true") != null);
    try expectStillInProgressIds(deleted, &.{"2"});

    // 最后一个进行中的任务关掉后,结果与原来逐字节相同。
    const stopped = try executeStop(&ctx, "{\"taskId\":\"2\"}");
    defer testing.allocator.free(stopped);
    try testing.expectEqualStrings("{\"ok\":true,\"status\":\"completed\"}", stopped);
    const last = try executeUpdate(&ctx, "{\"taskId\":\"3\",\"status\":\"completed\"}");
    defer testing.allocator.free(last);
    try testing.expectEqualStrings("{\"ok\":true}", last);
}

test "关闭提示:TaskStop 同样附带;超上限只计数,标题按 UTF-8 边界截断" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    const ctx = testCtx(&store);
    const long_subject = "解" ** 60; // 180 字节,截到 120 = 40 个完整字符
    var i: usize = 0;
    while (i < STILL_IN_PROGRESS_MAX + 3) : (i += 1) {
        const t = try store.create(long_subject, "", null);
        try store.updateStatus(t.id, .in_progress);
    }
    const r = try executeStop(&ctx, "{\"taskId\":\"1\"}");
    defer testing.allocator.free(r);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, r, .{});
    defer parsed.deinit();
    const hint = parsed.value.object.get("still_in_progress").?.object;
    try testing.expectEqual(STILL_IN_PROGRESS_MAX, hint.get("tasks").?.array.items.len);
    try testing.expectEqual(@as(i64, 2), hint.get("omitted").?.integer);
    const first = hint.get("tasks").?.array.items[0].object;
    try testing.expectEqualStrings("2", first.get("id").?.string);
    try testing.expectEqualStrings("解" ** 40, first.get("subject").?.string);
}

test "关闭提示只列本 agent 认领的行:同一降级镜像里别的会话/队友认领的不列" {
    const test_fs = @import("metacodes-base").util.fs;
    var dbuf: [256]u8 = undefined;
    const dir_path = test_fs.testing.uniqueDir(&dbuf, "cc-zig-task-close-shared");
    try test_fs.mkdirParents(dir_path);
    defer test_fs.testing.rmrfBestEffort(dir_path);
    var pbuf: [192]u8 = undefined;
    const mirror = try std.fmt.bufPrint(&pbuf, "{s}/tasks.json", .{dir_path});

    // 会话 B(同一仓库的另一个降级进程)在共享镜像里认领了自己的任务。
    var other = task_store.TaskStore.init(testing.allocator);
    defer other.deinit();
    try other.setMirror(mirror);
    try other.setClaimer("session-b");
    const other_ctx = testCtx(&other);
    testing.allocator.free(try executeCreate(&other_ctx, "{\"subject\":\"B 的任务\",\"description\":\"\"}"));
    testing.allocator.free(try executeUpdate(&other_ctx, "{\"taskId\":\"1\",\"status\":\"in_progress\"}"));

    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    try store.setMirror(mirror);
    try store.setClaimer("session-a");
    try store.loadFromMirror();
    const ctx = testCtx(&store);
    testing.allocator.free(try executeCreate(&ctx, "{\"subject\":\"A 的旧任务\",\"description\":\"\"}"));
    testing.allocator.free(try executeCreate(&ctx, "{\"subject\":\"A 的当前任务\",\"description\":\"\"}"));
    testing.allocator.free(try executeUpdate(&ctx, "{\"taskId\":\"2\",\"status\":\"in_progress\"}"));
    testing.allocator.free(try executeUpdate(&ctx, "{\"taskId\":\"3\",\"status\":\"in_progress\"}"));

    const done = try executeUpdate(&ctx, "{\"taskId\":\"3\",\"status\":\"completed\"}");
    defer testing.allocator.free(done);
    try expectStillInProgressIds(done, &.{"2"});
    try testing.expect(std.mem.indexOf(u8, done, "B 的任务") == null);

    // 本 agent 已无进行中任务:B 的任务仍在进行,但结果逐字节不变。
    const last = try executeUpdate(&ctx, "{\"taskId\":\"2\",\"status\":\"completed\"}");
    defer testing.allocator.free(last);
    try testing.expectEqualStrings("{\"ok\":true}", last);
}

test "别人认领的本地任务:租约期内的不列,过期的单列并只提示先重新认领" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    try store.setClaimer("me");
    try store.createWithIdHeldBy("live", "队友在做", "", .in_progress, "worker@team");
    try store.createWithIdHeldBy("stale", "没人续租", "", .in_progress, "gone-session");
    store.get("stale").?.claimed_at_ms -= task_store.CLAIM_LEASE_MS;
    const ctx = testCtx(&store);
    testing.allocator.free(try executeCreate(&ctx, "{\"subject\":\"mine old\",\"description\":\"\"}"));
    testing.allocator.free(try executeCreate(&ctx, "{\"subject\":\"mine cur\",\"description\":\"\"}"));
    testing.allocator.free(try executeUpdate(&ctx, "{\"taskId\":\"1\",\"status\":\"in_progress\"}"));
    testing.allocator.free(try executeUpdate(&ctx, "{\"taskId\":\"2\",\"status\":\"in_progress\"}"));

    const done = try executeUpdate(&ctx, "{\"taskId\":\"2\",\"status\":\"completed\"}");
    defer testing.allocator.free(done);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, done, .{});
    defer parsed.deinit();
    const hint = parsed.value.object.get("still_in_progress").?.object;
    try testing.expectEqualStrings("1", hint.get("tasks").?.array.items[0].object.get("id").?.string);
    try testing.expectEqual(@as(usize, 1), hint.get("tasks").?.array.items.len);
    const expired = hint.get("expired_claims").?.array.items;
    try testing.expectEqual(@as(usize, 1), expired.len);
    try testing.expectEqualStrings("stale", expired[0].object.get("id").?.string);
    try testing.expectEqualStrings(task_store.EXPIRED_CLAIM_GUIDANCE, hint.get("expired_note").?.string);
    try testing.expect(std.mem.indexOf(u8, done, "队友在做") == null);
}

test "关闭提示:自己的和过期的两个列表都超上限时,各自的省略计数用不同的键" {
    var store = task_store.TaskStore.init(testing.allocator);
    defer store.deinit();
    try store.setClaimer("me");
    var buf: [16]u8 = undefined;
    for (0..STILL_IN_PROGRESS_MAX + 1) |i| {
        const id = try std.fmt.bufPrint(&buf, "x{d}", .{i});
        try store.createWithIdHeldBy(id, "stale", "", .in_progress, "gone-session");
        store.get(id).?.claimed_at_ms -= task_store.CLAIM_LEASE_MS;
    }
    for (0..STILL_IN_PROGRESS_MAX + 2) |_| {
        const t = try store.create("mine", "", null);
        try store.updateStatus(t.id, .in_progress);
    }
    const ctx = testCtx(&store);
    const r = try executeStop(&ctx, "{\"taskId\":\"1\"}");
    defer testing.allocator.free(r);
    // std.json 默认拒绝重复键:两个列表共用 "omitted" 时这里就解析失败。
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, r, .{});
    defer parsed.deinit();
    const hint = parsed.value.object.get("still_in_progress").?.object;
    try testing.expectEqual(@as(i64, 1), hint.get("omitted").?.integer);
    try testing.expectEqual(@as(i64, 1), hint.get("expired_omitted").?.integer);
    try testing.expectEqual(STILL_IN_PROGRESS_MAX, hint.get("tasks").?.array.items.len);
    try testing.expectEqual(STILL_IN_PROGRESS_MAX, hint.get("expired_claims").?.array.items.len);
}

test "Task* without store returns TaskStoreUnavailable" {
    const ctx = ToolContext{ .allocator = testing.allocator };
    try testing.expectError(error.TaskStoreUnavailable, executeCreate(&ctx, "{\"subject\":\"x\",\"description\":\"\"}"));
    try testing.expectError(error.TaskStoreUnavailable, executeList(&ctx, "{}"));
    try testing.expectError(error.TaskStoreUnavailable, executeGet(&ctx, "{\"taskId\":\"1\"}"));
    try testing.expectError(error.TaskStoreUnavailable, executeUpdate(&ctx, "{\"taskId\":\"1\",\"status\":\"completed\"}"));
    try testing.expectError(error.TaskStoreUnavailable, executeStop(&ctx, "{\"taskId\":\"1\"}"));
}

test "extractStringArray parses items + empty" {
    const a = testing.allocator;

    const items = (try extractStringArray(a, "{\"addBlocks\":[\"a\",\"b\",\"c\"]}", "addBlocks")).?;
    defer freeStringArray(a, items);
    try testing.expect(items.len == 3);
    try testing.expectEqualStrings("a", items[0]);
    try testing.expectEqualStrings("c", items[2]);

    const empty = (try extractStringArray(a, "{\"addBlocks\":[]}", "addBlocks")).?;
    defer freeStringArray(a, empty);
    try testing.expect(empty.len == 0);

    const missing = try extractStringArray(a, "{\"other\":1}", "addBlocks");
    try testing.expect(missing == null);
}
