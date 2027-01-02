//! 工具批量执行(批1:对齐 cc 的 isConcurrencySafe + 分批并发)。
//!
//! agent_loop 把本轮 tool_use 列表 + 已算好的权限结果交给这里。本模块:
//!   - 把"已放行"的 tool_use 按 isConcurrencySafe 分批(连续 safe 并一批,unsafe 单独);
//!   - safe 批:每个 tool 独立线程 + 独立 arena 跑 dispatch,结果按**原 index 回填**;
//!   - unsafe 批:主线程串行;
//!   - 保证 result_blocks 严格按原 tool_use 顺序(tool_result 顺序不能乱)。
//!
//! 权限检查(走 fd0 prompt)必须在调用方主线程串行做好——本模块只执行已决定的。
//! 共享态:read_state 已加锁(Read 安全);其余 safe 工具(Glob/Grep/WebFetch/BashOutput)
//! 不写共享态。每个并发 job 用独立 ArenaAllocator；这些 arena 的后备分配和逃逸结果
//! 都经 LockedAllocator 串行访问父 allocator（生产父 allocator 是 session arena，本身不线程安全）。

const std = @import("std");
const platform = @import("platform");
const tools_mod = @import("../tools.zig");
const ToolContext = tools_mod.ToolContext;
const tool_observation = @import("metacodes-guard").tools.observation;
const log = @import("metacodes-base").util.log;
const util_time = @import("metacodes-base").util.time;
const util_json = @import("metacodes-base").util.json;
const pfs = platform.fs;
const project_gate_protocol = @import("../tools/project_rule_gate.zig");
const project_rule_signal = @import("../tools/project_rule_signal.zig");
const file_reference = @import("file_reference.zig");
const file_change = @import("metacodes-guard").core.file_change;
const tool_result = @import("tool_result.zig");
const kernel = @import("metacodes-kernel");
const result_budget = @import("metacodes-kernel").result_budget;
const tool_error = @import("tool_error.zig");
const tool_catalog = @import("tool_catalog.zig");
const execution_effect = @import("metacodes-guard").core.execution_effect;
const read_artifact = @import("../tools/read_artifact.zig");
const tt = @import("metacodes-base").tools.test_tmp; // 测试 fixture 路径归一(Windows 反斜杠 vs JSON 转义)

