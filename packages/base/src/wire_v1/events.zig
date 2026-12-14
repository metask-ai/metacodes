const types = @import("types.zig");
const typed_submission = @import("typed_submission.zig");

/// **跨 UI session 配置变更**(U4)。多 UI 附着同一 session 时的状态广播源。
/// 只含**跨 UI 关心的 session 级配置**——model/mode/dirs/reasoning;theme 是
/// TUI 呈现层本地态(web/gui 各有自己的),不进核心事件(且 theme.Variant 是 UI 类型,
/// 进核心会破坏 lib UI-free 边界)。用 union → CoreEvent 只加 1 个 case,加轴时内层
/// exhaustive switch 编译期强制所有消费者处理。
///
/// **借用契约(Linus U4 定)**:.model/.dirs 是 borrow slice,**只在 emit 同步窗口有效**;
/// sink 若跨线程留存(web journal)必须落地时 dup。.mode/.reasoning 值语义,安全。
pub const ConfigChange = union(enum) {
    model: []const u8, // 新 model(borrow;sink 跨线程留存须 dup)
    mode: types.PermissionMode, // 值语义
    dirs: []const u8, // 新增/变更的目录(borrow;sink 跨线程留存须 dup)
    reasoning: ?types.ReasoningEffort, // 值语义
    /// issue #16:路由变更。model 名不足以标识路由——同一个可见 model 名可能来自
    /// 不同 provider / channel / 协议 / 账号,只广播 model 名会让进程外 UI 显示一条
    /// 它无法区分的"变更"。全部是 borrow(同 config_changed 契约)。
    route: Route,
};

pub const Route = struct {
    provider_id: []const u8,
    channel_id: []const u8,
    protocol: []const u8,
    /// 线上真正发送的 model id。
    request_model_id: []const u8,
    /// `offer-<32 hex>`;进程外 UI 用它精确指认这条路由。
    offer_id: []const u8,
    /// 绑定的凭证引用(账号),无绑定为 null。**永不含密钥**。
    credential_ref: ?[]const u8 = null,
    /// 作用域:once / session / global。
    scope: []const u8,
};

/// **session 生命周期事件**(U5)。进 journal seq 流(附着重放可见 session 边界)。同 config_changed
/// 用 union → CoreEvent 只加 1 case,加变体时内层 exhaustive switch 编译期强制消费者处理。
/// created="session 诞生"一次性,挂**事件流建立点作 seq 0**(非 App 装配/attach——那样丢/重复);
/// closed 在 session 结束。payload=session_id(borrow;sink 跨线程留存须 dup,同 config_changed 契约)。
/// **loaded(/resume)暂不列**:它需 SessionId.fromSlice(M1 未实现)+ 修 session_id 漂移
/// (handleResume 换 conversation 但不改 session_id,task#16)——待那个 bounded fix 落地再加
/// loaded 变体(遵"声明=接线=测试":不声明未接线的变体)。
pub const SessionLifecycle = union(enum) {
    created: []const u8, // session_id
    closed: []const u8, // session_id
};

/// **配置变更事件出口**(U4)。App **持有**(非借生成期 backend——config 变更在 run 外的
/// 空闲点),生命周期=session。各轴的**单写侧**(model→syncModelMirrors、mode→
/// permission_ctx.setMode、dirs/reasoning→App 方法)在 mutate 后经它 emit。driver 单线程 emit。
///
/// **借用契约**:传入的 ConfigChange 里 .model/.dirs 是 borrow，**只在本 emit 调用同步窗口有效**。
/// sink 实现若跨线程留存（web journal 落盘供 SSE 线程读）**必须在 emitFn 内 dup**；同步消费
/// （TUI 立即重绘）即用即弃。此契约与 CoreEvent 其余 borrow slice 一致（消费者留存自负拷贝）。
pub const ConfigEventSink = struct {
    ctx: *anyopaque,
    emitFn: *const fn (ctx: *anyopaque, ev: ConfigChange) void,
    pub fn emit(self: ConfigEventSink, ev: ConfigChange) void {
        self.emitFn(self.ctx, ev);
    }
};

