pub const PermissionMode = @import("../util/permission_mode.zig").PermissionMode;
pub const ReasoningEffort = @import("../util/reasoning_effort.zig").ReasoningEffort;

pub const AskQuestion = struct {
    question: []const u8,
    header: []const u8,
    multi: bool,
    options: []const AskOption,
};
/// AskUserQuestion 的结构化输入(解析+校验在 ask_user.zig 做,渲染在 dialog/ask_question.zig)。
pub const AskOption = struct {
    label: []const u8,
    description: []const u8,
    /// 单选 preview 内容(ASCII/markdown mockup),空=无。选中时右侧 side-by-side 框展示。
    preview: []const u8 = "",
};
pub const PermissionChoice = enum {
    /// 本次允许
    allow_once,
    /// 永久允许该工具(写 settings.local.json)
    allow_always,
    /// 本次拒绝
    deny_once,
    /// 该 session 不再询问该工具(临时 deny 规则)
    deny_tool_session,
};

/// UI 请求(backend → 渲染对应对话框,同步阻塞拿用户选择)。
pub const UiRequest = union(enum) {
    /// AskUserQuestion:一组多选问答。
    ask_question: []const AskQuestion,
    /// 权限确认:工具名 + 参数预览。
    permission: struct { tool: []const u8, args: []const u8, reason: ?[]const u8 = null },
    /// L2:可扩展信封(动态 UI 北极星)。core 不理解 kind 的语义,只把它**转发**给 backend;
    /// backend(可能是临时起的 web 服务/GUI/客户端)据 kind 渲染对应界面、收集结构化结果。
    /// 例:kind="video_timeline",payload_json=时间线规格(HTML/参数 schema),响应是用户编辑后的
    /// 剪辑参数 JSON。两个具名变体(ask_question/permission)保留——它们高频且语义
    /// 稳定,具名比 custom 更类型安全;custom 是 escape hatch,不是替代。
    /// 同步终端 backend(TuiBackend)无法渲染任意界面 → 返 error.CustomUiUnsupported(工具兜底)。
    ///
    /// **schema 责任**:kind 的 payload_json 与响应 result JSON 的 schema **由发起 tool 与 renderer
    /// 双方约定**——core 不校验(它不懂任何 kind,这是 opaque passthrough 的代价与本分)。两端
    /// 跨进程时尤其要**版本化**,否则 JSON 在 tool↔renderer 间裸奔会 schema drift:kind 写成
    /// `<name>@<major>`,跨进程前端在能力帧里逐个声明它能渲染的 kind(frontend_capabilities.zig,
    /// doc/WIRE_PROTOCOL.md §3),core 精确匹配,不匹配的请求不通告、直接 unavailable。未带版本的
    /// kind 只送得到未声明能力的前端。当前(L2)仅协议合约就位,首个真实生产负载待 L3 挂起路径接入。
    custom: struct { kind: []const u8, payload_json: []const u8 },
};

/// UI 响应(用户的选择)。tag 与对应 UiRequest 一一对应。
pub const UiResponse = union(enum) {
    /// ask_question 每问选中的 label(s)(多选用 ", " 拼接)。owned by allocator(caller free)。
    answers: []const []const u8,
    /// 权限选择。
    permission: PermissionChoice,
    /// L2:custom 请求的结构化结果 JSON(backend 收集、序列化)。owned by allocator(caller free)。
    /// core/工具不解析其语义,原样回传给发起的工具(工具自己懂 kind 对应的 schema)。
    custom: []const u8,
};

/// A requester's error for a request that was announced and then ended with
/// nobody's answer (doc/WIRE_PROTOCOL.md §1.4). Each one fails closed, as any
/// requester error does; the permission gate also tells the model which it
/// was instead of reporting the user's refusal. `out` is not written.
pub const Unanswered = error{
    /// Nobody answered before the Host's deadline.
    UiRequestTimedOut,
    /// An interrupt or a close cancelled the request before anyone answered.
    UiRequestCancelled,
    /// An answer arrived but could not be read.
    UiAnswerUnreadable,
};

pub const EventTag = enum {
    text_chunk,
    notification,
    thinking_chunk,
    stream_begin,
    tool_start,
    set_current_tool,
    tool_progress,
    progress,
    clear_current_tool,
    tool_result,
    file_changes,
    usage,
    config_changed,
    session_lifecycle,
    agent_lifecycle,
    tasks_changed,
    context_warning,
    auto_compact,
    context_projection,
    input_adopted,
    retry_notice,
    wait_notice,
    retry_attempt,
    environment_fault,
    stream_done,
    output_segment_begin,
    output_segment_end,
    thinking_discarded,
    ui_request_pending,
    ui_request_resolved,
    prompt_manifest,
    goal_updated,
    diag_turn_begin,
    diag_turn_end,
    diag_model_request,
    diag_compact_request,
    diag_compact_begin,
    diag_compact_end,
    diag_tool_stage,
    diag_breaker_tripped,
    diag_cache_break,
    diag_continuation,
    policy_decision,
    diag_run_end,
};