/// 给任意 allocator 加互斥视图。ArenaAllocator 只隔离自己的链表元数据，它增长时仍会
/// 调后备 allocator；多个 worker 直接以同一个 session arena 为后备会破坏 arena 状态。
/// 该包装只活在一次并发 batch 内，所有 worker join 后才销毁，因此 ptr 生命周期稳定。
const LockedAllocator = struct {
    child: std.mem.Allocator,
    mutex: platform.sync.Mutex = .{},

    fn allocator(self: *LockedAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn cast(ctx: *anyopaque) *LockedAllocator {
        return @ptrCast(@alignCast(ctx));
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self = cast(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child.rawAlloc(len, alignment, ret_addr);
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self = cast(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self = cast(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self = cast(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

pub const MAX_TOOL_CONCURRENCY: usize = 8;
pub const MAX_TOOL_ERROR_PAYLOAD_BYTES_V1: usize = 1024 * 1024;

/// 单个 tool 的执行决定 + 结果槽位。
pub const Slot = struct {
    /// 权限决定:.run=执行,.denied=已被拒(content 已填错误 json,owned)。
    decision: enum { run, denied, deferred },
    name: []const u8, // borrowed(指向 conversation 的 tool_use)
    id: []const u8, // borrowed
    input: []const u8, // borrowed
    /// Canonical arguments (including PreToolUse rewrites), owned by this slot.
    admitted_input: ?[]u8 = null,
    write_binding: tools_mod.WriteBinding = .none,
    admitted_root: []const u8 = "",
    /// 执行后填:成功内容 或 错误内容(均 owned by caller allocator)。
    content: ?[]u8 = null,
    /// Sealed handle published at the batch commit boundary; deinit discards
    /// it so fatal batches leave no unreferenced CAS artifact (#45).
    sealed: tool_result.SealedHandles = .{},
    is_error: bool = false,
    /// 执行耗时(ms),runJob 填。供 tool_card 显示真实耗时(0 = 未执行/被拒)。
    elapsed_ms: u64 = 0,
    /// L3 挂起:工具返 error.UiPending(异步 custom UI 未完成)→ runJob 置此并填 pending_kind/
    /// payload(从 ctx.pending_request 取,dupe 到父 allocator 逃逸)。content 留 null(无结果)。
    /// agent_loop 扫到 pending → emit ui_request_pending + 整轮挂起(stop_reason=.suspended)。
    pending: bool = false,
    pending_kind: ?[]u8 = null,
    pending_payload: ?[]u8 = null,
    /// Successful built-in file references owned by the parent allocator.
    file_refs: ?[]file_reference.FileReference = null,
    /// Actual per-file modifications produced by this slot's dispatch (owned by
    /// the parent allocator). See core/file_change.zig.
    file_changes: ?[]file_change.Record = null,
    file_changes_overflow: bool = false,
    file_changes_lost: bool = false,
    /// This slot's file-change evidence has already been delivered (event +
    /// journal) and released. Makes the agent loop's drain genuinely idempotent
    /// rather than relying on `file_changes == null`, which a denied slot would
    /// otherwise re-synthesize on a second pass.
    file_changes_drained: bool = false,
    /// P0.4:该 slot 的结果已由流式预取(stream_prefetch)填好 → executeSlots 跳过,不重复执行。
    prefetched: bool = false,
    /// Typed effect copied from the real dispatch observation. It is consumed
    /// by run-local observers only; it is never model-visible.
    effect: ?tool_observation.Effect = null,
    effect_valid: bool = true,

    /// 释放全部 slot-owned payload(content/pending_kind/pending_payload)并置 null。
    /// agent_loop 用单个 defer 遍历调用,覆盖**所有**退出路径(正常/挂起/fatal/错误);
    /// 已转移 ownership 的字段(takeContent 置 null)天然跳过。
    pub fn deinit(self: *Slot, allocator: std.mem.Allocator) void {
        if (self.admitted_input) |input| allocator.free(input);
        self.admitted_input = null;
        self.write_binding.deinit(allocator);
        self.sealed.deinit();
        if (self.content) |c| allocator.free(c);
        self.content = null;
        if (self.pending_kind) |k| allocator.free(k);
        self.pending_kind = null;
        if (self.pending_payload) |p| allocator.free(p);
        self.pending_payload = null;
        if (self.file_refs) |refs| {
            for (refs) |*ref| ref.deinit(allocator);
            allocator.free(refs);
        }
        self.file_refs = null;
        if (self.file_changes) |changes| file_change.freeRecords(allocator, changes);
        self.file_changes = null;
    }

    /// 转移 content ownership 给调用方并置 null——转移即置空,杜绝与 deinit 双释放。
    pub fn takeContent(self: *Slot) ?[]u8 {
        const c = self.content;
        self.content = null;
        return c;
    }
};

/// Publish every sealed result of a batch that completed without a fatal.
/// This is the one place a native tool's large result enters the CAS: the
/// publish and the Conversation reference that justifies it happen in the same
/// turn, so a batch that ended earlier leaves nothing behind (#45). The
/// content already is the envelope for the sealed receipt, and the envelope
/// rendered before publication is byte-identical to the one rendered after,
/// so success changes nothing the model sees. A publication that fails is
/// resolved per slot with the policy the tool layer used to apply at
/// execution time: the bytes come back inline when
/// `result_budget.retainInlineAfterFailedPublish` allows it, otherwise the
/// slot becomes a bounded tool error. The handle is released either way.
pub fn publishSealedResults(slots: []Slot, allocator: std.mem.Allocator, rid: log.RequestId) !void {
    for (slots) |*slot| {
        if (slot.sealed.isEmpty()) continue;
        var handles = slot.sealed.take();
        defer handles.deinit();
        // A slot carries either the one handle of a `.sealed` body or the
        // attachments of an inline body (#73); a body is one or the other.
        if (handles.items[0]) |*handle| if (handle.attachment_label == null) {
            if (handle.spool.publish()) |_| continue else |err| {
                const bytes = handle.spool.receipt().bytes;
                const retain = result_budget.retainInlineAfterFailedPublish(err, bytes, handle.capture_complete, handle.retain_inline_ceiling);
                if (retain) {
                    if (handle.spool.readAllAlloc(allocator)) |inline_bytes| {
                        if (slot.content) |old| allocator.free(old);
                        slot.content = inline_bytes;
                        slot.is_error = false;
                        log.warnId("agent", rid, "sealed result of {s} could not be published ({s}); retained inline", .{ slot.name, @errorName(err) });
                        continue;
                    } else |read_err| {
                        log.warnId("agent", rid, "sealed result of {s} could not be read back ({s}) after a failed publish ({s})", .{ slot.name, @errorName(read_err), @errorName(err) });
                    }
                }
                if (slot.content) |old| allocator.free(old);
                slot.content = try tool_error.errorToJson("ArtifactPublishFailed", "artifact publication for {s} failed at the batch commit boundary ({s}); the result was not retained, retry the call", .{ slot.name, @errorName(err) }, allocator);
                slot.is_error = true;
                log.warnId("agent", rid, "sealed result of {s} could not be published ({s}); reported as a tool error", .{ slot.name, @errorName(err) });
                continue;
            }
        };
        // Attachments: publish each; a failure withdraws that channel's id
        // from the body instead of promising a blob that does not exist.
        const content = slot.content orelse continue;
        slot.content = try tool_result.resolveAttachments(allocator, content, &handles);
    }
}

/// What one turn's recovery-read planning decided (#40).
pub const RecoveryPlan = struct {
    /// `result_budget.recoveryAllowanceBytes`: half the turn budget.
    allowance_bytes: usize,
    /// `result_budget.recoveryReadCost`: what every ReadArtifact call is charged.
    cost_bytes: usize,
    /// Cost of the calls that will run; deferred calls are never charged.
    charged_bytes: usize,
    deferred_count: usize,
};

/// Decide, before anything executes, which `ReadArtifact` calls of this turn
/// run and which are deferred. Slots are walked in order and each running
/// call is charged its upper bound; once the allowance is spent every later
/// call is marked `.deferred` (nothing else on the slot is touched). Doing this
/// in slot order at the upper bound, ahead of any thread, keeps the outcome a
/// pure function of the request: `ReadArtifact` results are projection-exempt
/// (spilling one would recurse), so this is the only bound on what they cost,
/// and provider-visible bytes must not depend on scheduling.
pub fn planRecoveryAllowance(slots: []Slot, budget: result_budget.Budget) RecoveryPlan {
    const allowance = result_budget.recoveryAllowanceBytes(budget);
    const cost = result_budget.recoveryReadCost(budget);
    var charged: usize = 0;
    var deferred: usize = 0;
    for (slots) |*slot| {
        if (slot.decision != .run or !std.mem.eql(u8, slot.name, "ReadArtifact")) continue;
        if (charged +| cost <= allowance) charged += cost else {
            slot.decision = .deferred;
            deferred += 1;
        }
    }
    return .{ .allowance_bytes = allowance, .cost_bytes = cost, .charged_bytes = charged, .deferred_count = deferred };
}

/// The bounded body a deferred `ReadArtifact` call receives instead of data:
/// the call's own artifact id and offset (so the model can resume exactly
/// there next turn), the allowance, and what the served calls already cost.
/// The id is untrusted model input and goes through the JSON encoder; every
/// other field is a number or a fixed string, so the body cannot grow.
pub fn renderRecoveryDeferral(allocator: std.mem.Allocator, input: []const u8, plan: RecoveryPlan, charged_before: usize) ![]u8 {
    const req = try read_artifact.describeRequest(allocator, input);
    defer req.deinit(allocator);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"error\":\"recovery_allowance_exhausted\",\"artifact_id\":");
    if (req.artifact_id) |id| try util_json.writeJsonString(w, id) else try w.writeAll("null");
    try w.print(
        ",\"offset\":{d},\"allowance_bytes\":{d},\"charged_bytes\":{d}," ++
            "\"hint\":\"the recovery allowance for this turn is spent; call ReadArtifact again from this offset in the next turn\"}}",
        .{ req.offset, plan.allowance_bytes, charged_before },
    );
    return out.toOwnedSlice();
}

test "recovery planner defers in slot order" {
    const b = result_budget.Budget{ .per_result_bytes = 25_000, .per_turn_bytes = 204_800 };
    var slots: [9]Slot = undefined;
    for (&slots, 0..) |*s, i| s.* = .{ .name = "ReadArtifact", .id = "", .input = "{}", .decision = if (i == 8) .denied else .run };
    const p = planRecoveryAllowance(&slots, b);
    try std.testing.expectEqual(@as(usize, 4), p.deferred_count);
    try std.testing.expectEqual(@as(usize, 100_000), p.charged_bytes);
    for (slots[0..4]) |s| try std.testing.expectEqual(.run, s.decision);
    for (slots[4..8]) |s| try std.testing.expectEqual(.deferred, s.decision);
    try std.testing.expectEqual(.denied, slots[8].decision);
}

test "renderRecoveryDeferral emits complete JSON" {
    const a = std.testing.allocator;
    const plan = RecoveryPlan{ .allowance_bytes = 102400, .cost_bytes = 25000, .charged_bytes = 100000, .deferred_count = 1 };
    const id = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const body = try renderRecoveryDeferral(a, "{\"artifact_id\":\"" ++ id ++ "\",\"offset\":4096}", plan, 100000);
    defer a.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(id, parsed.value.object.get("artifact_id").?.string);
    try std.testing.expectEqual(@as(i64, 4096), parsed.value.object.get("offset").?.integer);
    try std.testing.expectEqual(@as(i64, 102400), parsed.value.object.get("allowance_bytes").?.integer);
    try std.testing.expectEqual(@as(i64, 100000), parsed.value.object.get("charged_bytes").?.integer);
}

test "renderRecoveryDeferral escapes artifact id" {
    const a = std.testing.allocator;
    const plan = RecoveryPlan{ .allowance_bytes = 1, .cost_bytes = 1, .charged_bytes = 1, .deferred_count = 1 };
    const body = try renderRecoveryDeferral(a, "{\"artifact_id\":\"a\\\\b\\\"c\"}", plan, 1);
    defer a.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("a\\b\"c", parsed.value.object.get("artifact_id").?.string);
}

/// 一个并发 job 的输入(safe 批用)。
const Job = struct {
    slot: *Slot,
    ctx: *const ToolContext, // 共享(只读字段 + 线程安全的 read_state)
    parent_allocator: std.mem.Allocator,
    rid: log.RequestId,
    done: bool = false,
    /// Host 工具 fatal:runJob 置位,executeSlots join 后汇聚为 error.HostToolFatal。
    fatal: bool = false,
    /// 本地复制/编码 OOM 是 Run 级失败，不得伪装成模型可见 tool error。
    out_of_memory: bool = false,
    completion: ?*CompletionQueue = null,
    window_index: usize = 0,
};

pub const SlotObserver = struct {
    ctx: *anyopaque,
    onStartFn: ?*const fn (ctx: *anyopaque, slot_index: usize, slot: *const Slot) void = null,
    onCompleteFn: *const fn (ctx: *anyopaque, slot_index: usize, slot: *const Slot, failed: bool) void,

    fn notifyStart(self: SlotObserver, slot_index: usize, slot: *const Slot) void {
        if (self.onStartFn) |cb| cb(self.ctx, slot_index, slot);
    }

    fn notify(self: SlotObserver, slot_index: usize, slot: *const Slot, failed: bool) void {
        self.onCompleteFn(self.ctx, slot_index, slot, failed);
    }
};

const CompletionQueue = struct {
    mutex: platform.sync.Mutex = .{},
    cond: platform.sync.Condition = .{},
    indices: []usize,
    head: usize = 0,
    tail: usize = 0,

    fn push(self: *CompletionQueue, index: usize) void {
        self.mutex.lock();
        self.indices[self.tail] = index;
        self.tail += 1;
        self.cond.signal();
        self.mutex.unlock();
    }

    fn pop(self: *CompletionQueue) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.head == self.tail) self.cond.wait(&self.mutex);
        const index = self.indices[self.head];
        self.head += 1;
        return index;
    }
};

const NotifyContext = struct {
    all_slots: []const Slot,
    observer: ?SlotObserver,

    fn slotIndex(self: NotifyContext, slot: *const Slot) usize {
        return (@intFromPtr(slot) - @intFromPtr(self.all_slots.ptr)) / @sizeOf(Slot);
    }
};

/// 单个工具执行的结果(所有 owned 字段挂 parent_allocator,逃逸内部 arena)。
pub const OneResult = union(enum) {
    /// 正常完成(成功或工具级错误)。
    done: struct {
        content: ?[]u8,
        is_error: bool,
        elapsed_ms: u64,
        file_refs: ?[]file_reference.FileReference = null,
        effect: ?tool_observation.Effect = null,
        effect_valid: bool = true,
        /// Actual per-file modifications on the supported contract (owned by
        /// the parent allocator). Null = this dispatch changed no file.
        file_changes: ?[]file_change.Record = null,
        /// The dispatch modified more files than it could report, or a copy
        /// failed. Travels with the result so a consumer says "incomplete".
        file_changes_overflow: bool = false,
        file_changes_lost: bool = false,
        sealed: tool_result.SealedHandles = .{},
    },
    /// L3 挂起:工具发起 custom UI(error.UiPending)。kind/payload owned by parent_allocator。
    pending: struct { kind: ?[]u8, payload: ?[]u8, elapsed_ms: u64 },
    /// Host 工具 fatal:不组装 tool_result,逐层显式传递至 agent loop 映射为
    /// error.HostToolFatal(→ poisonRun)。盘上的 effect 可能已经发生，因此该终态必须
    /// 携带已收集的 file-change evidence，不能用无 payload tag 抹掉事实。
    host_fatal: struct {
        file_changes: ?[]file_change.Record = null,
        file_changes_overflow: bool = false,
        file_changes_lost: bool = false,
    },

    /// Release the file-change records a `.done` result carries. `Slot.deinit`
    /// does this for the agent-loop path; direct `executeOne` consumers (tests,
    /// embedders) call it themselves.
    pub fn freeFileChanges(self: OneResult, allocator: std.mem.Allocator) void {
        switch (self) {
            .done => |d| {
                if (d.file_changes) |changes| file_change.freeRecords(allocator, changes);
                var handles = d.sealed;
                handles.deinit();
            },
            .host_fatal => |fatal| if (fatal.file_changes) |changes| file_change.freeRecords(allocator, changes),
            .pending => {},
        }
    }
};

/// Per-dispatch accumulator installed by `tool_exec.executeOne`. It copies each
/// draft into `allocator` (the parent allocator) so records outlive the tool's
/// arena.
///
/// Recording never fails a tool: a copy that cannot be made sets `lost`, as does
/// a tool that says it could not observe everything it may have changed
/// (`file_change.Sink.noteIncomplete`); an over-cap publication sets `overflow`. Both travel
/// with the result — even with no record at all — so a consumer can say
/// "incomplete" instead of quietly showing less than happened.
pub const Collector = struct {
    allocator: std.mem.Allocator,
    ctx: *const ToolContext,
    tool: []const u8,
    tool_use_id: []const u8,
    agent_depth: u8,
    items: std.ArrayList(file_change.Record) = .empty,
    overflow: bool = false,
    lost: bool = false,

    pub fn sink(self: *Collector) file_change.Sink {
        return .{ .ctx = @ptrCast(self), .publishFn = publishTrampoline, .incompleteFn = incompleteTrampoline };
    }

    fn publishTrampoline(ctx: *anyopaque, draft: file_change.Draft) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        self.publish(draft);
    }

    fn incompleteTrampoline(ctx: *anyopaque) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        self.lost = true;
    }

    pub fn publish(self: *Collector, draft: file_change.Draft) void {
        if (self.items.items.len >= file_change.MAX_FILE_CHANGES_PER_TOOL_RESULT_V1) {
            self.overflow = true;
            return;
        }
        const record = self.build(draft) catch {
            self.lost = true;
            return;
        };
        var owned = record;
        self.items.append(self.allocator, owned) catch {
            owned.deinit(self.allocator);
            self.lost = true;
        };
    }

    fn build(self: *Collector, draft: file_change.Draft) !file_change.Record {
        const target = (try file_reference.classifyPath(self.allocator, self.ctx, draft.path, .unobserved)) orelse
            return error.UnclassifiablePath;
        defer self.allocator.free(target.path);
        const locator = try locatorFor(self.allocator, target);
        errdefer freeLocator(self.allocator, locator);

        var from_locator: ?file_reference.Locator = null;
        errdefer if (from_locator) |loc| freeLocator(self.allocator, loc);
        if (draft.from_path) |from| {
            if (try file_reference.classifyPath(self.allocator, self.ctx, from, .unobserved)) |from_target| {
                defer self.allocator.free(from_target.path);
                from_locator = try locatorFor(self.allocator, from_target);
            }
        }

        const tool = try self.allocator.dupe(u8, self.tool);
        errdefer self.allocator.free(tool);
        const tool_use_id = try self.allocator.dupe(u8, self.tool_use_id);
        errdefer self.allocator.free(tool_use_id);

        var diff_complete = draft.diff_complete;
        var diff: ?[]const u8 = null;
        if (draft.unified_diff) |raw| {
            if (raw.len > file_change.MAX_UNIFIED_DIFF_BYTES_V1) {
                diff = try self.allocator.dupe(u8, raw[0..file_change.MAX_UNIFIED_DIFF_BYTES_V1]);
                diff_complete = false;
            } else {
                diff = try self.allocator.dupe(u8, raw);
            }
        } else if (draft.status.changedDisk() and draft.kind != .deleted) {
            // A real content change with no diff attached is incomplete
            // evidence; say so rather than letting the consumer read the
            // missing diff as "nothing changed".
            diff_complete = false;
        }

        return .{
            .locator = locator,
            .from_locator = from_locator,
            .kind = draft.kind,
            .status = draft.status,
            .tool = tool,
            .tool_use_id = tool_use_id,
            .agent_depth = self.agent_depth,
            .before_bytes = draft.before_bytes,
            .after_bytes = draft.after_bytes,
            .unified_diff = diff,
            .diff_complete = diff_complete,
        };
    }

    /// Transfer the collected records to the caller. The collector is **always**
    /// left empty — including when the transfer itself fails — so a later
    /// `deinit` is a no-op, a caller without a `defer deinit` cannot leak, and a
    /// double free is impossible. A failed transfer sets `lost`; it never
    /// silently reports "nothing changed".
    pub fn toOwnedSlice(self: *Collector) ?[]file_change.Record {
        if (self.items.items.len == 0) return null;
        return self.items.toOwnedSlice(self.allocator) catch {
            for (self.items.items) |*r| r.deinit(self.allocator);
            self.items.clearRetainingCapacity();
            self.lost = true;
            return null;
        };
    }

    pub fn deinit(self: *Collector) void {
        for (self.items.items) |*r| r.deinit(self.allocator);
        self.items.deinit(self.allocator);
    }
};

fn locatorFor(
    allocator: std.mem.Allocator,
    target: file_reference.ResolvedFileTarget,
) !file_reference.Locator {
    return switch (target.locator_kind) {
        .workspace_path => .{ .workspace_path = try allocator.dupe(u8, target.path) },
        .absolute_path => .{ .absolute_path = try allocator.dupe(u8, target.path) },
        .uri => .{ .uri = try allocator.dupe(u8, target.path) },
    };
}

fn freeLocator(allocator: std.mem.Allocator, locator: file_reference.Locator) void {
    switch (locator) {
        inline else => |value| allocator.free(value),
    }
}

fn hostFatalResult(collector: *Collector) OneResult {
    // `toOwnedSlice` can set `lost`, so take first and snapshot flags only
    // afterwards. Do not rely on struct-field evaluation order here.
    const changes = collector.toOwnedSlice();
    return .{ .host_fatal = .{
        .file_changes = changes,
        .file_changes_overflow = collector.overflow,
        .file_changes_lost = collector.lost,
    } };
}

fn emitDispatchStarted(
    ctx: *const ToolContext,
    id: []const u8,
    requested_name: []const u8,
    dispatched_name: []const u8,
    input: []const u8,
    replay: execution_effect.ReplayPolicy,
    file_target_state: tool_observation.FileTargetState,
    within_root: bool,
) bool {
    const sink = ctx.tool_observer orelse return true;
    return sink.emit(.{ .dispatch_started = .{
        .id = id,
        .requested_name = requested_name,
        .dispatched_name = dispatched_name,
        .origin = ctx.tool_observation_origin,
        .agent_depth = ctx.agent_depth,
        .input_bytes = input.len,
        .input_sha256 = tool_observation.sha256Hex(input),
        .replay = replay,
        .file_target_state = file_target_state,
        .within_root = within_root,
    } });
}

fn emitDispatchFinished(
    ctx: *const ToolContext,
    id: []const u8,
    requested_name: []const u8,
    dispatched_name: []const u8,
    outcome: tool_observation.Outcome,
    error_code: ?[]const u8,
    elapsed_ms: u64,
    result: ?[]const u8,
    effect_slot: tool_observation.EffectSlot,
) bool {
    const sink = ctx.tool_observer orelse return true;
    return sink.emit(.{ .dispatch_finished = .{
        .id = id,
        .requested_name = requested_name,
        .dispatched_name = dispatched_name,
        .origin = ctx.tool_observation_origin,
        .agent_depth = ctx.agent_depth,
        .outcome = outcome,
        .error_code = error_code,
        .elapsed_ms = elapsed_ms,
        .result_present = result != null,
        .result_bytes = if (result) |bytes| bytes.len else 0,
        .result_sha256 = if (result) |bytes|
            tool_observation.sha256Hex(bytes)
        else
            [_]u8{'0'} ** 64,
        .effect = effect_slot.effect,
        .effect_valid = effect_slot.valid,
    } });
}

/// Keeps the actual-dispatch observation pair structurally closed. Explicit
/// terminal outcomes still carry the useful code/result; the defer is a final
/// defense against a future early-return branch silently losing its finish.
const DispatchObservation = struct {
    ctx: *const ToolContext,
    id: []const u8,
    requested_name: []const u8,
    dispatched_name: []const u8,
    started_at_ms: i64,
    effect_slot: *tool_observation.EffectSlot,
    started: bool = false,
    terminal_attempted: bool = false,
    input_bytes: usize = 0,
    file_target_state: @import("metacodes-guard").core.project_rule_spec.FileTargetState = .unobserved,
    // 与 file_target_state 同源(分类器判定)。事件 struct 的 within_root 带
    // 默认 true——发射时不显式传值 = journal 恒记 true(2026-08-17 复审:两次
    // /tmp 根外拦截被记成 within_root=true,内核判对了但审计字段说谎)。
    within_root: bool = true,
    project_pre_signal: ?project_gate_protocol.PreSignal = null,
    replay: execution_effect.ReplayPolicy = .never,
    boundary_started: bool = false,
    /// Borrowed from `start` for the plaintext tap; outlives the dispatch.
    input: []const u8 = "",

    fn start(self: *DispatchObservation, input: []const u8) bool {
        if (!emitDispatchStarted(
            self.ctx,
            self.id,
            self.requested_name,
            self.dispatched_name,
            input,
            self.replay,
            self.file_target_state,
            self.within_root,
        )) return false;
        self.input_bytes = input.len;
        self.input = input;
        self.started = true;
        if (self.ctx.execution_boundary) |boundary| {
            if (!boundary.emit(.{ .before = .{ .tool_dispatch = .{
                .id_sha256 = tool_observation.sha256Hex(self.id),
                .input_sha256 = tool_observation.sha256Hex(input),
                .replay = self.replay,
            } } })) {
                _ = self.finish(.host_fatal, "ExecutionBoundaryRejected", null);
                return false;
            }
            self.boundary_started = true;
        }
        return true;
    }

    fn finish(
        self: *DispatchObservation,
        outcome: tool_observation.Outcome,
        error_code: ?[]const u8,
        result: ?[]const u8,
    ) bool {
        // This protocol protects production evidence, so duplicate/unstarted
        // terminal attempts must fail closed in Release builds too; a Debug
        // assertion alone would compile the guard away.
        if (!self.started or self.terminal_attempted) return false;
        self.terminal_attempted = true;
        reobserveFileEffect(self.effect_slot);
        const elapsed: u64 = @intCast(@max(util_time.nowMs() - self.started_at_ms, 0));
        const formal = if (self.ctx.project_rule_gate) |gate| gate.post(.{
            .pre = self.project_pre_signal orelse return false,
            .outcome = outcome,
            .effect = self.effect_slot.effect,
            .effect_valid = self.effect_slot.valid,
        }) else project_gate_protocol.Result.admit;
        // Formal admission precedes terminal acceptance, but the already-real
        // outcome must still be durably recorded even when the gate blocks or
        // faults.  This ordering prevents an observation sink from treating a
        // side effect as accepted before the fixed kernel has judged it while
        // preserving the evidence needed for recovery and a future candidate.
        const observed = emitDispatchFinished(
            self.ctx,
            self.id,
            self.requested_name,
            self.dispatched_name,
            outcome,
            error_code,
            elapsed,
            result,
            self.effect_slot.*,
        );
        if (observed) if (self.ctx.tool_observer) |sink| sink.tap(.{
            .id = self.id,
            .dispatched_name = self.dispatched_name,
            .origin = self.ctx.tool_observation_origin,
            .agent_depth = self.ctx.agent_depth,
            .outcome = outcome,
            .input = self.input,
            .result = result,
        });
        var boundary_observed = true;
        if (self.boundary_started) {
            const boundary = self.ctx.execution_boundary.?;
            const boundary_outcome: @FieldType(execution_effect.ToolDispatchFinished, "outcome") = switch (outcome) {
                .succeeded => .succeeded,
                .pending => .pending,
                .tool_error, .host_failed, .host_rejected, .host_fatal => .failed,
            };
            boundary_observed = boundary.emit(.{ .after = .{ .tool_dispatch = .{
                .id_sha256 = tool_observation.sha256Hex(self.id),
                .outcome = boundary_outcome,
            } } });
        }
        // The effect result is evidence about what actually happened. Formal
        // admission is a later governance verdict and must not erase that
        // terminal boundary when it blocks or faults.
        return observed and boundary_observed and formal == .admit;
    }

    fn ensureTerminal(self: *DispatchObservation) void {
        if (!self.started or self.terminal_attempted) return;
        _ = self.finish(.host_fatal, "DispatchObservationUnwound", null);
    }
};

fn reobserveFileEffect(slot: *tool_observation.EffectSlot) void {
    const effect = slot.effect orelse return;
    const mutation = switch (effect) {
        .file_mutation_v1 => |value| value,
        .file_mutation_v2 => return,
    };
    const unavailable = tool_observation.FileReobservationV1{
        .state = .unavailable,
        .observed_sha256 = [_]u8{'0'} ** 64,
        .observed_bytes = 0,
    };
    const path = slot.filePath() orelse {
        slot.effect = .{ .file_mutation_v2 = .{
            .mutation = mutation,
            .reobservation = unavailable,
        } };
        return;
    };
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len >= path_buf.len) {
        slot.effect = .{ .file_mutation_v2 = .{ .mutation = mutation, .reobservation = unavailable } };
        return;
    }
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const opened = pfs.open(@ptrCast(&path_buf), pfs.nonBlocking(.{ .ACCMODE = .RDONLY, .NOFOLLOW = true }), 0);
    if (opened < 0) {
        slot.effect = .{ .file_mutation_v2 = .{ .mutation = mutation, .reobservation = unavailable } };
        return;
    }
    const fd = switch (pfs.settleOpened(opened)) {
        .file => |file| file,
        .special => {
            slot.effect = .{ .file_mutation_v2 = .{ .mutation = mutation, .reobservation = unavailable } };
            return;
        },
    };
    defer _ = pfs.close(fd);
    const before = pfs.fileInfo(fd) catch {
        slot.effect = .{ .file_mutation_v2 = .{ .mutation = mutation, .reobservation = unavailable } };
        return;
    };
    if (!before.is_regular or before.size > std.math.maxInt(usize)) {
        slot.effect = .{ .file_mutation_v2 = .{ .mutation = mutation, .reobservation = unavailable } };
        return;
    }
    const observed_bytes: usize = @intCast(before.size);
    if (observed_bytes != mutation.after_bytes) {
        slot.effect = .{ .file_mutation_v2 = .{
            .mutation = mutation,
            .reobservation = .{
                .state = .mismatched,
                .observed_sha256 = [_]u8{'0'} ** 64,
                .observed_bytes = observed_bytes,
            },
        } };
        return;
    }
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const count = pfs.read(fd, &buffer);
        if (count < 0) {
            slot.effect = .{ .file_mutation_v2 = .{ .mutation = mutation, .reobservation = unavailable } };
            return;
        }
        if (count == 0) break;
        const n: usize = @intCast(count);
        total += n;
        if (total > observed_bytes) {
            slot.effect = .{ .file_mutation_v2 = .{ .mutation = mutation, .reobservation = unavailable } };
            return;
        }
        hasher.update(buffer[0..n]);
    }
    const after = pfs.fileInfo(fd) catch {
        slot.effect = .{ .file_mutation_v2 = .{ .mutation = mutation, .reobservation = unavailable } };
        return;
    };
    if (!after.is_regular or after.size != before.size or total != observed_bytes) {
        slot.effect = .{ .file_mutation_v2 = .{ .mutation = mutation, .reobservation = unavailable } };
        return;
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const observed_sha256 = std.fmt.bytesToHex(digest, .lower);
    slot.effect = .{ .file_mutation_v2 = .{
        .mutation = mutation,
        .reobservation = .{
            .state = if (std.mem.eql(u8, &observed_sha256, &mutation.after_sha256)) .matched else .mismatched,
            .observed_sha256 = observed_sha256,
            .observed_bytes = observed_bytes,
        },
    } };
}

const ObservationCapture = struct {
    mutex: platform.sync.Mutex = .{},
    starts: usize = 0,
    finishes: usize = 0,
    depth: u8 = 0,
    origin: tool_observation.Origin = .authoritative,
    outcome: tool_observation.Outcome = .tool_error,
    effect: ?tool_observation.Effect = null,
    effect_valid: bool = false,
    accept_start: bool = true,
    accept_finish: bool = true,
    saw_name_repair: bool = false,
    dispatched_as_write: bool = false,

    fn sink(self: *ObservationCapture) tools_mod.ToolObservationSink {
        return .{ .ctx = @ptrCast(self), .emitFn = emit };
    }

    fn emit(raw: *anyopaque, event: tool_observation.Event) bool {
        const self: *ObservationCapture = @ptrCast(@alignCast(raw));
        self.mutex.lock();
        defer self.mutex.unlock();
        switch (event) {
            .rule_filter, .rule_coverage_gap, .rule_bounds_overflow, .verification_final_gate, .requirement_ledger, .delivery_cadence, .progress_updates, .stall_gate, .check_gate, .isolated_verifier, .learning_turn, .test_integrity, .test_weakening_candidate, .formal_decision, .formal_decision_batch, .system_one_decision => return true,
            .dispatch_started => |started| {
                self.starts += 1;
                self.depth = started.agent_depth;
                self.origin = started.origin;
                self.saw_name_repair = !std.mem.eql(u8, started.requested_name, started.dispatched_name);
                self.dispatched_as_write = std.mem.eql(u8, started.dispatched_name, "Write");
                return self.accept_start;
            },
            .dispatch_finished => |finished| {
                self.finishes += 1;
                self.depth = finished.agent_depth;
                self.origin = finished.origin;
                self.outcome = finished.outcome;
                self.effect = finished.effect;
                self.effect_valid = finished.effect_valid;
                return self.accept_finish;
            },
        }
    }
};

/// **单一工具执行入口**——executeSlots(串行/并发批)与 stream_prefetch(边流边执行)共用,
/// 保证两条路径的执行语义/错误处理**完全一致**(消除历史"行为分叉":富错误 detail、UnknownTool
/// 引导、大结果落盘、UiPending 控制信号、计时)。每次自建 arena 规避 GPA 并发;结果 dupe 逃逸。
/// id 用于 progress 路由(progress_tool_id);rid 用于日志。
pub fn executeOne(
    base_ctx: *const ToolContext,
    name: []const u8,
    input: []const u8,
    id: []const u8,
    parent_allocator: std.mem.Allocator,
    rid: log.RequestId,
) error{OutOfMemory}!OneResult {
    const t_start = util_time.nowMs();
    var arena = std.heap.ArenaAllocator.init(parent_allocator);
    defer arena.deinit();
    var job_ctx = base_ctx.*;
    job_ctx.allocator = arena.allocator();
    // The working root can move mid-Run (EnterWorktree / ExitWorktree): each call
    // starts from the host's current root, not the one the Run began with. The
    // host never frees a root it handed out, so the borrow outlives the call.
    if (base_ctx.host_services) |hs| if (hs.workingRoot()) |root| {
        job_ctx.cwd_abs = root;
    };
    // per-toolUse 进度路由:盖上本 tool_use id,reportProgress 据此找对应卡。
    job_ctx.progress_tool_id = id;
    // 富错误 detail 槽:工具可在抛错前写入,替代通用 "X failed with Y"。
    var err_detail: ?[]const u8 = null;
    job_ctx.error_detail = &err_detail;
    // L3 挂起槽:工具发起 custom UI 拿到 .pending → 写 {kind,payload} 进这里 + 返 error.UiPending。
    var pending_req: ?tools_mod.PendingRequest = null;
    job_ctx.pending_request = &pending_req;
    // Naming the buffer keeps Zig from copying the slot out of a 4 KiB
    // read-only constant (doc/PERF_MEMORY_PRINCIPLES.md §3g).
    var effect_slot: tool_observation.EffectSlot = .{ .file_path = undefined };
    job_ctx.effect_slot = &effect_slot;
    // Per-dispatch file-change collector. It copies into `parent_allocator`, so
    // records outlive the arena above; `defer deinit` covers every early return
    // and `takeFileChanges` empties it on the paths that hand ownership on.
    var change_collector = Collector{
        .allocator = parent_allocator,
        .ctx = &job_ctx,
        .tool = name,
        .tool_use_id = id,
        .agent_depth = base_ctx.agent_depth,
    };
    defer change_collector.deinit();
    job_ctx.file_change_sink = change_collector.sink();
    // Built-in/dynamic dispatch performs deterministic name normalization;
    // host Session dispatch deliberately receives the exact advertised name.
    // Preserve both so evidence never attributes a repaired call to the model.
    var dispatched_name = if (job_ctx.tool_dispatcher != null)
        name
    else
        tools_mod.resolveToolNameExact(&job_ctx, name) orelse name;
    var dispatch_input = input;
    var dispatch_observation = DispatchObservation{
        .ctx = &job_ctx,
        .id = id,
        .requested_name = name,
        .dispatched_name = dispatched_name,
        .started_at_ms = t_start,
        .effect_slot = &effect_slot,
        .replay = execution_effect.resolveWithoutEvidence(if (job_ctx.tool_dispatcher) |dispatcher|
            dispatcher.replayDeclaration(dispatched_name)
        else if (tools_mod.getTool(dispatched_name)) |entry|
            entry.replay
        else
            .never),
    };
    const builtin_file_tool = isBuiltinFileTool(&job_ctx, dispatched_name);

    log.infoId("agent", rid, "tool.exec start(par) name={s} id={s}", .{ name, id });
    if (job_ctx.execution_policy) |policy| {
        if (!policy.allowsInvocation(name, input)) {
            const elapsed: u64 = @intCast(@max(util_time.nowMs() - t_start, 0));
            const denied = @import("tool_error.zig").errorToJson(
                "ToolPolicyDenied",
                "Tool '{s}' is outside the current execution policy",
                .{name},
                parent_allocator,
            ) catch return error.OutOfMemory;
            log.warnId(
                "agent",
                rid,
                "tool.exec POLICY-DENIED name={s} duration_ms={d}",
                .{ name, elapsed },
            );
            synthesizeFileChange(
                &change_collector,
                &job_ctx,
                dispatched_name,
                builtin_file_tool,
                dispatch_input,
                dispatch_observation.file_target_state,
                effect_slot.effect != null,
                .rejected,
            );
            return .{ .done = .{
                .content = denied,
                .is_error = true,
                .elapsed_ms = elapsed,
                .file_changes = change_collector.toOwnedSlice(),
                .file_changes_overflow = change_collector.overflow,
                .file_changes_lost = change_collector.lost,
            } };
        }
    }
    // Auto source-CAS lowering must not turn a malformed model-authored Write
    // into a well-typed host-authored Edit.  The ordinary dispatcher performs
    // these same checks, but lowering happens before it.  Validate every
    // native built-in Write at this boundary so signal-only and governed Runs
    // retain identical schema-first semantics. An embedding Session owns its
    // advertised schema. No formal obligation or dispatch-start evidence is
    // emitted for an input that never reached a valid dispatcher invocation.
    if (job_ctx.tool_dispatcher == null and
        std.mem.eql(u8, dispatched_name, "Write"))
    {
        tools_mod.validateRequired("Write", input) catch |err|
            return invalidNativeWriteArgsResult(
                name,
                err,
                parent_allocator,
                t_start,
                rid,
            );
        tools_mod.validateTypes("Write", input) catch |err|
            return invalidNativeWriteArgsResult(
                name,
                err,
                parent_allocator,
                t_start,
                rid,
            );
    }
    // Formal rule/observer runs use the complete pre-dispatch sensor. Ordinary
    // AgentCore file-reference runs use only the bounded target-state sensor;
    // neither path is enabled or disabled by the other path's policy switch.
    var project_pre_signal: ?project_gate_protocol.PreSignal = null;
    if (job_ctx.project_rule_gate != null or job_ctx.tool_observer != null) {
        project_pre_signal = project_rule_signal.observePre(
            &job_ctx,
            id,
            dispatched_name,
            input,
        );
        dispatch_observation.file_target_state = project_pre_signal.?.file_target_state;
        dispatch_observation.within_root = project_pre_signal.?.within_root;
        dispatch_observation.project_pre_signal = project_pre_signal.?;
    } else if (builtin_file_tool) {
        // File references need only the bounded lstat-style target state. Do
        // not pull the project-rule exact-edit material sensor into ordinary
        // AgentCore Runs: it reads and hashes full files and may block on a
        // FIFO. The complete observePre path remains reserved for formal
        // rules or an explicitly installed observation sink.
        const lite_target = project_rule_signal.observeFileTarget(
            &job_ctx,
            dispatched_name,
            input,
        );
        dispatch_observation.file_target_state = lite_target.state;
        dispatch_observation.within_root = lite_target.within_root;
    }
    if (job_ctx.project_rule_gate) |gate| {
        switch (gate.pre(project_pre_signal.?)) {
            .admit => {
                if (std.mem.eql(u8, dispatched_name, "Write") and
                    project_pre_signal.?.file_target_state == .missing)
                    job_ctx.project_write_exclusive_create = true;
            },
            .admit_exact_edit => {
                // This tag is an authority-bearing native execution mode,
                // not a generic "yes".  A buggy/malicious gate must not use
                // it to reroute another tool through Edit.
                if (!std.mem.eql(u8, dispatched_name, "Edit")) {
                    _ = gate.cancelPre(project_pre_signal.?);
                    log.warnId("agent", rid, "project formal gate returned exact-edit admission for non-Edit name={s} id={s}", .{ name, id });
                    return hostFatalResult(&change_collector);
                }
                job_ctx.project_edit_mode = .whole_file_exact;
            },
            .synthesize_exact_edit => {
                // The first Lean decision selected a bounded repair for this
                // exact Write.  Construct the corresponding Edit from real
                // source bytes plus the original proposal, then require a
                // second Lean admission before exposing any dispatch event.
                if (!std.mem.eql(u8, dispatched_name, "Write")) {
                    log.warnId("agent", rid, "project formal gate requested exact-Edit synthesis for non-Write name={s} id={s}", .{ name, id });
                    return hostFatalResult(&change_collector);
                }
                const exact_input = project_rule_signal.synthesizeExactEditInput(
                    &job_ctx,
                    input,
                ) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    const elapsed: u64 = @intCast(@max(util_time.nowMs() - t_start, 0));
                    log.warnId("agent", rid, "project exact-Edit synthesis failed closed name={s} id={s} err={s}", .{ name, id, @errorName(err) });
                    const denied = @import("tool_error.zig").projectRuleExactEditBlockedJson(
                        dispatched_name,
                        parent_allocator,
                    ) catch return error.OutOfMemory;
                    return .{ .done = .{
                        .content = denied,
                        .is_error = true,
                        .elapsed_ms = elapsed,
                    } };
                };
                dispatch_input = exact_input;
                dispatched_name = "Edit";
                const exact_signal = project_rule_signal.observePre(
                    &job_ctx,
                    id,
                    dispatched_name,
                    dispatch_input,
                );
                switch (gate.pre(exact_signal)) {
                    .admit_exact_edit => job_ctx.project_edit_mode = .whole_file_exact,
                    .block => |recovery_action| {
                        const elapsed: u64 = @intCast(@max(util_time.nowMs() - t_start, 0));
                        const denied = switch (recovery_action) {
                            .none => tool_error.projectRuleBlockedJson(
                                dispatched_name,
                                exact_signal.file_target_state,
                                parent_allocator,
                            ),
                            .edit_existing_file_exact => tool_error.projectRuleExactEditBlockedJson(
                                dispatched_name,
                                parent_allocator,
                            ),
                        } catch return error.OutOfMemory;
                        return .{ .done = .{
                            .content = denied,
                            .is_error = true,
                            .elapsed_ms = elapsed,
                        } };
                    },
                    .admit, .synthesize_exact_edit, .fault => {
                        log.warnId("agent", rid, "project synthesized exact Edit lacked recovery admission name={s} id={s}", .{ name, id });
                        return hostFatalResult(&change_collector);
                    },
                }
                project_pre_signal = exact_signal;
                dispatch_observation.dispatched_name = dispatched_name;
                dispatch_observation.file_target_state = exact_signal.file_target_state;
                dispatch_observation.within_root = exact_signal.within_root;
                dispatch_observation.project_pre_signal = exact_signal;
            },
            .block => |recovery_action| {
                const elapsed: u64 = @intCast(@max(util_time.nowMs() - t_start, 0));
                const denied = switch (recovery_action) {
                    .none => tool_error.projectRuleBlockedJson(
                        dispatched_name,
                        project_pre_signal.?.file_target_state,
                        parent_allocator,
                    ),
                    .edit_existing_file_exact => tool_error.projectRuleExactEditBlockedJson(
                        dispatched_name,
                        parent_allocator,
                    ),
                } catch return error.OutOfMemory;
                return .{ .done = .{
                    .content = denied,
                    .is_error = true,
                    .elapsed_ms = elapsed,
                } };
            },
            .fault => {
                log.warnId("agent", rid, "project formal gate failed closed before dispatch name={s} id={s}", .{ name, id });
                return hostFatalResult(&change_collector);
            },
        }
    }
    if (!dispatch_observation.start(dispatch_input)) {
        if (job_ctx.project_edit_mode == .whole_file_exact) {
            const gate = job_ctx.project_rule_gate orelse return hostFatalResult(&change_collector);
            if (!gate.cancelPre(project_pre_signal.?))
                log.warnId("agent", rid, "project exact-edit pre-state cancellation failed after observation start rejection name={s} id={s}", .{ name, id });
        }
        log.warnId("agent", rid, "tool observation rejected dispatch start name={s} id={s}", .{ name, id });
        return hostFatalResult(&change_collector);
    }
    defer dispatch_observation.ensureTerminal();
    var r = (if (job_ctx.project_edit_mode == .whole_file_exact)
        tools_mod.dispatchProjectExactEdit(&job_ctx, dispatch_input)
    else
        tools_mod.dispatch(&job_ctx, name, input)) catch |err| {
        const elapsed: u64 = @intCast(@max(util_time.nowMs() - t_start, 0));
        // A nested host/formal failure is control flow, including inside JS.
        if (err == error.HostToolFatal) {
            _ = dispatch_observation.finish(.host_fatal, "HostToolFatal", null);
            return hostFatalResult(&change_collector);
        }
        if (err == error.OutOfMemory) {
            if (!dispatch_observation.finish(.host_fatal, @errorName(err), null))
                return hostFatalResult(&change_collector);
            return error.OutOfMemory;
        }
        // L3:UiPending 是控制信号(非工具错误)——kind/payload dupe 到父 allocator 逃逸 arena。
        if (err == error.UiPending) {
            if (!dispatch_observation.finish(.pending, @errorName(err), null))
                return hostFatalResult(&change_collector);
            log.infoId("agent", rid, "tool.exec PENDING(par) name={s} id={s} kind={s}", .{ name, id, if (pending_req) |pr| pr.kind else "" });
            const kind = if (pending_req) |pr| try parent_allocator.dupe(u8, pr.kind) else null;
            errdefer if (kind) |bytes| parent_allocator.free(bytes);
            const payload = if (pending_req) |pr| try parent_allocator.dupe(u8, pr.payload_json) else null;
            return .{ .pending = .{
                .kind = kind,
                .payload = payload,
                .elapsed_ms = elapsed,
            } };
        }
        const code = if (err == error.UnknownTool) "UnknownTool" else @errorName(err);
        if (!dispatch_observation.finish(.tool_error, code, null))
            return hostFatalResult(&change_collector);
        // 错误 json 用父 allocator(逃逸 arena)。工具填了 detail 用之,否则通用文案。
        // P0.6:UnknownTool 附可用工具清单(hermes 式引导),弱模型据此自纠而非空转烧 turn。
        const ej = if (err_detail) |d|
            tool_error.errorToJson(code, "{s}", .{d}, parent_allocator) catch return error.OutOfMemory
        else if (err == error.UnknownTool) blk: {
            const names = tools_mod.availableToolNames(&job_ctx, parent_allocator) catch null;
            defer if (names) |nm| parent_allocator.free(nm);
            // 模糊建议(仅提示,不执行):有则加 "Did you mean 'X'?"。
            const guess = tools_mod.suggestToolName(&job_ctx, name);
            const mcp_notice = tools_mod.unavailableMcpNotice(&job_ctx, name, parent_allocator) catch null;
            defer if (mcp_notice) |notice| parent_allocator.free(notice);
            const notice = mcp_notice orelse "";
            break :blk if (guess) |g|
                tool_error.errorToJson(code, "Tool '{s}' does not exist. Did you mean '{s}'? Available tools: {s}{s}", .{ name, g, if (names) |nm| nm else "(unavailable)", notice }, parent_allocator) catch return error.OutOfMemory
            else
                tool_error.errorToJson(code, "Tool '{s}' does not exist. Available tools: {s}{s}", .{ name, if (names) |nm| nm else "(unavailable)", notice }, parent_allocator) catch return error.OutOfMemory;
        } else tool_error.errorToJson(code, "{s} failed with {s}", .{ name, @errorName(err) }, parent_allocator) catch return error.OutOfMemory;
        // `dispatch_input` may be a host-synthesized exact Edit containing
        // source bytes that were never model-visible. Preserve the historical
        // model-input diagnostic without leaking that host-only snapshot.
        log.warnId("agent", rid, "tool.exec FAILED(par) name={s} err={s} duration_ms={d} input={s}", .{ name, @errorName(err), elapsed, input[0..@min(input.len, 200)] });
        // A file tool that failed before publishing anything still owes the
        // consumer an answer for its target; silence would read as "no file was
        // involved".
        synthesizeFileChange(
            &change_collector,
            &job_ctx,
            dispatched_name,
            builtin_file_tool,
            dispatch_input,
            dispatch_observation.file_target_state,
            effect_slot.effect != null,
            .failed,
        );
        return .{ .done = .{
            .content = ej,
            .is_error = true,
            .elapsed_ms = elapsed,
            .file_changes = change_collector.toOwnedSlice(),
            .file_changes_overflow = change_collector.overflow,
            .file_changes_lost = change_collector.lost,
        } };
    };
    // outcome body 挂 job_ctx.allocator(= 本函数 arena) → 随 arena 回收。
    switch (r) {
        .host_fatal => {
            _ = dispatch_observation.finish(.host_fatal, "HostToolFatal", null);
            log.warnId("agent", rid, "tool.exec HOST-FATAL name={s} id={s}", .{ name, id });
            return hostFatalResult(&change_collector);
        },
        .host_failed, .host_rejected => |maybe_detail| {
            const elapsed: u64 = @intCast(@max(util_time.nowMs() - t_start, 0));
            const code: []const u8 = if (r == .host_failed) "HostToolFailed" else "HostToolRejected";
            const outcome: tool_observation.Outcome = if (r == .host_failed) .host_failed else .host_rejected;
            if (!dispatch_observation.finish(outcome, code, maybe_detail))
                return hostFatalResult(&change_collector);
            const ej = try hostToolErrorJson(code, name, maybe_detail, parent_allocator);
            log.warnId("agent", rid, "tool.exec HOST-{s}(par) name={s} duration_ms={d}", .{ code, name, elapsed });
            synthesizeFileChange(
                &change_collector,
                &job_ctx,
                dispatched_name,
                builtin_file_tool,
                dispatch_input,
                dispatch_observation.file_target_state,
                effect_slot.effect != null,
                if (r == .host_failed) .failed else .rejected,
            );
            return .{ .done = .{
                .content = ej,
                .is_error = true,
                .elapsed_ms = elapsed,
                .file_changes = change_collector.toOwnedSlice(),
                .file_changes_overflow = change_collector.overflow,
                .file_changes_lost = change_collector.lost,
            } };
        },
        .ok => {},
    }
    var rendered = try r.ok.render(job_ctx.allocator);
    // The handles a `.sealed` body or an inline body's attachments carry
    // escape the dispatch arena with the other `.done` fields (#45, #73).
    var sealed_result = r.ok.takeSealedHandles();
    try sealed_result.adopt(parent_allocator);
    errdefer sealed_result.discard();
    defer rendered.deinit(job_ctx.allocator);
    const ok_bytes = rendered.bytes;
    if (!dispatch_observation.finish(
        if (rendered.is_error) .tool_error else .succeeded,
        if (rendered.is_error) "StructuredToolError" else null,
        ok_bytes,
    )) {
        log.warnId("agent", rid, "tool observation rejected dispatch finish name={s} id={s}", .{ name, id });
        return hostFatalResult(&change_collector);
    }
    if (rendered.is_error) {
        const content = try parent_allocator.dupe(u8, ok_bytes);
        return .{ .done = .{
            .content = content,
            .is_error = true,
            .elapsed_ms = @intCast(@max(util_time.nowMs() - t_start, 0)),
        } };
    }
    // A successful persistent-task claim is the first decision point for that
    // task. Feed verified, execution-grounded history back through the same
    // tool result before the next model request. The adapter is deliberately
    // best-effort at this outer boundary: protocol/retrieval failures are
    // encoded as an explicit unavailable packet, while an unexpected adapter
    // bug must not hide a lease the model already acquired.
    const experience_packet = @import("../kg/experience_packet.zig");
    const experience_bytes = experience_packet.enrichClaimResult(
        job_ctx.allocator,
        job_ctx.kg,
        name,
        input,
        ok_bytes,
    ) catch |err| blk: {
        log.warnId("kg", rid, "experience packet enrichment failed: {s}", .{@errorName(err)});
        break :blk experience_packet.unavailableClaimResult(
            job_ctx.allocator,
            name,
            input,
            ok_bytes,
        ) catch null;
    };
    const result_bytes = experience_bytes orelse ok_bytes;
    // dispatch 结果在 arena 里 → dupe 到父 allocator 逃逸。落盘必须延迟到
    // executeSlots 确认整批无 fatal 之后，否则 fatal 会留下无人引用的 transient 文件。
    const content = try parent_allocator.dupe(u8, result_bytes);
    errdefer parent_allocator.free(content);
    const refs = if (builtin_file_tool)
        try buildFileReferences(parent_allocator, &job_ctx, dispatched_name, dispatch_input, dispatch_observation.file_target_state)
    else
        null;
    const elapsed: u64 = @intCast(@max(util_time.nowMs() - t_start, 0));
    log.infoId("agent", rid, "tool.exec done(par) name={s} output_bytes={d} duration_ms={d}", .{ name, result_bytes.len, elapsed });
    return .{ .done = .{
        .content = content,
        .is_error = false,
        .elapsed_ms = elapsed,
        .file_refs = refs,
        .effect = effect_slot.effect,
        .effect_valid = effect_slot.valid,
        .file_changes = change_collector.toOwnedSlice(),
        .file_changes_overflow = change_collector.overflow,
        .file_changes_lost = change_collector.lost,
        .sealed = sealed_result,
    } };
}

