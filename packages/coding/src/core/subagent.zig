//! Subagent：父 agent 启动的子 agent 实例。
//!
//! 设计：
//! - 独立 Conversation（起点为空 + system prompt）
//! - 共享：api provider、tool_defs、permission_ctx、abort
//! - KG：从父客户端克隆 child-owned 实例，隔离 allocator/cache/detail/abort
//! - 有自己的 max_turns 上限（默认 20，避免子 agent 失控）
//! - 返回：final text（assistant 最后的文本）+ stop_reason + tool_calls 次数
//!
//! 父 agent 通过一个内建 "Task" 工具调起 subagent（M6.2 暂不实现 Task tool——只
//! 提供 spawn API 供未来调用）。

const std = @import("std");
const client_mod = @import("metacodes-ai").client;
const provider_mod = @import("metacodes-ai").api.provider;
const json_mod = @import("metacodes-ai").json;
const permission_mod = @import("metacodes-guard").permission_root;
const agent_loop = @import("agent_loop.zig");
const writer_backend = @import("writer_backend.zig");
const ui_backend = @import("metacodes-guard").core.protocol.ui_backend;
const Conversation = @import("metacodes-kernel").conversation.Conversation;
const msg = @import("metacodes-kernel").message;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const TaskStore = @import("task_store.zig").TaskStore;
const SessionId = @import("metacodes-kernel").session_id.SessionId;
const OverrideFields = @import("metacodes-ai").api.request_overrides.OverrideFields;

fn formatUnsentOverridesWarning(buf: []u8, unsent: OverrideFields) ?[]const u8 {
    if (unsent.isEmpty()) return null;
    var pos: usize = 0;
    const Append = struct {
        fn slice(out: []u8, cursor: *usize, text: []const u8) bool {
            if (cursor.* + text.len > out.len) return false;
            @memcpy(out[cursor.* .. cursor.* + text.len], text);
            cursor.* += text.len;
            return true;
        }
    };
    if (!Append.slice(buf, &pos, "subagent request overrides not sent on this provider/model: ")) return null;
    var wrote_any = false;
    inline for (comptime std.meta.tags(OverrideFields.Field)) |field| {
        if (unsent.has(field)) {
            if (wrote_any) {
                if (!Append.slice(buf, &pos, ", ")) return null;
            }
            if (!Append.slice(buf, &pos, @tagName(field))) return null;
            wrote_any = true;
        }
    }
    return buf[0..pos];
}

pub const SubagentResult = struct {
    allocator: std.mem.Allocator,
    final_text: []u8, // owned
    stop_reason: agent_loop.StopReason,
    turns: u32,
    tool_calls: u32,
    /// subagent 在其**独立** TaskStore 里创建的任务数。用途:① 可观测性(主 agent/UI
    /// 可知 subagent 内部规划了几个子任务);② 接线回归——若 subagent 的 ctx.tasks 没接上
    /// (tasks=null),TaskCreate 全失败,此值恒 0。非零证明 task store 真接通了。
    subagent_tasks_created: u32 = 0,

    pub fn deinit(self: SubagentResult) void {
        self.allocator.free(self.final_text);
    }
};

/// What a host that judges a child needs from its conversation, copied out
/// before the conversation is freed (doc/ISOLATED_VERIFIER_DESIGN.md §3.1,
/// §3.2): the text of the **last** assistant message only (`final_text` joins
/// every assistant message, so a token quoted turns earlier would count), and
/// the `command` of every `Bash` tool use the child issued, in order.
pub const ChildTranscript = struct {
    /// Owned by the spawn allocator.
    last_text: []u8 = &.{},
    /// Owned by the spawn allocator, each element too.
    bash_commands: [][]u8 = &.{},

    pub fn deinit(self: *ChildTranscript, allocator: std.mem.Allocator) void {
        allocator.free(self.last_text);
        for (self.bash_commands) |command| allocator.free(command);
        allocator.free(self.bash_commands);
        self.* = .{};
    }
};