/// The Run a CoreEvent belongs to, as the EventSink reported it, and the
/// opaque trace ID the Host's caller attached to the submission.
pub const RunContext = struct {
    run_id: u64,
    trace_id: ?[]const u8 = null,
};

/// Events a session service emits around the kernel's. Borrowed slices.
pub const HostEvent = union(enum) {
    /// A queued submission became the input of Run `run_id` (`UserMessage`).
    user_message: UserMessage,
    /// Run `run_id` ended: `stop_reason` when it returned, `error_name` when
    /// it failed. `model_error` says why, when the stop was a model failure.
    run_done: struct { run_id: u64, trace_id: ?[]const u8 = null, stop_reason: ?[]const u8 = null, error_name: ?[]const u8 = null, model_error: ?@import("../api/model_error.zig").View = null },
    /// A configuration command was applied (`ok`) or refused. `command` names
    /// it: SessionHost's `Command` tag, or the verb of a `--web`/`serve`
    /// `/command` line (`mode`, `edit`, …; `shell` for `!cmd`, `prompt` for
    /// plain text). `error_name` is set exactly when `ok` is false. `message`
    /// is what the command reports for a person (`--web`/`serve`: its outcome
    /// or a shell command's output); SessionHost has none.
    command_result: struct { command: []const u8, ok: bool, error_name: ?[]const u8 = null, message: ?[]const u8 = null },
    /// A message (`--web`/`serve` `POST /message`, UDS `message`; a
    /// SessionHost `Submission`) started no Run: its `model` or
    /// `permission_mode` was refused, neither was applied
    /// and its `text` stayed out of the conversation. It takes the place of
    /// that message's `user_message`. `model` and `permission_mode` repeat
    /// what the message asked for (null when not given; the mode in the
    /// spelling `/state` reports); `message` says why, in words.
    message_rejected: struct { message: []const u8, text: []const u8, model: ?[]const u8 = null, permission_mode: ?[]const u8 = null },
    /// The Session can no longer run; the Host must close it. Work still
    /// queued was dropped and is counted.
    session_poisoned: struct { error_name: []const u8, dropped: usize },
    /// Run `run_id` resumes a Run that ended `suspended` on UI request
    /// `request_id`, whose `ui_request_closed` precedes this line (#446). It
    /// takes the place of `user_message` as the Run's first line, and
    /// `trace_id` is the suspended Run's.
    run_resumed: struct { run_id: u64, trace_id: ?[]const u8 = null, request_id: u64 },
};

/// `user_message`'s payload. `text` is the submitted text. `replaces` is the
/// 1-based position of the user message it was submitted to replace
/// (edit-and-rerun): that message and everything after it leave the
/// conversation before the Run, unless `run_done` names the refusal
/// (`PositionOutOfRange`, `NotUserMessage`, `PositionCompacted`). Null when
/// the text is appended after the whole conversation.
///
/// A typed submission (#447) adds `source`, `kind`, `idempotency_key` and
/// `attributes` (one JSON object), appended under doc/WIRE_PROTOCOL.md §4's
/// additive rule 2. Each is written only when the submission had it, so the
/// line of a submission without them keeps its bytes.
pub const UserMessage = struct {
    run_id: u64,
    trace_id: ?[]const u8 = null,
    text: []const u8,
    replaces: ?usize = null,
    source: ?[]const u8 = null,
    kind: ?[]const u8 = null,
    idempotency_key: ?[]const u8 = null,
    attributes: []const typed_submission.Attribute = &.{},
};

pub const JournalEvent = union(enum) {
    config_changed: ConfigChange,
    session_lifecycle: SessionLifecycle,
    text_chunk: []const u8,
    stream_done,
};