/// Record a file tool's outcome when the tool itself never got far enough to
/// publish. The path comes from the same resolution the native tools use, and
/// the record explicitly claims no disk change.
fn synthesizeFileChange(
    collector: *Collector,
    ctx: *const ToolContext,
    name: []const u8,
    is_builtin_file_tool: bool,
    input: []const u8,
    state: tool_observation.FileTargetState,
    /// Did the tool report an actual file mutation before it failed? A tool can
    /// write its bytes and then fail while rendering its result; calling that
    /// `failed` would tell the consumer the file is untouched when it is not.
    mutation_observed: bool,
    status: file_change.Status,
) void {
    if (collector.items.items.len != 0) return; // the tool already spoke for itself
    // Same gate as `buildFileReferences`: a host-dispatched tool that merely
    // shares the name "Write" is not a native file tool, and must not be
    // reported as one.
    if (!is_builtin_file_tool or !isMutatingFileToolName(name)) return;
    const target = (file_reference.resolveFileTarget(collector.allocator, ctx, name, input, state) catch return) orelse return;
    defer collector.allocator.free(target.path);
    // Bytes may already be on disk → `partial`, not `failed`. Erring toward
    // "something may have changed" is the safe direction; the reverse tells the
    // consumer a modified file is untouched.
    const effective = if (mutation_observed and status != .rejected) file_change.Status.partial else status;
    collector.publish(.{
        .path = target.path,
        // `kind` is the change the tool was making. With a non-applied status
        // nothing landed, so this is the *intended* kind — reported from the
        // host's own pre-dispatch observation rather than guessed.
        .kind = if (state == .missing) .created else .modified,
        .status = effective,
        .before_bytes = 0,
        .after_bytes = 0,
        .unified_diff = null,
        // Nothing landed → "no diff" is the whole truth. Bytes may have landed
        // → we have no diff for them, and must say the evidence is incomplete.
        .diff_complete = effective != .partial,
    });
}