/// Fill `out` from a finished child conversation.
pub fn captureTranscript(allocator: std.mem.Allocator, messages: []const msg.Message, out: *ChildTranscript) !void {
    var last = std.ArrayList(u8).empty;
    errdefer last.deinit(allocator);
    var commands = std.ArrayList([]u8).empty;
    errdefer {
        for (commands.items) |command| allocator.free(command);
        commands.deinit(allocator);
    }
    var last_index: ?usize = null;
    for (messages, 0..) |m, index| {
        if (m.role != .assistant) continue;
        last_index = index;
        for (m.blocks) |b| switch (b) {
            .tool_use => |tu| if (std.mem.eql(u8, tu.name, "Bash")) {
                const parsed = std.json.parseFromSlice(struct { command: []const u8 = "" }, allocator, tu.input, .{ .ignore_unknown_fields = true }) catch continue;
                defer parsed.deinit();
                if (parsed.value.command.len == 0) continue;
                const copy = try allocator.dupe(u8, parsed.value.command);
                errdefer allocator.free(copy);
                try commands.append(allocator, copy);
            },
            else => {},
        };
    }
    if (last_index) |index| for (messages[index].blocks) |b| switch (b) {
        .text => |t| try last.appendSlice(allocator, t),
        else => {},
    };
    const last_text = try last.toOwnedSlice(allocator);
    errdefer allocator.free(last_text);
    const owned_commands = try commands.toOwnedSlice(allocator);
    out.* = .{ .last_text = last_text, .bash_commands = owned_commands };
}

pub const RunGates = struct {
    progress_updates: @FieldType(agent_loop.Options, "progress_updates") = false,
    progress_updates_observe: @FieldType(agent_loop.Options, "progress_updates_observe") = false,
    check_gate: @FieldType(agent_loop.Options, "check_gate") = null,
    isolated_verifier: @FieldType(agent_loop.Options, "isolated_verifier") = null,
    learning_turn: @FieldType(agent_loop.Options, "learning_turn") = null,
    test_integrity: @FieldType(agent_loop.Options, "test_integrity") = null,
    stall_gate: @FieldType(agent_loop.Options, "stall_gate") = null,
    stall_gate_thresholds: @FieldType(agent_loop.Options, "stall_gate_thresholds") = .{},
    delivery_cadence: @FieldType(agent_loop.Options, "delivery_cadence") = false,
    delivery_cadence_observe: @FieldType(agent_loop.Options, "delivery_cadence_observe") = false,
    delivery_cadence_thresholds: @FieldType(agent_loop.Options, "delivery_cadence_thresholds") = .{},
};

pub const ChildEnvironment = @import("child_environment.zig").ChildEnvironment;