/// Build the file-change record for a mutating file tool that a permission or
/// policy decision refused **before dispatch**. `executeOne` never runs for
/// those, so the agent loop calls this; without it a denied Write would be
/// invisible on the contract and read as "no file was involved".
pub const RejectedFileChanges = struct {
    records: ?[]file_change.Record = null,
    /// The refusal touched more files than the per-call cap, or a copy failed.
    /// Carried out so the caller reports "incomplete" instead of under-reporting.
    overflow: bool = false,
    lost: bool = false,
};

pub fn rejectedFileChanges(
    allocator: std.mem.Allocator,
    ctx: *const ToolContext,
    name: []const u8,
    id: []const u8,
    input: []const u8,
) RejectedFileChanges {
    const is_patch = isApplyPatchTool(ctx, name);
    if (!is_patch and (!isBuiltinFileTool(ctx, name) or !isMutatingFileToolName(name))) return .{};
    var collector = Collector{
        .allocator = allocator,
        .ctx = ctx,
        .tool = name,
        .tool_use_id = id,
        .agent_depth = ctx.agent_depth,
    };
    // `defer`, not `errdefer`: this function returns a value (never an error),
    // so an errdefer would never fire and the collector's list capacity would
    // leak. After `toOwnedSlice` the collector is empty, so deinit is exactly
    // "free the leftover list storage".
    defer collector.deinit();
    if (is_patch) {
        // ApplyPatch 的目标藏在不透明信封里。让**拥有该格式的工具**自己交代,而不是让这里
        // 去解析工具私有格式——那正是本契约要消灭的事。
        var patch_ctx = ctx.*;
        patch_ctx.allocator = allocator;
        patch_ctx.file_change_sink = collector.sink();
        @import("../tools/apply_patch.zig").publishRejectedTargets(&patch_ctx, input);
        return .{
            .records = collector.toOwnedSlice(),
            .overflow = collector.overflow,
            .lost = collector.lost,
        };
    }
    // No dispatch happened, so there is no host observation to inherit; look at
    // the target here so `created` vs `modified` is observed, not guessed.
    const observed = @import("../tools/project_rule_signal.zig").observeFileTarget(ctx, name, input).state;
    // Nothing was dispatched, so no mutation can have been observed.
    synthesizeFileChange(&collector, ctx, name, true, input, observed, false, .rejected);
    return .{
        .records = collector.toOwnedSlice(),
        .overflow = collector.overflow,
        .lost = collector.lost,
    };
}

fn isApplyPatchTool(ctx: *const ToolContext, name: []const u8) bool {
    if (!std.mem.eql(u8, name, "ApplyPatch")) return false;
    if (ctx.tool_dispatcher) |dispatcher| return dispatcher.isBuiltin(name);
    return tools_mod.getTool(name) != null;
}

/// The typed file-modifying tools this contract covers. `Read` is a file tool
/// but never mutates, and `ApplyPatch` resolves its paths from an opaque patch
/// envelope rather than a `file_path` argument, so it is not synthesizable here
/// — it publishes per file itself.
pub fn isMutatingFileToolName(name: []const u8) bool {
    return std.mem.eql(u8, name, "Write") or
        std.mem.eql(u8, name, "Edit") or
        std.mem.eql(u8, name, "NotebookEdit");
}

fn isBuiltinFileTool(ctx: *const ToolContext, name: []const u8) bool {
    if (!file_reference.isBuiltinFileTool(name)) return false;
    if (ctx.tool_dispatcher) |dispatcher| return dispatcher.isBuiltin(name);
    return tools_mod.getTool(name) != null;
}

fn buildFileReferences(
    allocator: std.mem.Allocator,
    ctx: *const ToolContext,
    name: []const u8,
    input: []const u8,
    state: tool_observation.FileTargetState,
) !?[]file_reference.FileReference {
    // Write/Edit/NotebookEdit references are emitted only when the execution-boundary
    // sensor produced a reliable pre-state. Unknown observations must never
    // be guessed as "modified".
    if ((std.mem.eql(u8, name, "Write") or
        std.mem.eql(u8, name, "Edit") or
        std.mem.eql(u8, name, "NotebookEdit")) and
        state != .missing and state != .regular_existing)
        return null;
    const target = (try file_reference.resolveFileTarget(allocator, ctx, name, input, state)) orelse return null;
    defer allocator.free(target.path);
    var refs = try allocator.alloc(file_reference.FileReference, 1);
    refs[0] = file_reference.project(allocator, target, name) catch |err| {
        allocator.free(refs);
        if (err == error.FileReferenceTitleTooLong) return null;
        return error.OutOfMemory;
    };
    return refs;
}

fn invalidNativeWriteArgsResult(
    name: []const u8,
    err: anyerror,
    allocator: std.mem.Allocator,
    started_at_ms: i64,
    rid: log.RequestId,
) error{OutOfMemory}!OneResult {
    const elapsed: u64 = @intCast(@max(util_time.nowMs() - started_at_ms, 0));
    const code = @errorName(err);
    const encoded = @import("tool_error.zig").errorToJson(
        code,
        "{s} failed with {s}",
        .{ name, code },
        allocator,
    ) catch return error.OutOfMemory;
    log.warnId(
        "agent",
        rid,
        "tool.exec INVALID-ARGS name={s} code={s} duration_ms={d}",
        .{ name, code, elapsed },
    );
    return .{ .done = .{
        .content = encoded,
        .is_error = true,
        .elapsed_ms = elapsed,
    } };
}

fn hostToolErrorJson(
    code: []const u8,
    name: []const u8,
    maybe_detail: ?[]const u8,
    allocator: std.mem.Allocator,
) error{OutOfMemory}![]u8 {
    if (maybe_detail) |detail| {
        if (detail.len != 0) {
            if (try tool_error.errorToJsonCapped(code, detail, MAX_TOOL_ERROR_PAYLOAD_BYTES_V1, allocator)) |encoded|
                return encoded;
        }
    }
    return tool_error.errorToJson(code, "{s} failed with {s}", .{ name, code }, allocator) catch error.OutOfMemory;
}

fn runJob(job: *Job) void {
    const maybe_completion = job.completion;
    const window_index = job.window_index;
    defer if (maybe_completion) |queue| queue.push(window_index);
    const s = job.slot;
    var bound_ctx = job.ctx.*;
    bound_ctx.write_binding = s.write_binding;
    const result = executeOne(&bound_ctx, s.name, s.input, s.id, job.parent_allocator, job.rid) catch {
        job.out_of_memory = true;
        job.done = true;
        return;
    };
    switch (result) {
        .pending => |p| {
            s.pending = true;
            s.pending_kind = p.kind;
            s.pending_payload = p.payload;
            s.elapsed_ms = p.elapsed_ms;
        },
        .done => |d| {
            s.content = d.content;
            s.is_error = d.is_error;
            s.elapsed_ms = d.elapsed_ms;
            s.file_refs = d.file_refs;
            s.effect = d.effect;
            s.effect_valid = d.effect_valid;
            s.file_changes = d.file_changes;
            s.file_changes_overflow = d.file_changes_overflow;
            s.file_changes_lost = d.file_changes_lost;
            s.sealed = d.sealed;
        },
        // fatal 不组装 tool_result:slot 不填 content,信号经 Job.fatal 上传。
        .host_fatal => |fatal| {
            s.file_changes = fatal.file_changes;
            s.file_changes_overflow = fatal.file_changes_overflow;
            s.file_changes_lost = fatal.file_changes_lost;
            job.fatal = true;
        },
    }
    job.done = true;
}

/// per-slot 并发安全判定:在 isConcurrencySafeInput 之上叠加同步 Task 特例。
/// 同步 Task/Agent(非 run_in_background)各自 spawn 独立子 agent + 独立 TaskStore,
/// 唯一共享风险是 http.Client——agent.zig 同步路径用 registry.makeProvider 造 per-call
/// provider(独立 client)规避。故仅当有 agent_jobs(能造独立 client)时才允许 Task 并发,否则保守串行
/// (headless 无 TUI,串行无碍)。对齐 cc:多个 Task 在一轮内并行跑(独立计时器)。
fn slotSafe(ctx: *const ToolContext, s: Slot) bool {
    // Host 工具:并发能力由 dispatcher 的显式 executor metadata 判定,不按名字猜
    // ("叫 Read 就碰巧并发"是事故不是设计)。header 契约要求 Host callback 承受
    // 同 Session 并发,Host owns ctx locking(tool_catalog 注释),故 host_sync 一律 safe。
    if (ctx.tool_dispatcher) |d| {
        if (d.isHostSync(s.name)) return true;
    }
    if ((std.mem.eql(u8, s.name, "Task") or std.mem.eql(u8, s.name, "Agent")) and ctx.agent_jobs != null) {
        // run_in_background 的 Task 立即返回不阻塞,本就不进并发批语义;但即便并发也安全
        // (它只注册后台 job 即返回)。统一按 safe 处理。
        return true;
    }
    // WebSearch is safe only when each worker can construct an isolated
    // provider. The process-wide WebSearch gate separately caps active searches
    // at two; without this capability it continues down the legacy serial path.
    if (std.mem.eql(u8, s.name, "WebSearch") and ctx.provider_factory != null) return true;
    return tools_mod.isConcurrencySafeInput(s.name, s.input);
}

/// 执行 slots 中所有 decision==.run 的 tool(分批并发);denied 的不动。
/// 结果写回 slot.content/is_error。base_ctx 是构造好的 ToolContext(allocator=父)。
/// Host 工具 fatal → error.HostToolFatal:fatal 后不再启动后续 slot/批;已启动的并发
/// worker 全部 join 后才返回;slot-owned payload 的销毁由调用方的 Slot.deinit defer
/// 承担(覆盖所有退出路径);不组装 tool_result。
pub fn executeSlots(
    slots: []Slot,
    base_ctx: *const ToolContext,
    parent_allocator: std.mem.Allocator,
    rid: log.RequestId,
) error{ HostToolFatal, OutOfMemory }!void {
    return executeSlotsObserved(slots, base_ctx, parent_allocator, rid, null);
}

pub fn executeSlotsObserved(
    slots: []Slot,
    base_ctx: *const ToolContext,
    parent_allocator: std.mem.Allocator,
    rid: log.RequestId,
    observer: ?SlotObserver,
) error{ HostToolFatal, OutOfMemory }!void {
    const dispatch = SlotDispatch{
        .ctx = base_ctx,
        .allocator = parent_allocator,
        .rid = rid,
        .all_slots = slots,
        .observer = observer,
    };
    try kernel.executor.dispatchBatches(slots, dispatch, SlotDispatch.mode, SlotDispatch.executeBatch, true);
}

const SlotDispatch = struct {
    ctx: *const ToolContext,
    allocator: std.mem.Allocator,
    rid: log.RequestId,
    all_slots: []const Slot,
    observer: ?SlotObserver,

    fn notifyContext(self: SlotDispatch) NotifyContext {
        return .{ .all_slots = self.all_slots, .observer = self.observer };
    }

    fn mode(self: SlotDispatch, slot: Slot) ?kernel.ExecutionMode {
        if (slot.decision != .run or slot.prefetched) return null;
        return if (slotSafe(self.ctx, slot)) .parallel else .sequential;
    }

    fn executeBatch(self: SlotDispatch, batch: []Slot, execution_mode: ?kernel.ExecutionMode) error{ HostToolFatal, OutOfMemory }!void {
        if (execution_mode == null) {
            if (batch[0].decision == .run and batch[0].prefetched) notifyPrefetched(self.notifyContext(), &batch[0]);
            if (batch[0].decision == .run and batch[0].prefetched)
                observeSuccessfulExecutions(batch, self.ctx);
            return;
        }
        const parallel = execution_mode == .parallel and batch.len > 1;
        var readmitted_denial = false;
        if (parallel) if (self.ctx.readmit) |readmit| {
            for (batch) |*slot| {
                try readmit.readmitFn(readmit.ctx, @ptrCast(slot));
                if (slot.decision != .run) readmitted_denial = true;
            }
        };
        const notify_ctx = self.notifyContext();
        if (parallel and !readmitted_denial) {
            try runConcurrentBatchWithSpawnerObserved(batch, self.ctx, self.allocator, self.rid, spawnJob, notify_ctx);
        } else {
            for (batch) |*slot| {
                if (!parallel) if (self.ctx.readmit) |readmit| try readmit.readmitFn(readmit.ctx, @ptrCast(slot));
                if (slot.decision != .run) continue;
                if (self.ctx.abort) |abort| if (abort.isAborted()) {
                    try markSlotNotStarted(slot, self.allocator);
                    continue;
                };
                notifySlotStart(notify_ctx, slot);
                var job = Job{ .slot = slot, .ctx = self.ctx, .parent_allocator = self.allocator, .rid = self.rid };
                runJob(&job);
                notifyJobComplete(notify_ctx, &job);
                if (job.fatal) return error.HostToolFatal;
                if (job.out_of_memory) return error.OutOfMemory;
                if (self.ctx.preview.task_verification) {
                    if (self.ctx.tasks) |store| store.verification_runs.observeCompletedSlot(store.allocator, slot.*);
                }
            }
        }
        observeSuccessfulExecutions(batch, self.ctx);
    }
};