pub const SpawnOptions = struct {
    env: ChildEnvironment = .{},
    run_gates: ?RunGates = null,
    preview: @import("metacodes-ai").preview.Features = .none,
    /// Explicit host selections, also used when continuing a prebuilt root
    /// conversation. Fresh child calls leave them disabled by default.
    harnessmm: bool = false,
    rsi: bool = false,
    /// Borrowed for the synchronous child run.
    rsi_policy: ?*const @import("../skills/rsi.zig").Policy = null,
    max_turns: u32 = 20,
    /// `agent_loop.Options.retractable_stream_retries` of the child, for a
    /// child that is itself the Run (an AgentCore Skill invocation in its own
    /// context, #452). 0 for every other child.
    retractable_stream_retries: u8 = 0,
    /// `agent_loop.Options.model_error_out` of the child, for a child that is
    /// itself the Run (an AgentCore Skill invocation in its own context).
    model_error_out: ?*?@import("metacodes-ai").api.model_error.Detail = null,
    system_prompt: ?[]const u8 = null,
    inject_user_context: ?[]const u8 = null,
    synthetic_user_input: ?[]const u8 = null,
    /// Per-run cost cap in USD (agent_loop `cost_budget_usd`): the child stops
    /// with `.budget` once its own usage estimate reaches it. A sealed Skill
    /// passes its pinned cap here as the secondary, estimate-based stop.
    cost_budget_usd: ?f64 = null,
    background_request: ?*const std.atomic.Value(bool) = null,
    /// Issue #277: the parent Session's goal Meter, for a child that runs as
    /// the Run itself on the Run's thread (an AgentCore Skill invocation in
    /// its own context). Null - the default, and right for any child that may
    /// run beside other tools - charges nothing.
    goal_meter: ?*@import("metacodes-guard").core.goal.Meter = null,
    /// UI/event routing identity. It is deliberately separate from
    /// `agent_ident`, which remains the child's coordination identity.
    /// Defaults only for standalone callers/tests. Production dispatchers must
    /// pass the parent's session explicitly so routing cannot drift.
    session: @import("metacodes-kernel").session_id.SessionId = .single,
    /// 嵌套深度。Agent 工具 spawn 时传 parent_depth+1。
    agent_depth: u8 = 1,
    /// 父 agent 的 dyn_registry，子 agent 共享同一套 Skill/MCP 工具。
    dyn_registry: ?*const @import("../tools/dynamic.zig").DynRegistry = null,
    resource_lease: ?@import("../tools/context.zig").ResourceLease = null,
    request_gate: ?@import("request_gate.zig").Gate = null,
    skills_set: ?*const @import("../skills/skill.zig").SkillSet = null,
    /// 子 agent 可见的工具白名单(空 = 继承父全部)。已经应用永久禁用集 + def 过滤。
    /// 注意:此处覆盖 tool_defs 参数本身;子 agent_loop 用这个 tool_defs 跑。
    tool_defs_override: ?[]const json_mod.ToolDefinition = null,
    /// per-spawn permission mode 覆盖。null = 沿用父 permission_ctx。
    permission_mode_override: ?@import("metacodes-ai").types.PermissionMode = null,
    /// per-spawn model 覆盖(用 AgentDef.model 解析后的具体 model 名;"inherit" 父端
    /// 自己已经解析过,这里只接受具体 model 名或 null)。
    model_override: ?[]const u8 = null,
    /// AgentDef.effort override。Anthropic client 在本 isolated run 期间临时覆盖，结束恢复。
    reasoning_effort_override: ?@import("metacodes-ai").types.ReasoningEffort = null,
    /// AgentDef.overrides override(per-subagent 方言字段:temperature/top_p/prompt_cache_key/
    /// parallel_tool_calls/response_format)。spawnAgentSink 在本 isolated run 期间临时覆盖,
    /// 结束恢复。null = inherit 父 provider 的 overrides。
    overrides_override: ?@import("metacodes-ai").api.request_overrides.RequestOverrides = null,
    /// 父 dispatch 传过来的宿主能力(L5)。subagent 通常只用 skill 激活(调用方传 skillOnly 投影);
    /// 见 HostServices.skillOnly。
    host_services: ?@import("../tools/context.zig").HostServices = null,
    /// Optional Session-owned dispatch and immutable execution bound.
    tool_dispatcher: ?@import("../tools/context.zig").ToolDispatcher = null,
    execution_policy: ?@import("../tools/context.zig").ToolExecutionPolicy = null,
    tool_observer: ?@import("../tools/context.zig").ToolObservationSink = null,
    execution_boundary: ?@import("metacodes-guard").core.execution_effect.Boundary = null,
    project_rule_gate: ?@import("../tools/context.zig").ProjectRuleGate = null,
    host_run: ?@import("../tools/context.zig").HostRunIdentity = null,
    ui_requester: ?@import("metacodes-guard").core.protocol.ui_request.UiRequester = null,
    read_state: ?*@import("read_state.zig").ReadState = null,
    jobs: ?*@import("job_registry.zig").JobRegistry = null,
    /// Explicit raw-event capture for AgentCore fork children. The facade's
    /// private projector performs public filtering. The default retains the
    /// existing CLI/headless behavior.
    event_projection: agent_loop.EventProjection = .legacy,
    project_dir: []const u8 = "",
    /// 后台 subagent registry(允许嵌套后台:子 agent 也能 Task(run_in_background)注册进同一 root)。
    /// null = 子 agent 不能再开后台(同步路径恒 null)。
    agent_jobs: ?*@import("agent_job_registry.zig").AgentJobRegistry = null,
    /// 本 subagent loop 的对外身份(KG claim 租约)。null = spawn 时自动 gen 一个
    /// 全局唯一 id——**身份由程序赋予**,每个独立 agent loop 一个,进程内并发 subagent
    /// 互相防撞、跨进程靠 gen()(ms 时戳+monotonic ns)天然不撞。
    /// Ctrl+B 主对话转后台续跑若需延续主 session 的租约,显式传父 id。
    agent_ident: ?@import("metacodes-kernel").session_id.SessionId = null,
    /// 预建对话(Ctrl+B 主对话转后台用):非 null 时 spawnAgentSink **用它续跑**(忽略 prompt 参数),
    /// 而非从空 conversation + appendText(prompt) 起。**所有权转移给 spawnAgentSink**(它 defer deinit)。
    /// 普通 subagent 恒 null(从 prompt 起新对话)。
    prebuilt_conversation: ?Conversation = null,
    /// AgentDef.mcpServers 过滤后的 session 视图。
    mcp_sessions: ?*const []@import("mcp_session.zig").McpSessionEntry = null,
    mcp_unavailable: []const @import("mcp_session.zig").McpUnavailable = &.{},
    mcp_late: ?@import("mcp_session.zig").McpLateProbe = null,
    /// When set, the child's last assistant message and its Bash commands are
    /// copied here (owned by the spawn allocator) before the conversation is
    /// freed. The isolated verifier reads its token and cross-checks its
    /// evidence through this, never through `final_text`.
    transcript_out: ?*ChildTranscript = null,
};