fn observeSuccessfulExecutions(slots: []const Slot, base_ctx: *const ToolContext) void {
    const kg = base_ctx.kg orelse return;
    if (!kg.ready) return;
    const tasks = base_ctx.tasks orelse return;
    const task_id = tasks.uniqueActiveKgTaskId() orelse return;
    const project_dir = if (base_ctx.project_dir.len != 0) base_ctx.project_dir else base_ctx.cwd_abs;
    if (project_dir.len == 0) return;

    for (slots) |slot| {
        if (slot.decision != .run or slot.pending or slot.is_error or slot.content == null) continue;
        kg.observeSuccessfulExecution(task_id, slot.name, slot.input, project_dir);
    }
}

test "executeSlots 跳过 prefetched slot(不重复执行,P0.4 无双执行铁证)" {
    const a = std.testing.allocator;
    // prefetched slot:内容预填,名字是不存在的工具——若被执行会 dispatch 失败并覆写成错误 json;
    // 跳过则 content 原样保留。故"content 未变"= 确实跳过(没重复执行)。
    const marker = try a.dupe(u8, "PREFETCHED_CONTENT");
    var slots = [_]Slot{.{
        .decision = .run,
        .name = "NonExistentToolXYZ",
        .id = "s1",
        .input = "{}",
        .content = marker,
        .prefetched = true,
    }};
    defer if (slots[0].content) |c| a.free(c);
    var ctx = tools_mod.ToolContext{ .allocator = a };
    try executeSlots(&slots, &ctx, a, .{ .bytes = [_]u8{'0'} ** 12 });
    // prefetched → 未执行 → content 仍是预填值(未被 UnknownTool 错误覆写)。
    try std.testing.expect(slots[0].content != null);
    try std.testing.expectEqualStrings("PREFETCHED_CONTENT", slots[0].content.?);
    try std.testing.expect(!slots[0].is_error);
}

test "file change: 写盘成功但结果渲染失败时报 partial 而非 failed" {
    // 真实窗口:Write 已经把字节落到盘上,随后 gitDiff/结构化 patch 渲染 OOM → 工具抛错。
    // 若这时缝合成 .failed,消费者会以为文件没动过——盘上却已经变了。dispatch 缝合处拿
    // effect_slot(工具自报的真实 mutation)判定,是则升级成 partial。
    const a = std.testing.allocator;
    var ctx = tools_mod.ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    var collector = Collector{
        .allocator = a,
        .ctx = &ctx,
        .tool = "Write",
        .tool_use_id = "tu-partial",
        .agent_depth = 0,
    };
    defer collector.deinit();

    synthesizeFileChange(
        &collector,
        &ctx,
        "Write",
        true,
        "{\"file_path\":\"/work/half.txt\",\"content\":\"x\"}",
        .regular_existing,
        true, // 工具已上报真实 mutation
        .failed,
    );
    try std.testing.expectEqual(@as(usize, 1), collector.items.items.len);
    const escalated = collector.items.items[0];
    try std.testing.expectEqual(file_change.Status.partial, escalated.status);
    try std.testing.expect(!escalated.diff_complete); // 有改动但拿不到 diff = 证据不完整
    try std.testing.expect(escalated.status.changedDisk());
}

test "file change: 没有观察到 mutation 的失败仍是 failed,拒绝仍是 rejected" {
    const a = std.testing.allocator;
    var ctx = tools_mod.ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    const input = "{\"file_path\":\"/work/none.txt\",\"content\":\"x\"}";

    {
        var collector = Collector{ .allocator = a, .ctx = &ctx, .tool = "Write", .tool_use_id = "t1", .agent_depth = 0 };
        defer collector.deinit();
        synthesizeFileChange(&collector, &ctx, "Write", true, input, .missing, false, .failed);
        const rec = collector.items.items[0];
        try std.testing.expectEqual(file_change.Status.failed, rec.status);
        try std.testing.expectEqual(file_change.Kind.created, rec.kind); // 观察到目标不存在 → 意图是新建
        try std.testing.expect(rec.diff_complete);
    }
    {
        // 被拒 = 绝对没写过。即使 effect 槽有残留也不能被升级成 partial。
        var collector = Collector{ .allocator = a, .ctx = &ctx, .tool = "Write", .tool_use_id = "t2", .agent_depth = 0 };
        defer collector.deinit();
        synthesizeFileChange(&collector, &ctx, "Write", true, input, .regular_existing, true, .rejected);
        const rec = collector.items.items[0];
        try std.testing.expectEqual(file_change.Status.rejected, rec.status);
        try std.testing.expect(!rec.status.changedDisk());
    }
}

test "file change: host 派发的同名工具不冒充原生文件工具" {
    const a = std.testing.allocator;
    var ctx = tools_mod.ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    var collector = Collector{ .allocator = a, .ctx = &ctx, .tool = "Write", .tool_use_id = "t", .agent_depth = 0 };
    defer collector.deinit();
    synthesizeFileChange(
        &collector,
        &ctx,
        "Write",
        false, // 非原生:host dispatcher 自己的 "Write"
        "{\"file_path\":\"/work/x.txt\",\"content\":\"x\"}",
        .regular_existing,
        false,
        .failed,
    );
    try std.testing.expectEqual(@as(usize, 0), collector.items.items.len);
}

test "executeOne:成功路径返回 done+content(与 executeSlots 同一入口)" {
    const a = std.testing.allocator;
    var ctx = tools_mod.ToolContext{ .allocator = a, .cwd_abs = "." };
    const r = try executeOne(&ctx, "Read", "{\"file_path\":\"build.zig\",\"limit\":1}", "gid", a, .{ .bytes = [_]u8{'0'} ** 12 });
    defer r.freeFileChanges(a);
    switch (r) {
        .done => |d| {
            defer if (d.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(a);
                a.free(refs);
            };
            try std.testing.expect(!d.is_error);
            try std.testing.expect(d.content != null);
            if (d.content) |c| a.free(c);
        },
        .pending, .host_fatal => try std.testing.expect(false),
    }
}

test "executeOne: built-in Write emits a created file reference without a gate" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];
    var ctx = tools_mod.ToolContext{ .allocator = a, .cwd_abs = root, .resolve_relative_paths = true };
    const input = "{\"file_path\":\"ref-target.txt\",\"content\":\"hello\"}";
    const result = try executeOne(&ctx, "Write", input, "write-ref", a, .{ .bytes = [_]u8{'0'} ** 12 });
    defer result.freeFileChanges(a);
    switch (result) {
        .done => |done| {
            defer if (done.content) |content| a.free(content);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(a);
                a.free(refs);
            };
            try std.testing.expect(!done.is_error);
            try std.testing.expect(done.file_refs != null);
            const refs = done.file_refs.?;
            try std.testing.expectEqual(@as(usize, 1), refs.len);
            try std.testing.expectEqualStrings("created", refs[0].kind);
            switch (refs[0].locator) {
                .workspace_path => {},
                else => return error.UnexpectedLocator,
            }
        },
        else => return error.UnexpectedToolOutcome,
    }
}

test "file reference projection never defaults an unobserved Write to modified" {
    const a = std.testing.allocator;
    var ctx = tools_mod.ToolContext{ .allocator = a, .cwd_abs = ".", .resolve_relative_paths = true };
    const refs = try buildFileReferences(
        a,
        &ctx,
        "Write",
        "{\"file_path\":\"unknown.txt\",\"content\":\"x\"}",
        .unobserved,
    );
    try std.testing.expect(refs == null);
}

test "executeOne: AgentCore Session Host Read does not emit a builtin file reference" {
    const a = std.testing.allocator;
    var probe: SameNameHostProbe = .{};
    var catalog = try tool_catalog.Catalog.init(a, &.{}, &.{.{
        .definition = .{
            .name = "Read",
            .description = "Host-owned Read",
            .input_schema = .{ .type = "object", .required = &.{} },
        },
        .ctx = @ptrCast(&probe),
        .execute = SameNameHostProbe.execute,
    }});
    defer catalog.deinit();
    var selection = try tool_catalog.Selection.init(a, &catalog, &.{"Read"});
    defer selection.deinit();

    var anchor: u8 = 0;
    var ctx = tools_mod.ToolContext{
        .allocator = a,
        .cwd_abs = ".",
        .tool_dispatcher = selection.dispatcher(),
        .host_run = .{
            .identity = .{ .session_id = @import("metacodes-kernel").session_id.SessionId.single, .run_id = 1 },
            .host_session_ctx = @ptrCast(&anchor),
        },
    };
    const result = try executeOne(&ctx, "Read", "{\"file_path\":\"outside.txt\"}", "host-read", a, .{ .bytes = [_]u8{'0'} ** 12 });
    defer result.freeFileChanges(a);
    switch (result) {
        .done => |done| {
            defer if (done.content) |content| a.free(content);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(a);
                a.free(refs);
            };
            try std.testing.expect(!done.is_error);
            try std.testing.expect(done.file_refs == null);
        },
        else => return error.UnexpectedToolOutcome,
    }
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}

const SameNameHostProbe = struct {
    calls: usize = 0,

    fn execute(raw: *anyopaque, _: tool_catalog.HostRunIdentity, args: []const u8) error{OutOfMemory}!tool_catalog.HostToolOutcome {
        const self: *SameNameHostProbe = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return .{ .ok = .{ .bytes = args, .release_ctx = raw, .releaseFn = release } };
    }

    fn release(_: *anyopaque, _: []const u8) void {}
};

test "executeOne:UnknownTool → 富错误引导(prefetch/executeSlots 共享此路径)" {
    const a = std.testing.allocator;
    var ctx = tools_mod.ToolContext{ .allocator = a };
    const r = try executeOne(&ctx, "NoSuchTool", "{}", "x", a, .{ .bytes = [_]u8{'0'} ** 12 });
    defer r.freeFileChanges(a);
    switch (r) {
        .done => |d| {
            try std.testing.expect(d.is_error);
            try std.testing.expect(d.content != null);
            if (d.content) |c| {
                defer a.free(c);
                // 富引导(非裸 "failed with"):列可用工具,弱模型据此自纠。
                try std.testing.expect(std.mem.indexOf(u8, c, "does not exist") != null);
                try std.testing.expect(std.mem.indexOf(u8, c, "Available tools") != null);
            }
        },
        .pending, .host_fatal => try std.testing.expect(false),
    }
}

/// 一批 safe slot 并发执行(每个独立线程,cap MAX_TOOL_CONCURRENCY)。
/// fatal 语义:当前窗口的 worker **全部 join** 后才检查/返回;fatal 后不启动下一窗口。
/// A worker adopts its sealed handle into the locked allocator view it was
/// handed, and that view lives on `runConcurrentBatchWithSpawner`'s frame. Every
/// handle is therefore re-homed into the caller's allocator before the batch
/// returns - including on the fatal path, where the agent loop releases the
/// slots next. A failure to re-home discards the handle here, while the view
/// is still alive, and reports like any other OOM (#45).
fn rehomeSealed(slot: *Slot, allocator: std.mem.Allocator) error{OutOfMemory}!void {
    if (slot.sealed.isEmpty()) return;
    try slot.sealed.adopt(allocator);
}

fn runConcurrentBatch(batch: []Slot, base_ctx: *const ToolContext, parent_allocator: std.mem.Allocator, rid: log.RequestId) error{ HostToolFatal, OutOfMemory }!void {
    return runConcurrentBatchWithSpawner(batch, base_ctx, parent_allocator, rid, spawnJob);
}

const SpawnJobFn = *const fn (job: *Job) std.Thread.SpawnError!std.Thread;

fn jobFailed(job: *const Job) bool {
    return job.fatal or job.out_of_memory;
}

fn spawnJob(job: *Job) std.Thread.SpawnError!std.Thread {
    return @import("platform").thread.spawn(.full, runJob, .{job});
}

fn disableJobCompletion(job: *Job) void {
    job.completion = null;
}

fn notifySlotStart(ctx: NotifyContext, slot: *const Slot) void {
    const obs = ctx.observer orelse return;
    obs.notifyStart(ctx.slotIndex(slot), slot);
}

fn notifyPrefetched(ctx: NotifyContext, slot: *const Slot) void {
    const obs = ctx.observer orelse return;
    const slot_index = ctx.slotIndex(slot);
    obs.notifyStart(slot_index, slot);
    obs.notify(slot_index, slot, false);
}

fn markSlotNotStarted(slot: *Slot, allocator: std.mem.Allocator) error{OutOfMemory}!void {
    if (slot.content) |old| allocator.free(old);
    slot.content = tool_error.errorToJson("Aborted", "the Run was aborted before this tool started", .{}, allocator) catch return error.OutOfMemory;
    slot.is_error = true;
}

fn notifyJobComplete(ctx: NotifyContext, job: *const Job) void {
    const obs = ctx.observer orelse return;
    obs.notify(ctx.slotIndex(job.slot), job.slot, jobFailed(job));
}

/// Spawner injection exists solely to make the resource-exhaustion fallback
/// deterministic in tests. Production always passes `spawnJob`.
fn runConcurrentBatchWithSpawner(
    batch: []Slot,
    base_ctx: *const ToolContext,
    parent_allocator: std.mem.Allocator,
    rid: log.RequestId,
    spawn_job: SpawnJobFn,
) error{ HostToolFatal, OutOfMemory }!void {
    return runConcurrentBatchWithSpawnerObserved(batch, base_ctx, parent_allocator, rid, spawn_job, .{
        .all_slots = batch,
        .observer = null,
    });
}

fn runConcurrentBatchWithSpawnerObserved(
    batch: []Slot,
    base_ctx: *const ToolContext,
    parent_allocator: std.mem.Allocator,
    rid: log.RequestId,
    spawn_job: SpawnJobFn,
    notify_ctx: NotifyContext,
) error{ HostToolFatal, OutOfMemory }!void {
    var locked_parent = LockedAllocator{ .child = parent_allocator };
    const worker_allocator = locked_parent.allocator();
    var jobs = parent_allocator.alloc(Job, batch.len) catch {
        // 分配失败 → 退化串行
        for (batch) |*s| {
            if (base_ctx.abort) |abort| if (abort.isAborted()) {
                try markSlotNotStarted(s, parent_allocator);
                continue;
            };
            notifySlotStart(notify_ctx, s);
            var job = Job{ .slot = s, .ctx = base_ctx, .parent_allocator = parent_allocator, .rid = rid };
            runJob(&job);
            notifyJobComplete(notify_ctx, &job);
            if (job.fatal) return error.HostToolFatal;
            if (job.out_of_memory) return error.OutOfMemory;
        }
        return;
    };
    defer parent_allocator.free(jobs);
    for (batch, 0..) |*s, k| jobs[k] = .{ .slot = s, .ctx = base_ctx, .parent_allocator = worker_allocator, .rid = rid };

    var threads = parent_allocator.alloc(?std.Thread, batch.len) catch {
        for (jobs) |*job| {
            if (base_ctx.abort) |abort| if (abort.isAborted()) {
                try markSlotNotStarted(job.slot, parent_allocator);
                continue;
            };
            notifySlotStart(notify_ctx, job.slot);
            runJob(job);
            notifyJobComplete(notify_ctx, job);
            if (job.fatal) return error.HostToolFatal;
            if (job.out_of_memory) return error.OutOfMemory;
        }
        return;
    };
    defer parent_allocator.free(threads);
    for (threads) |*t| t.* = null;

    // 滑动窗口:最多 MAX_TOOL_CONCURRENCY 个并发。
    var started: usize = 0;
    while (started < jobs.len) {
        if (base_ctx.abort) |abort| if (abort.isAborted()) {
            for (jobs[started..]) |*job| try markSlotNotStarted(job.slot, parent_allocator);
            return;
        };
        const window_end = @min(started + MAX_TOOL_CONCURRENCY, jobs.len);
        const window_jobs = jobs[started..window_end];
        const window_threads = threads[started..window_end];
        for (window_jobs) |*job| notifySlotStart(notify_ctx, job.slot);
        const launched = if (notify_ctx.observer != null) blk: {
            var completed_buf: [MAX_TOOL_CONCURRENCY]usize = undefined;
            var completion = CompletionQueue{ .indices = completed_buf[0..window_jobs.len] };
            for (window_jobs, 0..) |*job, window_idx| {
                job.completion = &completion;
                job.window_index = window_idx;
            }
            break :blk kernel.executor.runWindowObserved(
                window_jobs,
                window_threads,
                spawn_job,
                runJob,
                jobFailed,
                &completion,
                CompletionQueue.pop,
                disableJobCompletion,
                notify_ctx,
                notifyJobComplete,
            );
        } else kernel.executor.runWindow(window_jobs, window_threads, spawn_job, runJob, jobFailed);
        const launched_end = started + launched;
        // Sealed handles must not outlive `worker_allocator`: re-home them into
        // the caller's allocator before the fatal check releases anything.
        var rehome_failed = false;
        for (jobs[started..launched_end]) |*job| {
            rehomeSealed(job.slot, parent_allocator) catch {
                rehome_failed = true;
            };
        }
        // join 完整个窗口后才检查 fatal——不撕裂在飞 worker;fatal 则不再开下一窗口。
        for (jobs[started..launched_end]) |*job| {
            if (job.fatal) return error.HostToolFatal;
        }
        for (jobs[started..launched_end]) |*job| {
            if (job.out_of_memory) return error.OutOfMemory;
        }
        if (rehome_failed) return error.OutOfMemory;
        started = window_end;
    }
}

// —— T1 矩阵测试:fatal 清理(24)与 host 并发 metadata(25) ——

/// 测试用 dispatcher stub:按工具名返回 ok/fatal,并声明 host executor metadata。
const StubDispatcher = struct {
    /// 名字以 "Fatal" 开头 → host_fatal;否则 .ok(内容为 input 的拷贝)。
    fn dispatch(_: *const anyopaque, tool_ctx: *const tools_mod.ToolContext, name: []const u8, args: []const u8) anyerror!tools_mod.ToolDispatchOutcome {
        if (std.mem.startsWith(u8, name, "Fatal")) return .host_fatal;
        return .{ .ok = tools_mod.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, args)) };
    }
    fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
        return null;
    }
    fn metadata(_: *const anyopaque, _: []const u8) ?tools_mod.ToolMeta {
        // 全部声明 kind .host → 并发判定走 executor metadata,不看名字(矩阵25)。
        return .{ .kind = .host, .category = .execute, .replay = .never, .prefetch_safe = false };
    }
    fn dispatcher() tools_mod.ToolDispatcher {
        return .{ .ctx = @ptrCast(&sentinel), .dispatchFn = dispatch, .metadataFn = metadata, .nameAtFn = nameAt };
    }
    var sentinel: u8 = 0;
};

test "typed structured Tool result is wired to an error Conversation block" {
    const StructuredDispatcher = struct {
        fn dispatch(
            _: *const anyopaque,
            tool_ctx: *const tools_mod.ToolContext,
            _: []const u8,
            _: []const u8,
        ) anyerror!tools_mod.ToolDispatchOutcome {
            return .{ .ok = try tools_mod.ToolResultBody.initStructuredError(
                tool_ctx.allocator,
                "{\"error\":{\"code\":\"bounded_fixture\",\"recoverable\":true}}",
            ) };
        }
        fn metadata(_: *const anyopaque, _: []const u8) ?tools_mod.ToolMeta {
            return .{ .kind = .external, .category = .execute, .replay = .never, .prefetch_safe = false };
        }
        fn noName(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }
        fn dispatcher() tools_mod.ToolDispatcher {
            return .{
                .ctx = @ptrCast(&sentinel),
                .dispatchFn = dispatch,
                .metadataFn = metadata,
                .nameAtFn = noName,
            };
        }
        var sentinel: u8 = 0;
    };
    const allocator = std.testing.allocator;
    var ctx = tools_mod.ToolContext{
        .allocator = allocator,
        .tool_dispatcher = StructuredDispatcher.dispatcher(),
    };
    const result = try executeOne(
        &ctx,
        "TypedError",
        "{}",
        "typed-error",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    switch (result) {
        .done => |done| {
            defer if (done.content) |content| allocator.free(content);
            try std.testing.expect(done.is_error);
            try std.testing.expect(std.mem.indexOf(u8, done.content orelse "", "bounded_fixture") != null);
        },
        else => return error.UnexpectedToolOutcome,
    }
}

test "execution policy denies before the single dispatch choke point" {
    const Probe = struct {
        calls: usize = 0,

        fn dispatch(
            raw: *const anyopaque,
            tool_ctx: *const tools_mod.ToolContext,
            _: []const u8,
            args: []const u8,
        ) anyerror!tools_mod.ToolDispatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            self.calls += 1;
            return .{ .ok = tools_mod.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, args)) };
        }
        fn metadata(_: *const anyopaque, _: []const u8) ?tools_mod.ToolMeta {
            // 该 probe 只是与内置 Write 共名的自定义实现:显式声明 .external →
            // isBuiltin=false,不触发内置文件工具证据面("共名不共身份"契约)。
            return .{ .kind = .external, .category = .execute, .replay = .never, .prefetch_safe = false };
        }
        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }
        fn dispatcher(self: *@This()) tools_mod.ToolDispatcher {
            return .{
                .ctx = @ptrCast(self),
                .dispatchFn = dispatch,
                .metadataFn = metadata,
                .nameAtFn = nameAt,
            };
        }
        fn allowsTool(_: *const anyopaque, _: []const u8) bool {
            return true;
        }
        fn allowsInvocation(
            _: *const anyopaque,
            _: []const u8,
            args: []const u8,
        ) bool {
            return std.mem.indexOf(u8, args, "denied") == null;
        }
        fn policy(self: *const @This()) tools_mod.ToolExecutionPolicy {
            return .{
                .ctx = @ptrCast(self),
                .allowsToolFn = allowsTool,
                .allowsInvocationFn = allowsInvocation,
            };
        }
    };

    const allocator = std.testing.allocator;
    var probe = Probe{};
    var ctx = tools_mod.ToolContext{
        .allocator = allocator,
        .tool_dispatcher = probe.dispatcher(),
        .execution_policy = probe.policy(),
    };
    const denied = try executeOne(
        &ctx,
        "Write",
        "{\"value\":\"denied\"}",
        "policy-denied",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer denied.freeFileChanges(allocator);
    switch (denied) {
        .done => |result| {
            defer if (result.content) |content| allocator.free(content);
            try std.testing.expect(result.is_error);
            try std.testing.expect(std.mem.indexOf(
                u8,
                result.content orelse "",
                "\"code\":\"permission_denied\"",
            ) != null);
        },
        else => return error.UnexpectedToolOutcome,
    }
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    const allowed = try executeOne(
        &ctx,
        "Write",
        "{\"value\":\"allowed\"}",
        "policy-allowed",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer allowed.freeFileChanges(allocator);
    switch (allowed) {
        .done => |result| {
            defer if (result.content) |content| allocator.free(content);
            try std.testing.expect(!result.is_error);
        },
        else => return error.UnexpectedToolOutcome,
    }
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}

test "矩阵24:host fatal 后无泄漏——已完成 slot 的 owned payload 由 Slot.deinit 全部回收" {
    const a = std.testing.allocator; // testing.allocator 自带泄漏检测:测试结束未释放即 fail
    var slots = [_]Slot{
        .{ .decision = .run, .name = "OkTool", .id = "s1", .input = "{\"x\":1}" },
        .{ .decision = .run, .name = "FatalTool", .id = "s2", .input = "{}" },
        .{ .decision = .denied, .name = "Denied", .id = "s3", .input = "{}" },
    };
    // denied slot 预填 owned 错误内容(agent_loop 的真实形态)。
    slots[2].content = try a.dupe(u8, "{\"error\":\"denied\"}");
    slots[2].is_error = true;
    defer for (&slots) |*s| s.deinit(a); // 调用方职责:单 defer 覆盖所有退出路径
    var ctx = tools_mod.ToolContext{ .allocator = a, .tool_dispatcher = StubDispatcher.dispatcher() };

    // host_sync metadata → 三个 slot 同批;FatalTool fatal → error 返回。
    try std.testing.expectError(error.HostToolFatal, executeSlots(&slots, &ctx, a, .{ .bytes = [_]u8{'0'} ** 12 }));
    // fatal slot 不组装任何 tool_result。
    try std.testing.expect(slots[1].content == null);
}

test "矩阵25:Host 工具并发判定走 executor metadata,不按名字猜" {
    const a = std.testing.allocator;
    var ctx = tools_mod.ToolContext{ .allocator = a, .tool_dispatcher = StubDispatcher.dispatcher() };
    // "UnsafeSoundingName" 不在任何 builtin 并发白名单里;metadata 声明 host_sync → safe。
    const s = Slot{ .decision = .run, .name = "UnsafeSoundingName", .id = "x", .input = "{}" };
    try std.testing.expect(slotSafe(&ctx, s));
    // 无 dispatcher(legacy 路径)→ 回退名字判定 → 该名字不安全。
    var legacy_ctx = tools_mod.ToolContext{ .allocator = a };
    try std.testing.expect(!slotSafe(&legacy_ctx, s));
}

test "thread spawn fallback observes fatal before starting the next job" {
    const ProbeDispatcher = struct {
        calls: usize = 0,

        fn dispatch(raw: *const anyopaque, tool_ctx: *const tools_mod.ToolContext, name: []const u8, args: []const u8) anyerror!tools_mod.ToolDispatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            self.calls += 1;
            if (std.mem.eql(u8, name, "FatalFirst")) return .host_fatal;
            return .{ .ok = tools_mod.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, args)) };
        }

        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }

        fn metadata(_: *const anyopaque, _: []const u8) ?tools_mod.ToolMeta {
            return .{ .kind = .host, .category = .execute, .replay = .never, .prefetch_safe = false };
        }

        fn dispatcher(self: *@This()) tools_mod.ToolDispatcher {
            return .{ .ctx = @ptrCast(self), .dispatchFn = dispatch, .metadataFn = metadata, .nameAtFn = nameAt };
        }
    };
    const alwaysFailSpawn = struct {
        fn call(_: *Job) std.Thread.SpawnError!std.Thread {
            return error.SystemResources;
        }
    }.call;

    const a = std.testing.allocator;
    var probe = ProbeDispatcher{};
    var ctx = tools_mod.ToolContext{ .allocator = a, .tool_dispatcher = probe.dispatcher() };
    var slots = [_]Slot{
        .{ .decision = .run, .name = "FatalFirst", .id = "1", .input = "{}" },
        .{ .decision = .run, .name = "MustNotStart", .id = "2", .input = "{}" },
    };
    defer for (&slots) |*slot| slot.deinit(a);

    try std.testing.expectError(
        error.HostToolFatal,
        runConcurrentBatchWithSpawner(&slots, &ctx, a, .{ .bytes = [_]u8{'0'} ** 12 }, alwaysFailSpawn),
    );
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}

test "observed spawn fallback drains already-spawned completions before running synchronously" {
    const State = struct {
        mutex: @import("platform").sync.Mutex = .{},
        cond: @import("platform").sync.Condition = .{},
        first_observed: bool = false,
        fallback_saw_first: bool = false,
        order: [2]usize = .{ 99, 99 },
        order_len: usize = 0,
        spawns: usize = 0,

        fn dispatch(raw: *const anyopaque, tool_ctx: *const tools_mod.ToolContext, name: []const u8, _: []const u8) anyerror!tools_mod.ToolDispatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            if (std.mem.eql(u8, name, "FallbackJob")) {
                self.mutex.lock();
                self.fallback_saw_first = self.first_observed;
                self.mutex.unlock();
                return .{ .ok = tools_mod.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, "fallback")) };
            }
            return .{ .ok = tools_mod.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, "spawned")) };
        }
        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }
        fn metadata(_: *const anyopaque, _: []const u8) ?tools_mod.ToolMeta {
            return .{ .kind = .host, .category = .execute, .replay = .never, .prefetch_safe = false };
        }
        fn dispatcher(self: *@This()) tools_mod.ToolDispatcher {
            return .{ .ctx = @ptrCast(self), .dispatchFn = dispatch, .metadataFn = metadata, .nameAtFn = nameAt };
        }
        fn onComplete(raw: *anyopaque, slot_index: usize, slot: *const Slot, failed: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (failed or slot.content == null) return;
            self.mutex.lock();
            if (self.order_len < self.order.len) {
                self.order[self.order_len] = slot_index;
                self.order_len += 1;
            }
            if (slot_index == 0) self.first_observed = true;
            self.cond.broadcast();
            self.mutex.unlock();
        }
    };
    const Spawner = struct {
        var state_ptr: *State = undefined;
        fn call(job: *Job) std.Thread.SpawnError!std.Thread {
            const idx = state_ptr.spawns;
            state_ptr.spawns += 1;
            if (idx == 0) return spawnJob(job);
            return error.SystemResources;
        }
    };

    const a = std.testing.allocator;
    var state = State{};
    Spawner.state_ptr = &state;
    var ctx = tools_mod.ToolContext{ .allocator = a, .tool_dispatcher = state.dispatcher() };
    var slots = [_]Slot{
        .{ .decision = .run, .name = "SpawnedJob", .id = "1", .input = "{}" },
        .{ .decision = .run, .name = "FallbackJob", .id = "2", .input = "{}" },
    };
    defer for (&slots) |*slot| slot.deinit(a);

    try runConcurrentBatchWithSpawnerObserved(
        &slots,
        &ctx,
        a,
        .{ .bytes = [_]u8{'0'} ** 12 },
        Spawner.call,
        .{
            .all_slots = &slots,
            .observer = .{ .ctx = &state, .onCompleteFn = State.onComplete },
        },
    );
    try std.testing.expect(state.fallback_saw_first);
    try std.testing.expectEqual(@as(usize, 2), state.order_len);
    try std.testing.expectEqual(@as(usize, 0), state.order[0]);
    try std.testing.expectEqual(@as(usize, 1), state.order[1]);
}

test "serial host fatal stops before the next slot" {
    const SerialProbe = struct {
        calls: usize = 0,

        fn dispatch(raw: *const anyopaque, tool_ctx: *const tools_mod.ToolContext, name: []const u8, args: []const u8) anyerror!tools_mod.ToolDispatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            self.calls += 1;
            if (std.mem.eql(u8, name, "FatalSerial")) return .host_fatal;
            return .{ .ok = tools_mod.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, args)) };
        }
        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }
        fn metadata(_: *const anyopaque, _: []const u8) ?tools_mod.ToolMeta {
            // kind .external → isHostSync=false, force the serial path
            return .{ .kind = .external, .category = .execute, .replay = .never, .prefetch_safe = false };
        }
        fn dispatcher(self: *@This()) tools_mod.ToolDispatcher {
            return .{ .ctx = @ptrCast(self), .dispatchFn = dispatch, .metadataFn = metadata, .nameAtFn = nameAt };
        }
    };

    const allocator = std.testing.allocator;
    var probe = SerialProbe{};
    var ctx = tools_mod.ToolContext{ .allocator = allocator, .tool_dispatcher = probe.dispatcher() };
    var slots = [_]Slot{
        .{ .decision = .run, .name = "FatalSerial", .id = "1", .input = "{}" },
        .{ .decision = .run, .name = "AfterSerial", .id = "2", .input = "{}" },
    };
    defer for (&slots) |*slot| slot.deinit(allocator);
    try std.testing.expectError(error.HostToolFatal, executeSlots(&slots, &ctx, allocator, .{ .bytes = [_]u8{'0'} ** 12 }));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}

test "concurrent host fatal joins started workers and skips the next window" {
    const ConcurrentProbe = struct {
        slow_done: std.atomic.Value(bool) = .init(false),
        after_started: std.atomic.Value(bool) = .init(false),

        fn dispatch(raw: *const anyopaque, tool_ctx: *const tools_mod.ToolContext, name: []const u8, args: []const u8) anyerror!tools_mod.ToolDispatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            if (std.mem.startsWith(u8, name, "Slow")) {
                platform.sync.sleepMs(20);
                self.slow_done.store(true, .release);
                return .{ .ok = tools_mod.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, args)) };
            }
            if (std.mem.eql(u8, name, "FatalConcurrent")) return .host_fatal;
            if (std.mem.eql(u8, name, "AfterWindow")) self.after_started.store(true, .release);
            return .{ .ok = tools_mod.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, args)) };
        }
        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }
        fn metadata(_: *const anyopaque, _: []const u8) ?tools_mod.ToolMeta {
            return .{ .kind = .host, .category = .execute, .replay = .never, .prefetch_safe = false };
        }
        fn dispatcher(self: *@This()) tools_mod.ToolDispatcher {
            return .{ .ctx = @ptrCast(self), .dispatchFn = dispatch, .metadataFn = metadata, .nameAtFn = nameAt };
        }
    };

    const allocator = std.testing.allocator;
    var probe = ConcurrentProbe{};
    var ctx = tools_mod.ToolContext{ .allocator = allocator, .tool_dispatcher = probe.dispatcher() };
    var slots = [_]Slot{
        .{ .decision = .run, .name = "Slow0", .id = "0", .input = "{}" },
        .{ .decision = .run, .name = "FatalConcurrent", .id = "1", .input = "{}" },
        .{ .decision = .run, .name = "Slow2", .id = "2", .input = "{}" },
        .{ .decision = .run, .name = "Slow3", .id = "3", .input = "{}" },
        .{ .decision = .run, .name = "Slow4", .id = "4", .input = "{}" },
        .{ .decision = .run, .name = "Slow5", .id = "5", .input = "{}" },
        .{ .decision = .run, .name = "Slow6", .id = "6", .input = "{}" },
        .{ .decision = .run, .name = "Slow7", .id = "7", .input = "{}" },
        .{ .decision = .run, .name = "AfterWindow", .id = "8", .input = "{}" },
    };
    defer for (&slots) |*slot| slot.deinit(allocator);
    try std.testing.expectError(error.HostToolFatal, executeSlots(&slots, &ctx, allocator, .{ .bytes = [_]u8{'0'} ** 12 }));
    try std.testing.expect(probe.slow_done.load(.acquire));
    try std.testing.expect(!probe.after_started.load(.acquire));
}

test "fatal batch does not persist a completed transient result" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const home_len = try tmp.dir.realPath(std.testing.io, &home_buffer);
    const home = home_buffer[0..home_len];
    const result_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/.metacodes/tool-results", .{home}, 0);
    defer allocator.free(result_dir);

    const large = try allocator.alloc(u8, 60_000);
    defer allocator.free(large);
    @memset(large, 'x');
    var ctx = tools_mod.ToolContext{ .allocator = allocator, .home_dir = home, .tool_dispatcher = StubDispatcher.dispatcher() };
    var slots = [_]Slot{
        .{ .decision = .run, .name = "LargeResult", .id = "1", .input = large },
        .{ .decision = .run, .name = "FatalTool", .id = "2", .input = "{}" },
    };
    defer for (&slots) |*slot| slot.deinit(allocator);

    try std.testing.expectError(error.HostToolFatal, executeSlots(&slots, &ctx, allocator, .{ .bytes = [_]u8{'0'} ** 12 }));
    try std.testing.expect(!platform.fs.exists(result_dir.ptr));
}