pub fn spawnAgent(
    allocator: std.mem.Allocator,
    prov: provider_mod.Provider, // P0.5:中立 Provider 驱动子 loop(不再必须 Anthropic 具体 client)
    anthropic_client: ?*client_mod.Client, // 供子 ctx.api_client(web_search 是 Anthropic server tool);非 Anthropic provider → null
    tool_defs: []const json_mod.ToolDefinition,
    permission_ctx: *const permission_mod.PermissionContext,
    abort: ?*const AbortSignal,
    prompt: []const u8,
    opts: SpawnOptions,
) !SubagentResult {
    var wb = writer_backend.WriterBackend.initNull();
    const be = wb.backend();
    return spawnAgentSink(allocator, prov, anthropic_client, tool_defs, permission_ctx, abort, prompt, opts, &be);
}

/// 与 spawnAgent 相同,但允许注入一个 UiBackend(后台 job 用 WriterBackend 把流式
/// text 导进可查询缓冲;同步路径用 null backend,行为不变)。
pub fn spawnAgentSink(
    allocator: std.mem.Allocator,
    prov: provider_mod.Provider, // 中立 Provider 驱动子 loop
    anthropic_client: ?*client_mod.Client, // 子 ctx.api_client(web_search 用;非 Anthropic → null)
    tool_defs: []const json_mod.ToolDefinition,
    permission_ctx: *const permission_mod.PermissionContext,
    abort: ?*const AbortSignal,
    prompt: []const u8,
    opts: SpawnOptions,
    backend: *const ui_backend.UiBackend,
) !SubagentResult {
    // Effort is a Provider capability, not an Anthropic implementation detail. Restore the
    // previous value so a scoped AgentDef override never leaks into its parent session.
    const saved_effort = prov.reasoningEffort();
    if (opts.reasoning_effort_override) |effort| {
        try prov.setReasoningEffort(effort);
    }
    defer if (opts.reasoning_effort_override != null) {
        prov.setReasoningEffort(saved_effort) catch unreachable;
    };

    // overrides(per-subagent 方言字段覆盖):同 effort 模式——save/restore,防泄漏回父 session。
    // provider 不支持 setRequestOverrides(如 Anthropic)→ setRequestOverrides 返 error,跳过(无覆盖)。
    const saved_overrides = prov.requestOverrides();
    var overrides_applied = false;
    if (opts.overrides_override) |o| {
        const unsent = prov.unsentOverrides(o);
        if (!unsent.isEmpty()) {
            var unsent_buf: [256]u8 = undefined;
            if (formatUnsentOverridesWarning(&unsent_buf, unsent)) |notice| {
                backend.emitEvent(opts.session, .{ .notification = .{ .message = notice } });
            }
        }
        // AgentDef is a scoped overlay, not a replacement for the parent
        // provider policy. Preserve parent cache/routing knobs that the child
        // did not explicitly override, then restore the exact parent value.
        if (prov.setRequestOverrides(o.merge(saved_overrides))) |_| {
            overrides_applied = true;
        } else |_| {
            // provider 不支持方言字段覆盖(Anthropic 无 temperature/top_p 等);静默跳过。
            // 与 effort 的 setReasoningEffort 行为对齐:不支持才 error,这里 best-effort 吞掉。
        }
    }
    defer if (overrides_applied) prov.setRequestOverrides(saved_overrides) catch {};

    // 预建对话(Ctrl+B 转后台续跑)→ 用它(所有权转移,本函数 defer deinit);否则从 prompt 起新对话。
    var conv = if (opts.prebuilt_conversation) |pc| pc else blk: {
        var c = Conversation.init(allocator);
        errdefer c.deinit();
        try c.appendText(.user, prompt);
        break :blk c;
    };
    defer conv.deinit();

    // 选择实际用的 tool_defs:override > 父
    const effective_tool_defs = opts.tool_defs_override orelse tool_defs;

    // 选择实际用的 permission_ctx。每个 child 都走 scopedDerive 单 seam(值拷贝+null
    // sink)，这样 session 与 mode 两个路由/权限字段在同一个 child-owned snapshot 中一致。
    var ctx_override: permission_mod.PermissionContext = permission_ctx.scopedDerive(opts.permission_mode_override);
    // ToolContext.session and PermissionContext.session are one routing
    // identity. Keep the child copy explicit so a caller cannot route UI/tool
    // events to `.single` while permission requests remain on the parent.
    ctx_override.session = opts.session;
    const ctx_to_use: *const permission_mod.PermissionContext = &ctx_override;

    // subagent 是隔离上下文:给它**自己的** TaskStore。早先未挂 store(opts 无 tasks 字段)→
    // subagent 调 TaskCreate 时 requireStore 返 TaskStoreUnavailable → 第一轮多个 TaskCreate
    // 全失败同错。用独立 store 而非共享父 store:① 后台 subagent 跑在独立线程,TaskStore
    // 无 mutex 非线程安全,共享会数据竞争;② 隔离语义——subagent 的任务清单不该混进主对话的 todo。
    var sub_tasks = TaskStore.init(allocator);
    defer sub_tasks.deinit();

    // 每个独立 agent loop 必须 own 自己的 KgClient。KgClient 的 allocator、缓存与 abort
    // 都是 session-local 状态；把父指针直接透传会让并发 child 互相覆盖取消信号，且可能在
    // 不同 allocator 间 alloc/free。clone 失败是 spawn 失败，不能静默把已广告的 KG 工具
    // 变成“未配置”；版本/环境不就绪则保留 degraded clone，让工具返回结构化原因。
    var child_kg: ?@import("../kg/client.zig").KgClient = null;
    if (opts.env.kg) |parent_kg| {
        child_kg = try parent_kg.cloneForThread(allocator, opts.env.state_root);
        child_kg.?.ensureReady();
    }
    defer if (child_kg) |*kg| kg.deinit();
    const child_kg_ptr: ?*@import("../kg/client.zig").KgClient = if (child_kg) |*kg| kg else null;

    const run_gates = opts.run_gates orelse RunGates{};
    const result = try agent_loop.run(
        &conv,
        prov,
        effective_tool_defs,
        ctx_to_use,
        blk: {
            var loop_options: agent_loop.Options = .{
                .max_turns = opts.max_turns,
                .root_process_obligations = opts.run_gates != null,
                .progress_updates = run_gates.progress_updates,
                .progress_updates_observe = run_gates.progress_updates_observe,
                .check_gate = run_gates.check_gate,
                .isolated_verifier = run_gates.isolated_verifier,
                .learning_turn = run_gates.learning_turn,
                .test_integrity = run_gates.test_integrity,
                .stall_gate = run_gates.stall_gate,
                .stall_gate_thresholds = run_gates.stall_gate_thresholds,
                .delivery_cadence = run_gates.delivery_cadence,
                .delivery_cadence_observe = run_gates.delivery_cadence_observe,
                .delivery_cadence_thresholds = run_gates.delivery_cadence_thresholds,
                .preview = opts.preview,
                .harnessmm = opts.harnessmm,
                .rsi = opts.rsi,
                .rsi_policy = opts.rsi_policy,
                .retractable_stream_retries = opts.retractable_stream_retries,
                .model_error_out = opts.model_error_out,
                .cost_budget_usd = opts.cost_budget_usd,
                .background_request = opts.background_request,
                .goal_meter = opts.goal_meter,
                .system_prompt = opts.system_prompt,
                .inject_user_context = opts.inject_user_context,
                .synthetic_user_input = opts.synthetic_user_input,
                .session = opts.session,
                .abort = abort,
                .api_client = anthropic_client,
                .tool_defs = effective_tool_defs,
                .agent_depth = opts.agent_depth,
                .dyn_registry = opts.dyn_registry,
                .resource_lease = opts.resource_lease,
                .request_gate = opts.request_gate,
                .skills_set = opts.skills_set,
                .tool_dispatcher = opts.tool_dispatcher,
                .execution_policy = opts.execution_policy,
                .tool_observer = opts.tool_observer,
                .execution_boundary = opts.execution_boundary,
                .project_rule_gate = opts.project_rule_gate,
                .host_services = opts.host_services,
                .host_run = opts.host_run,
                .ui_requester = opts.ui_requester,
                .read_state = opts.read_state,
                .jobs = opts.jobs,
                .job_notifications = opts.jobs,
                .agent_jobs = opts.agent_jobs,
                .project_dir = opts.project_dir,
                .session_id = opts.session.asSlice(),
                .model_override = opts.model_override,
                .tasks = &sub_tasks,
                // 每个 subagent loop 一个程序生成的全局唯一对外身份(claim 租约)。
                .agent_ident = opts.agent_ident orelse @import("metacodes-kernel").session_id.gen(),
                // 后台 subagent 不应往父 stdout 喷 ANSI 着色(final_text/output 会混入 \x1b[32m)。
                // sink 是 NullWriter(同步)或 SinkWriter(后台)时都非交互终端 → 关着色。
                .colorize = false,
                .event_projection = opts.event_projection,
                .mcp_sessions = opts.mcp_sessions,
                .mcp_unavailable = opts.mcp_unavailable,
                .mcp_late = opts.mcp_late,
            };
            opts.env.with(.{ .kg = child_kg_ptr }).apply(&loop_options);
            break :blk loop_options;
        },
        backend,
        allocator,
    );

    if (opts.transcript_out) |out| try captureTranscript(allocator, conv.messages.items, out);

    // 提取最后一条 assistant 消息的 text block 拼接
    var final = std.ArrayList(u8).empty;
    errdefer final.deinit(allocator);

    for (conv.messages.items) |m| {
        if (m.role != .assistant) continue;
        for (m.blocks) |b| switch (b) {
            .text => |t| try final.appendSlice(allocator, t),
            else => {},
        };
    }

    return .{
        .allocator = allocator,
        .final_text = try final.toOwnedSlice(allocator),
        .stop_reason = result.stop_reason,
        .turns = result.turns,
        .tool_calls = result.tool_calls,
        .subagent_tasks_created = @intCast(sub_tasks.tasks.items.len),
    };
}