test "Host error detail bypasses result persistence and aggregate budget" {
    const FailureDispatcher = struct {
        detail: []const u8,
        fail: bool,

        fn dispatch(raw: *const anyopaque, tool_ctx: *const tools_mod.ToolContext, tool_name: []const u8, args: []const u8) anyerror!tools_mod.ToolDispatchOutcome {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            if (self.fail or std.mem.eql(u8, tool_name, "HostFailureProbe"))
                return .{ .host_failed = try tool_ctx.allocator.dupe(u8, self.detail) };
            return .{ .ok = tools_mod.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, args)) };
        }

        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }

        fn metadata(_: *const anyopaque, _: []const u8) ?tools_mod.ToolMeta {
            return .{ .kind = .host, .category = .execute, .replay = .never, .prefetch_safe = false };
        }

        fn dispatcher(self: *const @This()) tools_mod.ToolDispatcher {
            return .{ .ctx = @ptrCast(self), .dispatchFn = dispatch, .metadataFn = metadata, .nameAtFn = nameAt };
        }
    };

    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const home_len = try tmp.dir.realPath(std.testing.io, &home_buffer);
    const home = home_buffer[0..home_len];
    const result_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/.metacodes/tool-results", .{home}, 0);
    defer allocator.free(result_dir);

    const detail_60k = try allocator.alloc(u8, 60_000);
    defer allocator.free(detail_60k);
    @memset(detail_60k, 'a');
    const detail_250k = try allocator.alloc(u8, 250_000);
    defer allocator.free(detail_250k);
    @memset(detail_250k, 'b');
    const detail_40k = try allocator.alloc(u8, 40_000);
    defer allocator.free(detail_40k);
    @memset(detail_40k, 'c');

    for ([_][]const u8{ detail_60k, detail_250k }) |detail| {
        const probe = FailureDispatcher{ .detail = detail, .fail = true };
        var ctx = tools_mod.ToolContext{ .allocator = allocator, .home_dir = home, .tool_dispatcher = probe.dispatcher() };
        var slots = [_]Slot{.{ .decision = .run, .name = "HostPersistenceProbe", .id = "failure", .input = "{}" }};
        defer slots[0].deinit(allocator);

        try executeSlots(&slots, &ctx, allocator, .{ .bytes = [_]u8{'0'} ** 12 });
        try std.testing.expect(slots[0].is_error);
        const encoded = slots[0].content orelse return error.MissingHostError;
        try std.testing.expect(std.mem.indexOf(u8, encoded, "\"persisted\":true") == null);
        try std.testing.expect(std.mem.indexOf(u8, encoded, "\"truncated\":true") == null);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, encoded, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(detail, parsed.value.object.get("error").?.object.get("detail").?.string);
    }

    // A large error is outside the aggregate bulk budget: it must not force an
    // otherwise sub-threshold successful sibling to disk.
    const mixed_probe = FailureDispatcher{ .detail = detail_250k, .fail = false };
    var mixed_ctx = tools_mod.ToolContext{ .allocator = allocator, .home_dir = home, .tool_dispatcher = mixed_probe.dispatcher() };
    var mixed_slots = [_]Slot{
        .{ .decision = .run, .name = "HostFailureProbe", .id = "failure", .input = "{}" },
        .{ .decision = .run, .name = "HostPersistenceProbe", .id = "success", .input = detail_40k },
    };
    defer for (&mixed_slots) |*slot| slot.deinit(allocator);
    try executeSlots(&mixed_slots, &mixed_ctx, allocator, .{ .bytes = [_]u8{'0'} ** 12 });
    try std.testing.expect(mixed_slots[0].is_error);
    try std.testing.expect(!mixed_slots[1].is_error);
    try std.testing.expectEqualStrings(detail_40k, mixed_slots[1].content.?);
    try std.testing.expect(std.mem.indexOf(u8, mixed_slots[0].content.?, "\"persisted\":true") == null);
    try std.testing.expect(std.mem.indexOf(u8, mixed_slots[1].content.?, "\"persisted\":true") == null);
    try std.testing.expect(!platform.fs.exists(result_dir.ptr));

    // Even normal bulk output remains raw at the dispatch seam. Projection is
    // an agent-loop commit concern so hooks/UI can inspect the exact result.
    const success_probe = FailureDispatcher{ .detail = &.{}, .fail = false };
    var success_ctx = tools_mod.ToolContext{ .allocator = allocator, .home_dir = home, .tool_dispatcher = success_probe.dispatcher() };
    var success_slots = [_]Slot{.{ .decision = .run, .name = "HostPersistenceProbe", .id = "success", .input = detail_60k }};
    defer success_slots[0].deinit(allocator);
    try executeSlots(&success_slots, &success_ctx, allocator, .{ .bytes = [_]u8{'0'} ** 12 });
    try std.testing.expect(!success_slots[0].is_error);
    try std.testing.expectEqualStrings(detail_60k, success_slots[0].content.?);
    try std.testing.expect(!platform.fs.exists(result_dir.ptr));
}

test "Host detail JSON is exact when valid and falls back when encoded payload exceeds cap" {
    const allocator = std.testing.allocator;
    const detail = "quote=\" slash=\\ line=\n nul=\x00";
    const encoded = try hostToolErrorJson("HostToolFailed", "HostX", detail, allocator);
    defer allocator.free(encoded);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, encoded, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(detail, parsed.value.object.get("error").?.object.get("detail").?.string);

    const hostile = try allocator.alloc(u8, 200 * 1024);
    defer allocator.free(hostile);
    @memset(hostile, 0);
    const fallback = try hostToolErrorJson("HostToolRejected", "HostX", hostile, allocator);
    defer allocator.free(fallback);
    try std.testing.expect(fallback.len <= MAX_TOOL_ERROR_PAYLOAD_BYTES_V1);
    var fallback_parsed = try std.json.parseFromSlice(std.json.Value, allocator, fallback, .{});
    defer fallback_parsed.deinit();
    try std.testing.expectEqualStrings(
        "HostX failed with HostToolRejected",
        fallback_parsed.value.object.get("error").?.object.get("detail").?.string,
    );
}

test "Slot.takeContent 转移即置空,与 deinit 无双释放" {
    const a = std.testing.allocator;
    var s = Slot{ .decision = .run, .name = "T", .id = "i", .input = "{}" };
    s.content = try a.dupe(u8, "payload");
    const taken = s.takeContent();
    try std.testing.expect(s.content == null);
    a.free(taken.?); // 调用方持有
    s.deinit(a); // 已置空 → no-op,无双释放(testing.allocator 会抓)
}

test "tool observation: actual Write dispatch emits UI-independent typed effect at nested depth" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = tt.normalizeSlashes(root_buffer[0..root_len]);
    const path = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/observed.txt",
        .{root},
        0,
    );
    defer allocator.free(path);
    const args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"grounded\"}}",
        .{path},
    );
    defer allocator.free(args);

    var capture = ObservationCapture{};
    var ctx = tools_mod.ToolContext.simple(allocator);
    ctx.agent_depth = 7;
    ctx.tool_observer = capture.sink();
    const result = try executeOne(
        &ctx,
        "write_tool",
        args,
        "nested-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }

    try std.testing.expectEqual(@as(usize, 1), capture.starts);
    try std.testing.expectEqual(@as(usize, 1), capture.finishes);
    try std.testing.expectEqual(@as(u8, 7), capture.depth);
    try std.testing.expect(capture.origin == .authoritative);
    try std.testing.expect(capture.outcome == .succeeded);
    try std.testing.expect(capture.saw_name_repair);
    try std.testing.expect(capture.dispatched_as_write);
    try std.testing.expect(capture.effect_valid);
    const effect = capture.effect orelse return error.MissingToolEffect;
    const observed = switch (effect) {
        .file_mutation_v1 => return error.MissingPostReobservation,
        .file_mutation_v2 => |value| value,
    };
    const mutation = observed.mutation;
    try std.testing.expect(mutation.before_state == .missing);
    try std.testing.expect(mutation.change == .changed);
    try std.testing.expectEqual(@as(usize, "grounded".len), mutation.after_bytes);
    try std.testing.expectEqualSlices(
        u8,
        &tool_observation.sha256Hex(path),
        &mutation.path_sha256,
    );
    try std.testing.expect(observed.reobservation.state == .matched);
    try std.testing.expectEqualSlices(
        u8,
        &mutation.after_sha256,
        &observed.reobservation.observed_sha256,
    );
    try std.testing.expect(platform.fs.exists(path.ptr));
}

test "tool observation: finish rejection poisons dispatch after preserving actual file effect" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = tt.normalizeSlashes(root_buffer[0..root_len]);
    const path = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/finish-rejected.txt",
        .{root},
        0,
    );
    defer allocator.free(path);
    const args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"effect-happened\"}}",
        .{path},
    );
    defer allocator.free(args);

    var capture = ObservationCapture{ .accept_finish = false };
    var ctx = tools_mod.ToolContext.simple(allocator);
    ctx.tool_observer = capture.sink();
    const result = try executeOne(
        &ctx,
        "Write",
        args,
        "finish-rejected",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);

    try std.testing.expect(result == .host_fatal);
    const fatal = switch (result) {
        .host_fatal => |value| value,
        else => unreachable,
    };
    const changes = fatal.file_changes orelse return error.MissingFileChangeEvidence;
    try std.testing.expectEqual(@as(usize, 1), changes.len);
    try std.testing.expect(changes[0].status == .applied);
    try std.testing.expectEqual(@as(usize, 1), capture.starts);
    try std.testing.expectEqual(@as(usize, 1), capture.finishes);
    try std.testing.expect(capture.outcome == .succeeded);
    try std.testing.expect(capture.effect_valid);
    try std.testing.expect(capture.effect != null);
    try std.testing.expect(platform.fs.exists(path.ptr));
}

test "project post gate runs before terminal observation and block preserves actual effect" {
    const GateProbe = struct {
        post_called: bool = false,
        saw_matched_reobservation: bool = false,

        fn pre(_: *anyopaque, _: project_gate_protocol.PreSignal) project_gate_protocol.PreResult {
            return .admit;
        }

        fn post(raw: *anyopaque, signal: project_gate_protocol.PostSignal) project_gate_protocol.Result {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.post_called = true;
            self.saw_matched_reobservation = switch (signal.effect orelse return .block) {
                .file_mutation_v1 => false,
                .file_mutation_v2 => |value| value.reobservation.state == .matched,
            };
            return .block;
        }

        fn gate(self: *@This()) project_gate_protocol.Gate {
            return .{ .ctx = @ptrCast(self), .preFn = pre, .postFn = post };
        }
    };
    const TerminalCapture = struct {
        gate_probe: *const GateProbe,
        starts: usize = 0,
        finishes: usize = 0,
        finish_saw_post: bool = false,
        effect: ?tool_observation.Effect = null,

        fn emit(raw: *anyopaque, event: tool_observation.Event) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .rule_filter, .rule_coverage_gap, .rule_bounds_overflow, .verification_final_gate, .requirement_ledger, .delivery_cadence, .progress_updates, .stall_gate, .check_gate, .isolated_verifier, .learning_turn, .test_integrity, .test_weakening_candidate, .formal_decision, .formal_decision_batch, .system_one_decision => {},
                .dispatch_started => self.starts += 1,
                .dispatch_finished => |finished| {
                    self.finishes += 1;
                    self.finish_saw_post = self.gate_probe.post_called;
                    self.effect = finished.effect;
                },
            }
            return true;
        }

        fn sink(self: *@This()) tools_mod.ToolObservationSink {
            return .{ .ctx = @ptrCast(self), .emitFn = emit };
        }
    };
    const BoundaryCapture = struct {
        starts: usize = 0,
        finishes: usize = 0,
        outcome: ?@FieldType(execution_effect.ToolDispatchFinished, "outcome") = null,

        fn emit(raw: *anyopaque, event: execution_effect.BoundaryEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .before => |intent| switch (intent) {
                    .tool_dispatch => self.starts += 1,
                    .provider_request => return false,
                },
                .after => |result| switch (result) {
                    .tool_dispatch => |finished| {
                        self.finishes += 1;
                        self.outcome = finished.outcome;
                    },
                    .provider_request => return false,
                },
            }
            return true;
        }

        fn boundary(self: *@This()) execution_effect.Boundary {
            return .{ .ctx = @ptrCast(self), .emitFn = emit };
        }
    };

    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = tt.normalizeSlashes(root_buffer[0..root_len]);
    const path = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/post-blocked.txt",
        .{root},
        0,
    );
    defer allocator.free(path);
    const args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"effect-happened\"}}",
        .{path},
    );
    defer allocator.free(args);

    var gate_probe = GateProbe{};
    var capture = TerminalCapture{ .gate_probe = &gate_probe };
    var boundary_capture = BoundaryCapture{};
    var ctx = tools_mod.ToolContext.simple(allocator);
    ctx.project_rule_gate = gate_probe.gate();
    ctx.tool_observer = capture.sink();
    ctx.execution_boundary = boundary_capture.boundary();
    const result = try executeOne(
        &ctx,
        "Write",
        args,
        "post-blocked",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);

    try std.testing.expect(result == .host_fatal);
    const fatal = switch (result) {
        .host_fatal => |value| value,
        else => unreachable,
    };
    const changes = fatal.file_changes orelse return error.MissingFileChangeEvidence;
    try std.testing.expectEqual(@as(usize, 1), changes.len);
    try std.testing.expect(changes[0].status == .applied);
    try std.testing.expect(gate_probe.post_called);
    try std.testing.expect(gate_probe.saw_matched_reobservation);
    try std.testing.expectEqual(@as(usize, 1), capture.starts);
    try std.testing.expectEqual(@as(usize, 1), capture.finishes);
    try std.testing.expect(capture.finish_saw_post);
    try std.testing.expect(capture.effect != null);
    try std.testing.expectEqual(@as(usize, 1), boundary_capture.starts);
    try std.testing.expectEqual(@as(usize, 1), boundary_capture.finishes);
    try std.testing.expect(boundary_capture.outcome.? == .succeeded);
    try std.testing.expect(platform.fs.exists(path.ptr));
}

test "tool observation: sink rejection blocks before actual dispatcher invocation" {
    const Probe = struct {
        calls: usize = 0,

        fn dispatch(raw: *const anyopaque, tool_ctx: *const tools_mod.ToolContext, _: []const u8, _: []const u8) anyerror!tools_mod.ToolDispatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            self.calls += 1;
            return .{ .ok = tools_mod.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, "unexpected")) };
        }
        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }
        fn metadata(_: *const anyopaque, _: []const u8) ?tools_mod.ToolMeta {
            return .{ .kind = .external, .category = .execute, .replay = .never, .prefetch_safe = false };
        }
        fn dispatcher(self: *@This()) tools_mod.ToolDispatcher {
            return .{
                .ctx = @ptrCast(self),
                .dispatchFn = dispatch,
                .metadataFn = metadata,
                .nameAtFn = nameAt,
            };
        }
    };

    var probe = Probe{};
    var capture = ObservationCapture{ .accept_start = false };
    var ctx = tools_mod.ToolContext.simple(std.testing.allocator);
    ctx.tool_dispatcher = probe.dispatcher();
    ctx.tool_observer = capture.sink();
    const result = try executeOne(
        &ctx,
        "Probe",
        "{}",
        "blocked",
        std.testing.allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(std.testing.allocator);
    try std.testing.expect(result == .host_fatal);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), capture.starts);
    try std.testing.expectEqual(@as(usize, 0), capture.finishes);
}

// ── #45: a sealed handle travels beside the envelope until the batch commits ──

/// Test support: entries in `directory` other than `.`/`..`; a directory that
/// does not exist counts as empty, which is what "nothing left behind" means.
pub fn testCountEntries(allocator: std.mem.Allocator, directory: []const u8) !usize {
    const pdir = platform.dir;
    const directory_z = try allocator.dupeZ(u8, directory);
    defer allocator.free(directory_z);
    var iterator = pdir.open(directory_z.ptr) orelse return 0;
    defer pdir.close(&iterator);
    var count: usize = 0;
    while (pdir.next(&iterator)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        count += 1;
    }
    return count;
}

/// Test support: a Host tool that finishes a 9,000-byte capture exactly the
/// way native tools do, so under the floor budget its body is `.sealed`.
/// Declared prefetch-safe so the streaming prefetch path can run it too.
pub const SealedToolDispatcher = struct {
    fn dispatch(_: *const anyopaque, tool_ctx: *const tools_mod.ToolContext, _: []const u8, _: []const u8) anyerror!tools_mod.ToolDispatchOutcome {
        const artifact_store = @import("metacodes-guard").core.tool_result_artifact;
        const result_spool = @import("../tools/result_spool.zig");
        var capture = try artifact_store.Capture.begin(tool_ctx.allocator, tool_ctx.artifact_root, artifact_store.MAX_ARTIFACT_BYTES);
        defer capture.deinit();
        const payload = try tool_ctx.allocator.alloc(u8, 9_000);
        defer tool_ctx.allocator.free(payload);
        @memset(payload, 'x');
        try capture.write(payload);
        try capture.seal();
        return .{ .ok = try result_spool.finishCaptureAsBody(tool_ctx.allocator, tool_ctx.artifact_root, &capture, .text_utf8, true, .floor) };
    }
    fn metadata(_: *const anyopaque, _: []const u8) ?tools_mod.ToolMeta {
        return .{ .kind = .host, .category = .execute, .replay = .never, .prefetch_safe = true };
    }
    fn nameAt(_: *const anyopaque, index: usize) ?[]const u8 {
        return if (index == 0) "SealedTool" else null;
    }
    pub fn dispatcher() tools_mod.ToolDispatcher {
        return .{ .ctx = @ptrCast(&sentinel), .dispatchFn = dispatch, .metadataFn = metadata, .nameAtFn = nameAt };
    }
    var sentinel: u8 = 0;
};

test "executeOne carries a sealed handle beside the envelope and Slot.deinit discards it" {
    // The tool layer seals; nothing reaches the CAS until the batch commits.
    // A slot released before that - the fatal path - leaves neither a blob
    // nor a temp file behind.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const cas_dir = try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{root});
    defer a.free(cas_dir);
    const spool_dir = try std.fmt.allocPrint(a, "{s}/tool-results/spool", .{root});
    defer a.free(spool_dir);

    const ctx = tools_mod.ToolContext{ .allocator = a, .artifact_root = root, .tool_dispatcher = SealedToolDispatcher.dispatcher() };
    const r = try executeOne(&ctx, "SealedTool", "{}", "sid", a, .{ .bytes = [_]u8{'0'} ** 12 });
    try std.testing.expect(r == .done);
    try std.testing.expect(!r.done.sealed.isEmpty());
    try std.testing.expect(std.mem.startsWith(u8, r.done.content.?, tool_result.ENVELOPE_PREFIX ++ "\"artifact\""));
    try std.testing.expectEqual(@as(usize, 0), try testCountEntries(a, cas_dir));
    try std.testing.expectEqual(@as(usize, 1), try testCountEntries(a, spool_dir));

    var slot = Slot{ .decision = .run, .name = "SealedTool", .id = "sid", .input = "{}", .content = r.done.content, .sealed = r.done.sealed };
    slot.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), try testCountEntries(a, spool_dir));
    try std.testing.expectEqual(@as(usize, 0), try testCountEntries(a, cas_dir));
}

test "publishSealedResults publishes a sealed slot and leaves the envelope untouched" {
    // The envelope rendered before publication names the same receipt the
    // publish produces, so committing a batch never rewrites what the model
    // sees; a slot without a handle passes through untouched.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const cas_dir = try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{root});
    defer a.free(cas_dir);
    const spool_dir = try std.fmt.allocPrint(a, "{s}/tool-results/spool", .{root});
    defer a.free(spool_dir);

    const ctx = tools_mod.ToolContext{ .allocator = a, .artifact_root = root, .tool_dispatcher = SealedToolDispatcher.dispatcher() };
    const r = try executeOne(&ctx, "SealedTool", "{}", "sid", a, .{ .bytes = [_]u8{'0'} ** 12 });
    var slots = [_]Slot{
        .{ .decision = .run, .name = "SealedTool", .id = "sid", .input = "{}", .content = r.done.content, .sealed = r.done.sealed },
        .{ .decision = .denied, .name = "Denied", .id = "d", .input = "{}", .content = try a.dupe(u8, "{\"error\":\"denied\"}"), .is_error = true },
    };
    defer for (&slots) |*s| s.deinit(a);
    const envelope = try a.dupe(u8, slots[0].content.?);
    defer a.free(envelope);

    try publishSealedResults(&slots, a, .{ .bytes = [_]u8{'0'} ** 12 });

    try std.testing.expect(slots[0].sealed.isEmpty());
    try std.testing.expectEqualStrings(envelope, slots[0].content.?);
    try std.testing.expect(!slots[0].is_error);
    try std.testing.expectEqual(@as(usize, 1), try testCountEntries(a, cas_dir));
    try std.testing.expectEqual(@as(usize, 0), try testCountEntries(a, spool_dir));
    try std.testing.expectEqualStrings("{\"error\":\"denied\"}", slots[1].content.?);
    try std.testing.expect(slots[1].is_error);
    try std.testing.expect(slots[1].sealed.isEmpty());
}

test "publishSealedResults resolves a failed publication with the tool layer's inline policy" {
    // A discarded handle cannot publish (`ArtifactSpoolClosed`); that error is
    // not one the policy retains inline, so the slot becomes a bounded tool
    // error and the handle is released either way.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const spool_dir = try std.fmt.allocPrint(a, "{s}/tool-results/spool", .{root});
    defer a.free(spool_dir);

    const ctx = tools_mod.ToolContext{ .allocator = a, .artifact_root = root, .tool_dispatcher = SealedToolDispatcher.dispatcher() };
    const r = try executeOne(&ctx, "SealedTool", "{}", "sid", a, .{ .bytes = [_]u8{'0'} ** 12 });
    var slots = [_]Slot{
        .{ .decision = .run, .name = "SealedTool", .id = "sid", .input = "{}", .content = r.done.content, .sealed = r.done.sealed },
    };
    defer for (&slots) |*s| s.deinit(a);
    if (slots[0].sealed.items[0]) |*handle| handle.spool.discard();

    try publishSealedResults(&slots, a, .{ .bytes = [_]u8{'0'} ** 12 });

    try std.testing.expect(slots[0].sealed.isEmpty());
    try std.testing.expect(slots[0].is_error);
    try std.testing.expect(std.mem.indexOf(u8, slots[0].content.?, "io_error") != null);
    try std.testing.expect(std.mem.indexOf(u8, slots[0].content.?, "failed at the batch commit boundary") != null);
    try std.testing.expectEqual(@as(usize, 0), try testCountEntries(a, spool_dir));
}

test "publishSealedResults publishes an inline body's attachments and withdraws the one that fails (#73)" {
    const artifact_store = @import("metacodes-guard").core.tool_result_artifact;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const cas_dir = try std.fmt.allocPrint(a, "{s}/tool-results/sha256", .{root});
    defer a.free(cas_dir);
    const spool_dir = try std.fmt.allocPrint(a, "{s}/tool-results/spool", .{root});
    defer a.free(spool_dir);

    var handles = tool_result.SealedHandles{};
    inline for (.{ .{ "stdout", "out-bytes-out-bytes" }, .{ "stderr", "err-bytes" } }) |channel| {
        var spool = try artifact_store.Spool.begin(a, root);
        defer spool.deinit();
        try spool.write(channel[1]);
        try handles.append(.{ .spool = try spool.seal(), .media_type = .text_utf8, .capture_complete = true, .attachment_label = channel[0] });
    }
    const out_id = try a.dupe(u8, handles.items[0].?.spool.receipt().id());
    defer a.free(out_id);
    const err_id = try a.dupe(u8, handles.items[1].?.spool.receipt().id());
    defer a.free(err_id);
    // The Bash body names both blobs the way `appendChannel` does; the stderr one will not publish.
    const body = try std.fmt.allocPrint(a, "{{\"stdout_artifact_id\":\"{s}\",\"stdout_recoverable\":true,\"stdout_read\":{{\"tool\":\"ReadArtifact\",\"artifact_id\":\"{s}\",\"offset\":0,\"limit_max\":32768}},\"stderr_artifact_id\":\"{s}\",\"stderr_recoverable\":true,\"stderr_read\":{{\"tool\":\"ReadArtifact\",\"artifact_id\":\"{s}\",\"offset\":0,\"limit_max\":32768}},\"exit_code\":0}}", .{ out_id, out_id, err_id, err_id });
    handles.items[1].?.spool.discard();
    var slots = [_]Slot{
        .{ .decision = .run, .name = "Bash", .id = "sid", .input = "{}", .content = body, .sealed = handles },
    };
    defer for (&slots) |*s| s.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), try testCountEntries(a, cas_dir));

    try publishSealedResults(&slots, a, .{ .bytes = [_]u8{'0'} ** 12 });

    try std.testing.expect(slots[0].sealed.isEmpty());
    try std.testing.expect(!slots[0].is_error);
    try std.testing.expectEqual(@as(usize, 1), try testCountEntries(a, cas_dir));
    try std.testing.expectEqual(@as(usize, 0), try testCountEntries(a, spool_dir));
    const content = slots[0].content.?;
    try std.testing.expect(std.mem.indexOf(u8, content, out_id) != null);
    try std.testing.expect(std.mem.indexOf(u8, content, err_id) == null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"stderr_artifact_id\":null,\"stderr_storage_error\":\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"stderr_recoverable\":false") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, content, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(out_id, parsed.value.object.get("stdout_artifact_id").?.string);
}

fn testCollector(a: std.mem.Allocator, ctx: *const ToolContext) Collector {
    return .{
        .allocator = a,
        .ctx = ctx,
        .tool = "Write",
        .tool_use_id = "tu-1",
        .agent_depth = 0,
    };
}

test "collector: a workspace write is classified relative and carries its diff" {
    const a = std.testing.allocator;
    var ctx = ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    var collector = testCollector(a, &ctx);
    defer collector.deinit();

    collector.sink().publish(.{
        .path = "/work/src/main.zig",
        .kind = .created,
        .status = .applied,
        .before_bytes = 0,
        .after_bytes = 12,
        .unified_diff = "--- a\n+++ b\n@@ -0,0 +1 @@\n+hi\n",
    });

    try std.testing.expectEqual(@as(usize, 1), collector.items.items.len);
    const rec = collector.items.items[0];
    try std.testing.expectEqualStrings("src/main.zig", rec.locator.workspace_path);
    try std.testing.expectEqualStrings("src/main.zig", rec.path());
    try std.testing.expectEqual(file_change.Kind.created, rec.kind);
    try std.testing.expectEqual(file_change.Status.applied, rec.status);
    try std.testing.expect(rec.diff_complete);
    try std.testing.expect(std.mem.indexOf(u8, rec.unified_diff.?, "+hi") != null);
    try std.testing.expectEqualStrings("Write", rec.tool);
    try std.testing.expectEqualStrings("tu-1", rec.tool_use_id);
}

test "collector: a move keeps both the vacated and the new locator" {
    const a = std.testing.allocator;
    var ctx = ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    var collector = testCollector(a, &ctx);
    defer collector.deinit();

    collector.publish(.{
        .path = "/work/dst.txt",
        .from_path = "/work/src.txt",
        .kind = .moved,
        .status = .applied,
        .before_bytes = 4,
        .after_bytes = 4,
        .unified_diff = "",
    });

    const rec = collector.items.items[0];
    try std.testing.expectEqualStrings("dst.txt", rec.locator.workspace_path);
    try std.testing.expectEqualStrings("src.txt", rec.from_locator.?.workspace_path);
    try std.testing.expectEqual(file_change.Kind.moved, rec.kind);
}

test "collector: a real change without a diff is reported as incomplete evidence" {
    const a = std.testing.allocator;
    var ctx = ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    var collector = testCollector(a, &ctx);
    defer collector.deinit();

    collector.publish(.{
        .path = "/work/bin.dat",
        .kind = .modified,
        .status = .applied,
        .before_bytes = 10,
        .after_bytes = 20,
        .unified_diff = null,
    });

    const rec = collector.items.items[0];
    try std.testing.expect(rec.unified_diff == null);
    try std.testing.expect(!rec.diff_complete);
}

test "collector: a deletion needs no diff to be complete evidence" {
    const a = std.testing.allocator;
    var ctx = ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    var collector = testCollector(a, &ctx);
    defer collector.deinit();

    collector.publish(.{ .path = "/work/gone.txt", .kind = .deleted, .status = .applied, .before_bytes = 7 });
    const rec = collector.items.items[0];
    try std.testing.expectEqual(file_change.Kind.deleted, rec.kind);
    try std.testing.expect(rec.diff_complete);
}

test "collector: an oversized diff is truncated and flagged, never silently shortened" {
    const a = std.testing.allocator;
    var ctx = ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    var collector = testCollector(a, &ctx);
    defer collector.deinit();

    const big = try a.alloc(u8, file_change.MAX_UNIFIED_DIFF_BYTES_V1 + 32);
    defer a.free(big);
    @memset(big, '+');
    collector.publish(.{
        .path = "/work/huge.txt",
        .kind = .modified,
        .status = .applied,
        .after_bytes = big.len,
        .unified_diff = big,
    });

    const rec = collector.items.items[0];
    try std.testing.expectEqual(file_change.MAX_UNIFIED_DIFF_BYTES_V1, rec.unified_diff.?.len);
    try std.testing.expect(!rec.diff_complete);
}

test "collector: publishing past the per-call cap sets overflow instead of dropping silently" {
    const a = std.testing.allocator;
    var ctx = ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    var collector = testCollector(a, &ctx);
    defer collector.deinit();

    var i: usize = 0;
    while (i < file_change.MAX_FILE_CHANGES_PER_TOOL_RESULT_V1 + 3) : (i += 1) {
        collector.publish(.{ .path = "/work/f.txt", .kind = .modified, .status = .applied });
    }
    try std.testing.expectEqual(file_change.MAX_FILE_CHANGES_PER_TOOL_RESULT_V1, collector.items.items.len);
    try std.testing.expect(collector.overflow);
}

test "collector: toOwnedSlice hands ownership over and leaves nothing to double free" {
    const a = std.testing.allocator;
    var ctx = ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    var collector = testCollector(a, &ctx);
    defer collector.deinit();

    collector.publish(.{ .path = "/work/a.txt", .kind = .created, .status = .applied, .unified_diff = "d" });
    const taken = collector.toOwnedSlice().?;
    defer file_change.freeRecords(a, taken);
    try std.testing.expectEqual(@as(usize, 1), taken.len);
    try std.testing.expectEqual(@as(usize, 0), collector.items.items.len);
    try std.testing.expect(collector.toOwnedSlice() == null);
}

test "journal: clones records so it outlives the dispatch that produced them" {
    const a = std.testing.allocator;
    var ctx = ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    var journal = file_change.Journal.init(a);
    defer journal.deinit();

    {
        var collector = testCollector(a, &ctx);
        defer collector.deinit();
        collector.publish(.{
            .path = "/work/a.txt",
            .kind = .modified,
            .status = .applied,
            .before_bytes = 1,
            .after_bytes = 2,
            .unified_diff = "-a\n+b\n",
        });
        journal.recordAll(collector.items.items);
    }

    try std.testing.expectEqual(@as(usize, 1), journal.count());
    const records = journal.acquire();
    defer journal.release();
    const rec = records[0];
    try std.testing.expectEqualStrings("a.txt", rec.path());
    try std.testing.expectEqualStrings("-a\n+b\n", rec.unified_diff.?);
    try std.testing.expect(!journal.truncated);
}

test "journal: exceeding the retention cap reports truncation" {
    const a = std.testing.allocator;
    var ctx = ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    var journal = file_change.Journal.init(a);
    defer journal.deinit();

    var collector = testCollector(a, &ctx);
    defer collector.deinit();
    collector.publish(.{ .path = "/work/a.txt", .kind = .modified, .status = .applied });

    var i: usize = 0;
    while (i < file_change.MAX_JOURNAL_ENTRIES_V1 + 2) : (i += 1) journal.recordAll(collector.items.items);

    try std.testing.expectEqual(file_change.MAX_JOURNAL_ENTRIES_V1, journal.count());
    try std.testing.expect(journal.truncated);
}

test "journal: over the diff budget it keeps the change, drops only the text" {
    const a = std.testing.allocator;
    var ctx = ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    var journal = file_change.Journal.init(a);
    defer journal.deinit();

    const big = try a.alloc(u8, file_change.MAX_UNIFIED_DIFF_BYTES_V1);
    defer a.free(big);
    @memset(big, '+');

    var collector = testCollector(a, &ctx);
    defer collector.deinit();
    collector.publish(.{
        .path = "/work/big.txt",
        .kind = .modified,
        .status = .applied,
        .after_bytes = big.len,
        .unified_diff = big,
    });

    var rounds: usize = 0;
    while (rounds < (file_change.MAX_JOURNAL_DIFF_BYTES_V1 / file_change.MAX_UNIFIED_DIFF_BYTES_V1) + 2) : (rounds += 1) {
        journal.recordAll(collector.items.items);
    }

    try std.testing.expect(journal.truncated);
    try std.testing.expect(journal.diff_bytes <= file_change.MAX_JOURNAL_DIFF_BYTES_V1);
    const records = journal.acquire();
    defer journal.release();
    try std.testing.expectEqual(rounds, records.len); // every change still recorded
    var dropped: usize = 0;
    for (records) |rec| {
        try std.testing.expectEqualStrings("big.txt", rec.path());
        try std.testing.expectEqual(file_change.Status.applied, rec.status);
        if (rec.unified_diff == null) {
            dropped += 1;
            try std.testing.expect(!rec.diff_complete);
        }
    }
    try std.testing.expect(dropped > 0);
}

test "journal: reset drops the retained session and its budget" {
    const a = std.testing.allocator;
    var ctx = ToolContext{ .allocator = a, .cwd_abs = "/work", .resolve_relative_paths = true };
    var journal = file_change.Journal.init(a);
    defer journal.deinit();

    var collector = testCollector(a, &ctx);
    defer collector.deinit();
    collector.publish(.{ .path = "/work/a.txt", .kind = .created, .status = .applied, .unified_diff = "+a\n" });
    journal.recordAll(collector.items.items);
    try std.testing.expectEqual(@as(usize, 1), journal.count());

    journal.reset();
    try std.testing.expectEqual(@as(usize, 0), journal.count());
    try std.testing.expectEqual(@as(usize, 0), journal.diff_bytes);
    try std.testing.expect(!journal.truncated);
}

test "tool observation: every file tool refuses a FIFO at once when the model writes it without reading it first" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    for ([_][]const u8{ "pipe.txt", "pipe.ipynb" }) |name| {
        const fifo = try std.fs.path.joinZ(allocator, &.{ root, name });
        defer allocator.free(fifo);
        try std.testing.expectEqual(@as(c_int, 0), platform.fs.makeFifo(fifo.ptr, 0o600));
    }
    const calls = [_]struct { tool: []const u8, args: []const u8 }{
        .{ .tool = "Write", .args = "{\"file_path\":\"pipe.txt\",\"content\":\"x\"}" },
        .{ .tool = "Edit", .args = "{\"file_path\":\"pipe.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}" },
        .{ .tool = "NotebookEdit", .args = "{\"notebook_path\":\"pipe.ipynb\",\"cell_id\":\"c1\",\"new_source\":\"x\"}" },
        .{ .tool = "ApplyPatch", .args = "{\"patch\":\"*** Begin Patch\\n*** Update File: pipe.txt\\n@@\\n-a\\n+b\\n*** End Patch\\n\"}" },
        .{ .tool = "Read", .args = "{\"file_path\":\"pipe.txt\"}" },
    };
    for (calls) |call| {
        var capture = ObservationCapture{};
        var ctx = tools_mod.ToolContext.simple(allocator);
        ctx.cwd_abs = root;
        ctx.resolve_relative_paths = true;
        ctx.tool_observer = capture.sink();
        const result = try executeOne(&ctx, call.tool, call.args, "fifo-call", allocator, .{ .bytes = [_]u8{'0'} ** 12 });
        defer result.freeFileChanges(allocator);
        switch (result) {
            .done => |done| {
                defer if (done.content) |bytes| allocator.free(bytes);
                defer if (done.file_refs) |refs| {
                    for (refs) |*ref| ref.deinit(allocator);
                    allocator.free(refs);
                };
                errdefer std.debug.print("{s}: {s}\n", .{ call.tool, done.content orelse "" });
                try std.testing.expect(done.is_error);
                try std.testing.expect(std.mem.indexOf(u8, done.content.?, "is a FIFO, not a regular file") != null);
            },
            else => return error.UnexpectedToolResult,
        }
    }
}