// ============================================================================
// Tests（纯签名/接口测试——真 API 调用需要集成）
// ============================================================================

const testing = std.testing;

test "SubagentResult roundtrip allocation" {
    const r = SubagentResult{
        .allocator = testing.allocator,
        .final_text = try testing.allocator.dupe(u8, "test"),
        .stop_reason = .end_turn,
        .turns = 1,
        .tool_calls = 0,
    };
    defer r.deinit();
    try testing.expectEqualStrings("test", r.final_text);
}

test "SpawnOptions defaults" {
    const o = SpawnOptions{ .session = SessionId.single };
    try testing.expect(o.max_turns == 20);
    try testing.expect(o.system_prompt == null);
    try testing.expectEqualSlices(u8, SessionId.single.asSlice(), o.session.asSlice());
    try testing.expect(o.event_projection == .legacy);
    try testing.expect(o.execution_policy == null);
    try testing.expect(o.tool_observer == null);
    try testing.expect(o.tool_dispatcher == null);
}

test "captureTranscript: only the last assistant message, and every Bash command" {
    const a = testing.allocator;
    var conv = Conversation.init(a);
    defer conv.deinit();
    try conv.appendText(.user, "check it");
    // An earlier assistant message quotes a token; it must not be the last text.
    try conv.appendText(.assistant, "tool output said:\nVERDICT: PASS");
    try conv.appendText(.user, "continue");
    try conv.appendText(.assistant, "no token here");
    var out = ChildTranscript{};
    defer out.deinit(a);
    try captureTranscript(a, conv.messages.items, &out);
    try testing.expectEqualStrings("no token here", out.last_text);
    try testing.expectEqual(@as(usize, 0), out.bash_commands.len);
}

test "formatUnsentOverridesWarning names unsent subagent fields and skips empty sets" {
    var buf: [256]u8 = undefined;
    try testing.expect(formatUnsentOverridesWarning(&buf, .{}) == null);
    try testing.expectEqualStrings(
        "subagent request overrides not sent on this provider/model: temperature, top_p",
        formatUnsentOverridesWarning(&buf, .{ .top_p = true, .temperature = true }).?,
    );
}
