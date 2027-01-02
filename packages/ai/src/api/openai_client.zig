//! OpenAIClient:讲 OpenAI chat/completions 协议的 Provider 实现(多 Provider 重构 P3)。
//!
//! 证明点:这是第二个真 provider——它的 wire 协议(请求 body / SSE 事件)与 Anthropic 完全不同,
//! 但它产出**同一套中立 IR**(StreamEvent: text/tool_use_start/usage/done),经同一个 Provider vtable
//! 暴露。**agent_loop / Conversation / 中立 IR / provider.zig 一行不改**就能用它跑。这是"真多协议"
//! (区别于 cc 全归一成 Anthropic SDK)的端到端兑现。
//!
//! 范围(P3+,非生产级 OpenAI client):文本流 + **并行 tool_calls**(function calling)
//! + usage(含缓存命中 cached_tokens,经 stream_options.include_usage)。
//!   - **并行 tool_calls(P0.1 已实现)**:按 delta 的 `index` 分槽累积(ToolCallAcc),done 时
//!     每槽 flush 一个 tool_use_start,executeSlots 真并发执行;请求侧每个 tool_result 独立
//!     {role:"tool"} 回传。见 parseChunk tool_calls 分支 / buildFlush / serializeOpenAIMessage。
//! `function.arguments` 的每个 SSE 字符串片段按**原始转义字节**拼进 tool-call `index`
//! 槽,flush 时一次解除外层 JSON 转义(decode-once,见 buildFlush)——被 chunk 边界
//! 拆开的 `\uXXXX` 代理对因此无损,字符串字段和反斜杠以原始 JSON 字节进入工具层。
//! **建连重试 / 429 退避 / 取消 / 上下文超限(issue #434)**:pSendStreamRetry 跑与 Anthropic
//! 同一个 `client_mod.ConnectRetryFor`(瞬态网络、429、500/502/503 按 max_retries 指数退避,
//! Retry-After 优先,reporter 照报);非 200 按同一张 HTTP 分类表出错名(ContextWindowExceeded
//! 带数字,见 lastContextWindowNumbers);等响应头时被取消是 error.Aborted。
//! **诚实登记——以下未做**:
//!   - **非流式 pSend**:返回 error.NotImplemented → auto-compact summary 在 OpenAI 路径退化成
//!     纯丢老消息(compact_summary.summarize catch 兜底,不崩)。
//!   - **max_tokens/context_window**:output 由 `outputBudgetFor` 一处解析。路由声明的厂商有文档字段时(`request_overrides.zig`),`--max-tokens` 和 run policy 的 max_tokens override 外发原值并作请求预算;未显式指定且无 Host 声明时,catalog 的输出上限,或已核实内置 profile 的输出上限(后者只在请求地址是该厂商的官方端点时)按 `min(limit, window / 2)` 外发并作请求预算。其余路由、非官方端点上的内置型号、未知模型和 Host 声明只进本地预算,从不外发;context window 按 Host 声明 > ModelContext > catalog > 已核实内置 profile > 128000 兜底;窗口不是 Host 声明时,窗口水位的输出预留不超过窗口一半。
//!   - **keep_alive=false**(每请求新连接):牺牲连接池(省 TLS 握手)换稳定性;流式池化收益小。
//!   - thinking/o1-reasoning、prompt cache、completion(非 chat)。
//!
//! 协议差异(本文件锁住的全部脏活):
//!   - URL:{base}/v1/chat/completions(Anthropic 是 /v1/messages)
//!   - 认证:Authorization: Bearer {key}(凑巧同 Anthropic;无 anthropic-version header)
//!   - 请求 body:{model, messages:[{role,content|tool_calls|tool_call_id}], tools:[{type:function,...}], stream}
//!   - SSE:data: {choices:[{delta:{content|tool_calls}, finish_reason}]} / data: [DONE]
//!
//! **Responses API(issue #4)**:protocol=.responses 时同一 Client 改讲 /v1/responses——
//! 请求走 serializeOpenAIResponsesRequest(input items / instructions / 扁平 tools /
//! reasoning:{effort} / store:false),SSE 走 parseResponsesChunk(typed 事件,无 [DONE])。
//! 协议是显式配置(--openai-protocol / METACODES_OPENAI_PROTOCOL),绝不从 base_url/model 推断。

const std = @import("std");
const token_refresh_mod = @import("token_refresh.zig");
const http = std.http;
const name_lookup = @import("platform").name_lookup;
const connection_gate = @import("connection_gate.zig");
const ResponseStatus = @import("http_status.zig").ResponseStatus;
const http_status = @import("http_status.zig");
const http_connection = @import("http_connection.zig");
const http_proxy = @import("http_proxy.zig");
const no_redirects = http_status.no_redirects;
const log = @import("metacodes-base").util.log;
const types = @import("../types.zig");
const json_mod = @import("../json.zig");
const util_json = @import("metacodes-base").util.json;
const tool_args_wire = @import("tool_args_wire.zig");
const api_stream = @import("stream.zig");
const provider_mod = @import("provider.zig");
const client_mod = @import("../client.zig");
const model_error = @import("model_error.zig");
const liveness_reader = @import("liveness_reader.zig");
const html_portal = @import("html_portal.zig");
const capability = @import("capability.zig");
const cache = @import("cache.zig");
const request_overrides = @import("request_overrides.zig");
const context_pressure = @import("../core/context_pressure.zig");
const dialect_mod = @import("dialect.zig");
const openrouter_dialect = @import("dialects/openrouter.zig");
const catalog_mod = @import("catalog.zig");
const image_capability = @import("image_capability.zig");
const auth_header_mod = @import("auth_header.zig");
const credential_mod = @import("credential_cell.zig");
const error_class = @import("error_class.zig");
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const model_context_mod = @import("model_context.zig");
const model_limits_mod = @import("model_limits.zig");
const RequestProfile = @import("../provider/request_profile.zig").RequestProfile;
const chatgpt_claims = @import("../provider/chatgpt_claims.zig");
const reasoning_capture = api_stream.reasoning_capture;
const reasoning_item = @import("request.zig").reasoning_item;
const codex_usage = @import("codex_usage.zig");
const last_error = @import("last_error.zig");

const StreamEvent = api_stream.StreamEvent;
const StreamHandle = api_stream.StreamHandle;
const StopReason = api_stream.StopReason;
const UsageDelta = api_stream.UsageDelta;

pub const DEFAULT_OPENAI_URL = "https://api.openai.com/v1/chat/completions";
pub const DEFAULT_OPENAI_RESPONSES_URL = "https://api.openai.com/v1/responses";

pub const OpenAIClient = struct {
    pub const RefreshFn = token_refresh_mod.RefreshFn;
    pub const AbortableRefreshFn = token_refresh_mod.AbortableRefreshFn;
    allocator: std.mem.Allocator,
    /// Read when each request's header is built (see `client_mod.Client.credential`).
    credential: credential_mod.Credential,
    /// 完整端点 URL 覆盖(可指向 MockServer / 自建中转站)。null = 按 protocol 选官方端点
    /// (effectiveUrl)。存 init 入参原样——protocol 可在 init 后设置(precedent app.zig)。
    base_url: ?[]const u8,
    web_search: ?types.WebSearchRoute = null,
    model: []const u8,
    http_client: http.Client,
    observe_io: http_connection.ObservedIo,
    abort_registry: provider_mod.RequestAbortRegistry = .{},
    external_abort_registry: ?*provider_mod.RequestAbortRegistry = null,
    /// 收头阶段空闲上限,见 client.zig DEFAULT_STREAM_IDLE_TIMEOUT_MS;init 时从 env 取,测试可直接改字段。
    stream_idle_timeout_ms: u64 = client_mod.DEFAULT_STREAM_IDLE_TIMEOUT_MS,
    /// 正文阶段空闲上限的平覆盖;null = 按 max_tokens 自动(client.zig bodyIdleLimitMs)。
    stream_body_idle_timeout_ms: ?u64 = null,
    connect_timeout_ms: u64 = client_mod.DEFAULT_CONNECT_TIMEOUT_MS,
    connect_retry_budget_ms: u64 = client_mod.CONNECT_RETRY_BUDGET_MS,
    retry_base_ms: u64 = 0,
    max_tokens: u32 = 4096,
    max_tokens_override: ?u32 = null,
    context_window: u32 = 128_000,
    model_context: ?*const model_context_mod.ModelContext = null,
    reasoning_effort: ?types.ReasoningEffort = null,
    /// OpenAI wire 协议(显式配置,组装层从 config.openai_protocol 塞;绝不从 URL 推断)。
    protocol: types.OpenAIProtocol = .chat_completions,
    /// 方言字段覆盖(null = profile 默认)。来源:计划 jolly-glacier。
    overrides: request_overrides.RequestOverrides = .{},
    /// Provider-declared authentication for the selected offer (issue #16).
    /// Null keeps the historical `authorization: Bearer <key>` bytes exactly.
    auth_scheme: ?auth_header_mod.AuthScheme = null,
    dialect_resolver: dialect_mod.Resolver = .{},
    /// The dialect the route declares (`ModelOffer.dialect`): the bound model's
    /// entry declaration applies to `model` only, the route's to any model a
    /// request names. Empty infers it from the model name. Set with the route,
    /// like `auth_scheme`.
    declared_dialect: dialect_mod.DialectDeclaration = .{},
    /// The provider's model catalog, when the caller has one (owned). Its
    /// image_input declarations override the family table (issue #273).
    catalog: ?catalog_mod.Catalog = null,
    /// Host declarations about models' image input and token limits; they
    /// outrank the catalog and models.toml (issue #273). Owned; empty by
    /// default.
    host_capabilities: image_capability.Declarations = .{},
    server_request_id: [256]u8 = undefined,
    server_request_id_len: usize = 0,
    last_request_id: log.RequestId = .{ .bytes = .{0} ** 12 },
    last_http_status: u16 = 0,
    token_refresh: token_refresh_mod.TokenRefresh = .{},
    last_retry_attempt: u32 = 0,
    /// Numbers the last head-phase overflow body carried (cleared on the next
    /// accepted response), for the agent loop's context recovery.
    last_context_window_numbers: error_class.ContextWindowNumbers = .{},

    pub fn init(allocator: std.mem.Allocator, io: std.Io, api_key: []const u8, model: []const u8, base_url: ?[]const u8) OpenAIClient {
        const base_io = name_lookup.cancelable(http_connection.ObservedIo.unwrap(io));
        return .{
            .allocator = allocator,
            .credential = .{ .fixed = api_key },
            .base_url = base_url,
            .model = model,
            .http_client = http.Client{ .allocator = allocator, .io = base_io },
            .observe_io = http_connection.ObservedIo.init(base_io),
            .stream_idle_timeout_ms = client_mod.streamIdleTimeoutMsFromEnv(),
            .stream_body_idle_timeout_ms = client_mod.streamBodyIdleTimeoutMsFromEnv(),
        };
    }
    pub fn deinit(self: *OpenAIClient) void {
        self.token_refresh.deinit(self.allocator);
        self.abort_registry.deinit(self.allocator);
        self.observe_io.unbind(&self.http_client);
        self.http_client.deinit();
        if (self.catalog) |*catalog| catalog.deinit();
        self.host_capabilities.deinit();
    }

    pub fn serverRequestId(self: *const OpenAIClient) []const u8 {
        return self.server_request_id[0..self.server_request_id_len];
    }

    pub fn setRefreshCallback(self: *OpenAIClient, ctx: *anyopaque, callback: RefreshFn) void {
        self.token_refresh.setRefreshCallback(ctx, callback);
    }

    pub fn setAbortableRefreshCallback(self: *OpenAIClient, ctx: *anyopaque, callback: RefreshFn, abortable: ?AbortableRefreshFn) void {
        self.token_refresh.setAbortableRefreshCallback(ctx, callback, abortable);
    }

    /// 本次请求的实际端点:显式 base_url 优先,否则按 protocol 选官方端点。
    fn effectiveUrl(self: *const OpenAIClient) []const u8 {
        return self.base_url orelse switch (self.protocol) {
            .chat_completions => DEFAULT_OPENAI_URL,
            .responses => DEFAULT_OPENAI_RESPONSES_URL,
        };
    }

    // ── Provider vtable ──────────────────────────────────────────────────────
    pub fn provider(self: *OpenAIClient) provider_mod.Provider {
        return .{
            .ctx = @ptrCast(self),
            .host_capabilities = &self.host_capabilities,
            .modelFn = &pModel,
            .sendStreamFn = &pSendStream,
            .sendStreamRetryFn = &pSendStreamRetry,
            .sendFn = &pSend,
            .cancelFn = &pCancel,
            .maxTokensFn = &pMaxTokens,
            .maxInputTokensFn = &pMaxInputTokens,
            .maxTokensForFn = &pMaxTokensFor,
            .maxInputTokensForFn = &pMaxInputTokensFor,
            .outputReserveForFn = &pOutputReserveFor,
            .reasoningEffortFn = &pReasoningEffort,
            .setReasoningEffortFn = &pSetReasoningEffort,
            .routeFn = &pRoute,
            .requestOverridesFn = &pRequestOverrides,
            .setRequestOverridesFn = &pSetRequestOverrides,
            .unsentOverridesFn = &pUnsentOverrides,
            .supportsFn = &pSupports,
            .supportsForModelFn = &pSupportsForModel,
            .imageInputFn = &pImageInput,
            .visionModelsFn = &pVisionModels,
            .requestIdTextFn = &pRequestIdText,
            .serverRequestIdFn = &pServerRequestId,
            .httpStatusFn = &pHttpStatus,
            .retryAttemptFn = &pRetryAttempt,
            .lastContextWindowNumbersFn = &pLastContextWindowNumbers,
            .endpointIdFn = &pEndpointId,
            .waitRegistryFn = &pWaitRegistry,
            .bodyWaitEnabledFn = &pBodyWaitEnabled,
        };
    }
    fn activeAbortRegistry(self: *OpenAIClient) *provider_mod.RequestAbortRegistry {
        return self.external_abort_registry orelse &self.abort_registry;
    }

    fn pWaitRegistry(ctx: *anyopaque) ?*provider_mod.RequestAbortRegistry {
        return cast(ctx).activeAbortRegistry();
    }
    fn pBodyWaitEnabled(ctx: *anyopaque) bool {
        return cast(ctx).stream_idle_timeout_ms != 0;
    }
    fn pLastContextWindowNumbers(ctx: *anyopaque) error_class.ContextWindowNumbers {
        return cast(ctx).last_context_window_numbers;
    }
    fn pEndpointId(ctx: *anyopaque) []const u8 {
        return cast(ctx).effectiveUrl();
    }
    inline fn cast(ctx: *anyopaque) *OpenAIClient {
        return @ptrCast(@alignCast(ctx));
    }
    fn pModel(ctx: *anyopaque) []const u8 {
        return cast(ctx).model;
    }
    fn pRoute(ctx: *anyopaque) ?provider_mod.ProviderRoute {
        const self = cast(ctx);
        return .{
            .kind = .openai,
            .base_url = self.base_url orelse "",
            .model = self.model,
            // A replaceable credential is never lent: no delegable route.
            .credential = self.credential.lendable() orelse return null,
            .auth_scheme = self.auth_scheme,
            .openai_protocol = self.protocol,
        };
    }
    /// Provider.requestOverrides() 返回 Client.overrides;同步也镜像 reasoning_effort
    /// 进 overrides.reasoning_effort(若 overrides 未显式设,从 legacy 字段兜底),
    /// 让 serialize 经统一入口拿到 effort。
    fn pRequestOverrides(ctx: *anyopaque) request_overrides.RequestOverrides {
        const self = cast(ctx);
        var o = self.overrides;
        if (o.reasoning_effort == null) o.reasoning_effort = self.reasoning_effort;
        return o;
    }
    fn pUnsentOverrides(ctx: *anyopaque, o: request_overrides.RequestOverrides) request_overrides.OverrideFields {
        const self = cast(ctx);
        return switch (self.protocol) {
            .responses => .{},
            .chat_completions => chatUnsentOverrides(self.allocator, self.dialectFor(self.model), self.model, o),
        };
    }
    fn pSetRequestOverrides(ctx: *anyopaque, o: request_overrides.RequestOverrides) void {
        cast(ctx).overrides = o;
        // 同步 reasoning_effort(若 o 显式设了),保持 legacy 字段一致
        if (o.reasoning_effort) |e| cast(ctx).reasoning_effort = e;
    }
    fn pMaxTokens(ctx: *anyopaque) u32 {
        const self = cast(ctx);
        return pMaxTokensFor(ctx, self.model);
    }
    fn pMaxInputTokens(ctx: *anyopaque) u32 {
        const self = cast(ctx);
        return pMaxInputTokensFor(ctx, self.model);
    }
    fn pMaxTokensFor(ctx: *anyopaque, model: []const u8) u32 {
        return cast(ctx).outputBudgetFor(model).tokens;
    }
    pub fn outputBudgetFor(self: *const OpenAIClient, model: []const u8) request_overrides.OutputBudget {
        const vendor = self.declared_dialect.vendorFor(self.model, model);
        const field = request_overrides.openaiOutputLimitField(self.protocol, vendor, self.declared_dialect.request_profile);
        const builtin = self.builtinLimitsFor(model, vendor);
        const window = self.windowForWithBuiltin(model, builtin);
        return model_limits_mod.resolveOutputBudget(
            field,
            self.max_tokens_override,
            self.host_capabilities,
            if (self.catalog) |*catalog| catalog else null,
            builtin,
            window,
            self.max_tokens,
            model,
        );
    }
    fn builtinLimitsFor(self: *const OpenAIClient, model: []const u8, vendor: ?dialect_mod.Vendor) model_limits_mod.KnownLimits {
        const wire: @import("../provider/profile.zig").Protocol.Wire = switch (self.protocol) {
            .chat_completions => .openai_chat,
            .responses => .openai_responses,
        };
        return model_limits_mod.builtinProfileLimits(vendor, self.declared_dialect.request_profile, wire, model, self.effectiveUrl());
    }
    fn windowForWithBuiltin(self: *const OpenAIClient, model: []const u8, builtin: model_limits_mod.KnownLimits) context_pressure.Window {
        return model_limits_mod.resolveWindow(
            self.host_capabilities,
            self.model_context,
            if (self.catalog) |*catalog| catalog else null,
            builtin,
            self.context_window,
            model,
        );
    }
    fn pMaxInputTokensFor(ctx: *anyopaque, model: []const u8) u32 {
        return cast(ctx).windowFor(model).tokens();
    }
    fn windowFor(self: *const OpenAIClient, model: []const u8) context_pressure.Window {
        const vendor = self.declared_dialect.vendorFor(self.model, model);
        return self.windowForWithBuiltin(model, self.builtinLimitsFor(model, vendor));
    }
    fn pOutputReserveFor(ctx: *anyopaque, model: []const u8) u32 {
        const self = cast(ctx);
        return self.windowFor(model).outputReserve(self.outputBudgetFor(model).tokens);
    }
    fn pReasoningEffort(ctx: *anyopaque) ?types.ReasoningEffort {
        return cast(ctx).reasoning_effort;
    }
    fn pSetReasoningEffort(ctx: *anyopaque, effort: ?types.ReasoningEffort) void {
        const self = cast(ctx);
        self.reasoning_effort = effort;
        self.overrides.reasoning_effort = effort;
    }
    fn pSupports(ctx: *anyopaque, cap: provider_mod.Capability) bool {
        return cast(ctx).supportsForModel(cap, cast(ctx).model);
    }
    fn pSupportsForModel(ctx: *anyopaque, cap: provider_mod.Capability, model: []const u8) bool {
        return cast(ctx).supportsForModel(cap, model);
    }
    fn pImageInput(ctx: *anyopaque, model: []const u8) image_capability.Resolution {
        const profile = cast(ctx).dialectFor(model).profileFor(.openai, model);
        return .{ .supported = profile.supports_image_input, .source = profile.image_input_source };
    }
    fn pVisionModels(ctx: *anyopaque, allocator: std.mem.Allocator) anyerror![]const []const u8 {
        const catalog = &(cast(ctx).catalog orelse return try allocator.alloc([]const u8, 0));
        return catalog.visionModels(allocator);
    }

    /// The dialect for `model` with the Host's or the catalog's image_input
    /// declaration applied (Host first) - the one profile the serializer's
    /// gate and every capability query read, as in the Anthropic client.
    pub fn dialectFor(self: *const OpenAIClient, model: []const u8) dialect_mod.Dialect {
        var dialect = self.dialect_resolver.resolve(.openai, self.declared_dialect.vendorFor(self.model, model), model);
        const from_catalog: ?bool = if (self.catalog) |*catalog| catalog.imageInputFor(model) else null;
        dialect.declareImageInput(self.host_capabilities.imageInputFor(model), from_catalog);
        if (self.catalog) |*catalog| dialect.declareThinkingSwitch(catalog.thinkingSwitchFor(model));
        return dialect;
    }

    pub fn supportsForModel(self: *const OpenAIClient, cap: provider_mod.Capability, model: []const u8) bool {
        return switch (cap) {
            .image_input => self.dialectFor(model).profileFor(.openai, model).supports_image_input,
            .web_search => if (self.web_search) |route| switch (route.source) {
                .backend => true,
                .same_offer => std.mem.eql(u8, route.model, model),
            } else false,
            else => capability.supports(.openai, model, cap),
        };
    }
    fn pRequestIdText(ctx: *anyopaque) []const u8 {
        return cast(ctx).last_request_id.asSlice();
    }
    fn pServerRequestId(ctx: *anyopaque) []const u8 {
        return cast(ctx).serverRequestId();
    }
    fn pHttpStatus(ctx: *anyopaque) u16 {
        return cast(ctx).last_http_status;
    }
    fn pRetryAttempt(ctx: *anyopaque) u32 {
        return cast(ctx).last_retry_attempt;
    }
    fn pSend(ctx: *anyopaque, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, model_override: ?[]const u8) anyerror!provider_mod.ApiResponse {
        // P3 MVP:非流式不实现(compact summary 在 OpenAI 路径下退回纯丢老消息)。诚实返回空。
        _ = ctx;
        _ = messages;
        _ = system;
        _ = tools;
        _ = model_override;
        return error.NotImplemented;
    }
    fn pCancel(ctx: *anyopaque, signal: *const AbortSignal) void {
        cast(ctx).activeAbortRegistry().cancel(signal);
    }
    fn pSendStreamRetry(ctx: *anyopaque, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, abort: ?*const AbortSignal, model_override: ?[]const u8, tool_choice: ?json_mod.ToolChoice, max_retries: u32, retry_base_ms: u64, reporter: ?provider_mod.RetryReporter, user_query: []const u8) anyerror!StreamHandle {
        _ = user_query; // OpenAI 无 server-tool web_search → 无需 query 透传
        // The Messages client's connect retry (issue #434): the request is
        // serialized once, so every attempt sends the same bytes for the same
        // protocol and model.
        const self = cast(ctx);
        const effective_base = if (retry_base_ms > 0) retry_base_ms else self.retry_base_ms;
        var retry = ConnectRetry.initWithBudget(max_retries, effective_base, reporter, abort, self.connect_retry_budget_ms);
        return self.sendStreamWith(messages, system, tools, abort, model_override, tool_choice, &retry);
    }
    fn pSendStream(ctx: *anyopaque, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, abort: ?*const AbortSignal, model_override: ?[]const u8, tool_choice: ?json_mod.ToolChoice, user_query: []const u8) anyerror!StreamHandle {
        _ = user_query; // OpenAI 无 server-tool web_search → 无需 query 透传
        return cast(ctx).sendStreamWith(messages, system, tools, abort, model_override, tool_choice, null);
    }

    const ConnectRetry = client_mod.ConnectRetryFor("openai");

    /// Serializes the request once and sends it: one attempt when `retry` is
    /// null, else as many as `retry` allows.
    fn sendStreamWith(self: *OpenAIClient, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, abort: ?*const AbortSignal, model_override: ?[]const u8, tool_choice: ?json_mod.ToolChoice, retry: ?*ConnectRetry) anyerror!StreamHandle {
        const model = model_override orelse self.model;
        // overrides 从 provider 状态读(reasoning_effort 走 legacy 兜底,tool_choice 走 per-call 参数)。
        // 这样 agent_loop 无需感知 overrides——provider 自己管方言字段。
        var o = self.overrides;
        if (o.reasoning_effort == null) o.reasoning_effort = self.reasoning_effort;
        o.tool_choice = tool_choice;
        o.output_limit = self.outputBudgetFor(model).sent;
        const generation_tokens = if (o.output_limit) |limit| limit.tokens else self.max_tokens;
        const dialect = self.dialectFor(model);
        // 流按这次请求的型号读 list 型 content(子代理的 model_override 可与绑定型号不同)。
        const content_chunks = dialect.profileFor(.openai, model).content_chunks;
        // 图像 tool_result 定案(原生块 / 占位)由序列化器实际报告,随流句柄回传。
        var report = json_mod.SerializationReport{};
        defer report.deinit(self.allocator);
        // wire 协议分派:chat/completions(默认)或 Responses API(typed SSE)。
        const body = switch (self.protocol) {
            .chat_completions => try serializeOpenAIRequestWithOverridesAndDialectReport(self.allocator, model, messages, system, tools, o, dialect, &report),
            .responses => try serializeOpenAIResponsesRequestProfiled(self.allocator, model, messages, system, tools, o, dialect, self.declared_dialect.request_profile, &report),
        };
        defer self.allocator.free(body);
        // Owned here until a stream takes it: every failed attempt leaves it
        // for the next one.
        const placeholder_ids = try report.placeholder_ids.toOwnedSlice(self.allocator);
        var placeholder_ids_owned = true;
        errdefer if (placeholder_ids_owned) self.allocator.free(placeholder_ids);
        model_error.noteReplayed(report.replayed());
        while (true) {
            var retry_hint = client_mod.RetryHint{};
            if (self.doStreamWithAuthReplay(body, abort, dialect, content_chunks, placeholder_ids, generation_tokens, &retry_hint)) |opened| {
                placeholder_ids_owned = false;
                var handle = opened;
                errdefer handle.deinit();
                const stream: *OpenAIStream = @ptrCast(@alignCast(handle.ctx));
                if (report.request_prefix) |prefix| stream.reasoning_details = .init(self.allocator, prefix);
                handle.signed_thinking_sent = report.replayed() != .none;
                try stream.checkHtmlPortal();
                return handle;
            } else |err| {
                const policy = retry orelse return err;
                try policy.afterFailure(err, retry_hint.delay_ms);
            }
        }
    }

    /// One attempt, with the OAuth refresh replay. `image_placeholder_ids`
    /// stays the caller's unless a stream is returned.
    fn doStreamWithAuthReplay(
        self: *OpenAIClient,
        body: []const u8,
        abort: ?*const AbortSignal,
        dialect: dialect_mod.Dialect,
        content_chunks: dialect_mod.ContentChunks,
        image_placeholder_ids: []const []const u8,
        generation_tokens: u32,
        retry_hint: *client_mod.RetryHint,
    ) !StreamHandle {
        self.last_retry_attempt = 0;
        try self.token_refresh.renewBeforeSendAbortable(self.allocator, &self.credential, &self.base_url, abort, "openai");
        return self.doStream(body, abort, dialect, content_chunks, image_placeholder_ids, generation_tokens, 0, retry_hint) catch |err| {
            if (err != error.TokenExpired and err != error.CredentialRejected) return err;
            try self.token_refresh.refreshExpiredAbortable(self.allocator, &self.credential, &self.base_url, abort);
            self.last_retry_attempt = 1;
            retry_hint.* = .{};
            model_error.nextSendIs(.token_replay);
            // No event has been delivered: the body is still the exact slice
            // produced by the serializer, so this is a byte-for-byte replay.
            return self.doStream(body, abort, dialect, content_chunks, image_placeholder_ids, generation_tokens, 1, retry_hint) catch |replay_err|
                return if (replay_err == error.TokenExpired or replay_err == error.CredentialRejected) error.Unauthorized else replay_err;
        };
    }

    /// The most headers a request profile adds: its fixed ones and the
    /// ChatGPT workspace.
    const MAX_PROFILE_HEADERS = 4;

    /// Content type, credential, OpenRouter's app attribution and what a
    /// request profile adds.
    const REQUEST_HEADERS_CAPACITY = 2 + openrouter_dialect.ATTRIBUTION_HEADERS.len + MAX_PROFILE_HEADERS;

    /// The request's extra headers: content type and credential; on a route
    /// in OpenRouter's dialect, who is calling (its app attribution, which no
    /// other route carries); then what the route's request profile adds.
    /// Slices borrow `auth`, the profile's static data and `scratch`.
    fn requestHeaders(
        self: *const OpenAIClient,
        buffer: *[REQUEST_HEADERS_CAPACITY]http.Header,
        auth: auth_header_mod.Header,
        scratch: std.mem.Allocator,
        rid: log.RequestId,
    ) []const http.Header {
        buffer[0] = .{ .name = "content-type", .value = "application/json" };
        buffer[1] = .{ .name = auth.name, .value = auth.value };
        var len: usize = 2;
        if (self.declared_dialect.vendorFor(self.model, self.model) == .openrouter) {
            const attribution = openrouter_dialect.ATTRIBUTION_HEADERS;
            @memcpy(buffer[len..][0..attribution.len], &attribution);
            len += attribution.len;
        }
        const profile = self.declared_dialect.request_profile orelse return buffer[0..len];
        for (profile.headers()) |header| {
            if (len == buffer.len) break;
            buffer[len] = .{ .name = header.name, .value = header.value };
            len += 1;
        }
        if (profile.sendsChatgptAccount() and len < buffer.len) {
            if (chatgpt_claims.accountId(scratch, bearerToken(auth.value))) |account| {
                buffer[len] = .{ .name = "chatgpt-account-id", .value = account };
                len += 1;
            } else log.warnId("openai", rid, "the access token names no ChatGPT workspace; sending without chatgpt-account-id", .{});
        }
        return buffer[0..len];
    }

    /// 发 HTTP POST + 包成中立 StreamHandle(堆框 OpenAIStream,地址稳定)。
    /// `image_placeholder_ids` 成功后归 OpenAIStream;失败时仍归调用方(下一次尝试还要用)。
    fn doStream(self: *OpenAIClient, body: []const u8, abort: ?*const AbortSignal, dialect: dialect_mod.Dialect, content_chunks: dialect_mod.ContentChunks, image_placeholder_ids: []const []const u8, generation_tokens: u32, retry_attempt: u32, retry_hint: *client_mod.RetryHint) !StreamHandle {
        const rid = log.genRequestId();
        self.last_request_id = rid;
        model_error.noteSend(body);
        log.infoId(
            "openai",
            rid,
            "POST {s} model={s} body_bytes={d} cache_mode={s} reasoning_effort={s}",
            .{ self.effectiveUrl(), self.model, body.len, cache.modeFor(.openai).label(), if (self.reasoning_effort) |effort| effort.name() else "default" },
        );
        const uri = std.Uri.parse(self.effectiveUrl()) catch return error.InvalidUrl;

        const req_ptr = try self.allocator.create(http.Client.Request);
        errdefer self.allocator.destroy(req_ptr); // 唯一 destroy:所有错误路径靠它(不手动 destroy,否则 double-free)
        var connection_lease = try connection_gate.acquire(abort);
        defer connection_lease.release();
        // Read with the connection slot held, right before the request opens
        // (see client_mod.Client.doRequest).
        const auth = self.credential.header(self.allocator, self.auth_scheme) catch |err| {
            log.errId("openai", rid, "auth header materialization failed: {s}", .{@errorName(err)});
            return credential_mod.requestError(err);
        };
        defer secureFree(self.allocator, auth.value);
        // What the route's endpoint requires besides (`request_profile.zig`):
        // fixed headers, and the ChatGPT workspace the token is for, read
        // from the very token this request carries so a refresh can never
        // pair one account's token with another's id; on a route in
        // OpenRouter's dialect, its app attribution.
        var headers_buffer: [REQUEST_HEADERS_CAPACITY]http.Header = undefined;
        var account_scratch: [8 * 1024]u8 = undefined;
        var account_fba = std.heap.FixedBufferAllocator.init(&account_scratch);
        const extra_headers = self.requestHeaders(&headers_buffer, auth, account_fba.allocator(), rid);
        self.observe_io.bind(&self.http_client);
        const manager = try http_connection.managerClient(&self.http_client, uri, auth.value);
        errdefer http_connection.releaseManagerClient(manager);
        var proxy_diag: http_proxy.Diagnostic = .{};
        const proxied = if (manager == null) http_proxy.openClient(&self.http_client, uri, &proxy_diag) catch |err| {
            return client_mod.requestProxyFailure("openai", rid, err, proxy_diag.variable);
        } else null;
        errdefer http_proxy.releaseClient(proxied);
        const transport = manager orelse if (proxied) |p| &p.client else &self.http_client;
        req_ptr.* = http_connection.openTransportRequestWithTimeout(transport, .POST, uri, .{
            // 保持禁用陈旧池连接；跨 provider 的 process-wide connection_gate 限制并发握手。
            .keep_alive = false,
            // The key rides in a header; a 3xx is reported, not followed.
            .redirect_behavior = no_redirects,
            // The body is read raw (`response.reader`), so ask for it
            // uncompressed: std's default offers gzip, and a server that
            // takes the offer (DeepSeek, #467) sends bytes the SSE parser
            // cannot read.
            .headers = .{ .accept_encoding = .omit },
            .extra_headers = extra_headers,
        }, abort, client_mod.effectiveConnectTimeoutMs(self.stream_idle_timeout_ms, self.connect_timeout_ms), proxied != null) catch |raw_err| {
            if (raw_err == error.Aborted or client_mod.cancelled(abort)) {
                log.warnId("openai", rid, "request setup cancelled ({s}) → Aborted", .{@errorName(raw_err)});
                return error.Aborted;
            }
            // req_ptr.* 未初始化, errdefer destroy 即可
            return client_mod.requestSetupFailureVia("openai", rid, proxied, raw_err);
        };
        // Ask the server to keep the connection open; `keep_alive = false`
        // still closes it once the answer is read (#573).
        http_connection.keepServerOpen(req_ptr);
        const active_registry = self.activeAbortRegistry();
        var registered = false;
        errdefer {
            if (registered) active_registry.unregister(req_ptr);
            req_ptr.deinit();
        }
        // 总是登记:abort 路由(有 signal 时)+ 空闲监视(见 client.zig DEFAULT_STREAM_IDLE_TIMEOUT_MS)。
        try active_registry.registerMonitored(
            self.allocator,
            abort,
            req_ptr,
            shutdownRequest,
            self.stream_idle_timeout_ms,
        );
        registered = true;
        req_ptr.transfer_encoding = .{ .content_length = body.len };
        http_connection.sendBodyComplete(req_ptr, body) catch |err| {
            // 取消优先于传输层错误分类:cancel 关闭了 socket,写才失败的。
            if (client_mod.cancelled(abort)) return error.Aborted;
            if (active_registry.stalled(req_ptr)) |stall| {
                client_mod.reportHeadStall("openai", rid, stall);
                return error.HeadTimeout;
            }
            return client_mod.requestTransportFailure("openai", rid, "sendBody", err);
        };
        const response = http_connection.receiveHead(req_ptr, &.{}) catch |err| {
            // 等响应头时被取消:cancel 关闭了 socket,不是网络故障(issue #434)。
            if (client_mod.cancelled(abort)) {
                log.warnId("openai", rid, "receiveHead failed after cancel ({s}) → Aborted", .{@errorName(err)});
                return error.Aborted;
            }
            if (active_registry.stalled(req_ptr)) |stall| {
                client_mod.reportHeadStall("openai", rid, stall);
                return error.HeadTimeout;
            }
            return client_mod.requestTransportFailure("openai", rid, "receiveHead", err);
        };
        const status = ResponseStatus.capture(&response);
        self.last_http_status = status.code;
        self.server_request_id_len = copyMetaskRequestId(&self.server_request_id, response.head.bytes);
        client_mod.noteResponseHead(status.code, response.head, auth.value);
        connection_lease.release();
        if (!status.isOk()) {
            // Read from the head before the body read below reuses its bytes.
            retry_hint.delay_ms = client_mod.retryAfterFromHead(response.head);
            var location_buf: [http_status.REDIRECT_LOCATION_BYTES]u8 = undefined;
            if (http_status.copyRedirectLocation(&response, &location_buf)) |location| {
                client_mod.reportRedirect("openai", rid, status, location, auth.value);
                self.last_context_window_numbers = .{};
                return error.HttpError;
            }
            var err_body: [4096]u8 = undefined;
            const preview = client_mod.readErrorBody(req_ptr, response.head, &err_body);
            client_mod.reportHttpFailure("openai", rid, status, preview, err_body.len, auth.value);
            // The Messages client's classification (issue #434): 429 and 5xx are
            // retried, an overflow is ContextWindowExceeded with its numbers kept.
            const info = client_mod.errorBodyInfo(status.code, preview);
            self.last_context_window_numbers = info.context_window_numbers;
            if (self.declared_dialect.request_profile == .chatgpt_codex) if (noteCodexUsageRefusal(status.code, preview)) {
                // A used-up plan or a plan without Codex: a retry seconds
                // later only spends attempts, so it ends the request here.
                return error.HttpError;
            };
            return client_mod.httpFailureError(status.code, info);
        }
        client_mod.noteRequestAccepted();
        self.last_context_window_numbers = .{};
        // 响应头已接受 → 正文阶段上限(见 client.zig bodyIdleLimitMs);字节级续命由 LivenessReader 负责。
        active_registry.setIdleLimit(req_ptr, client_mod.bodyIdleLimitMs(self.stream_body_idle_timeout_ms, self.stream_idle_timeout_ms, generation_tokens), .sse);
        const content_kind = html_portal.classifyContentType(response.head.content_type, .sse_or_json);

        const heap = try self.allocator.create(OpenAIStream);
        heap.* = .{
            .allocator = self.allocator,
            .image_placeholder_ids = image_placeholder_ids,
            .model = self.model,
            .dialect = dialect,
            .content_chunks = content_chunks,
            .protocol = self.protocol,
            .request = req_ptr,
            .manager_client = manager,
            .proxied_client = proxied,
            .response = response,
            .content_kind = content_kind,
            .abort = abort,
            .abort_registry = active_registry,
            .id = rid,
            .credential = client_mod.credentialPrint(auth.value),
            .http_status = status.code,
            .retry_attempt = retry_attempt,
            .server_request_id = self.server_request_id,
            .server_request_id_len = self.server_request_id_len,
        };
        return heap.handle();
    }
};

fn secureFree(allocator: std.mem.Allocator, buf: []u8) void {
    @memset(buf, 0);
    allocator.free(buf);
}

fn copyMetaskRequestId(dst: *[256]u8, raw_head: []const u8) usize {
    var lines = std.mem.splitSequence(u8, raw_head, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "x-metask-request-id")) continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        const n = @min(value.len, dst.len);
        @memcpy(dst[0..n], value[0..n]);
        return n;
    }
    return 0;
}

/// The shared HTTP failure reading (`client_mod.errorBodyInfo`) is what the
/// transport replays on: a 401 whose `code` is token_expired.
fn tokenExpired(body: []const u8) bool {
    return client_mod.errorBodyInfo(401, body).token_expired;
}

test "OpenAI transport captures Metask request id and recognizes only token_expired" {
    var out: [256]u8 = undefined;
    const n = copyMetaskRequestId(&out, "x-METASK-request-id:req-openai\r\n");
    try std.testing.expectEqualStrings("req-openai", out[0..n]);
    try std.testing.expect(tokenExpired("{\"error\":{\"code\": \"token_expired\"}}"));
    try std.testing.expect(!tokenExpired("{\"error\":{\"code\": \"invalid_token\"}}"));
    try std.testing.expect(!tokenExpired("{\"error\":{\"code\": \"invalid_token\",\"message\":\"token_expired\"}}"));
    try std.testing.expectEqual(error.TokenExpired, client_mod.httpFailureError(401, client_mod.errorBodyInfo(401, "{\"error\":{\"code\": \"token_expired\"}}")));
}

/// OpenAI 流式响应:持 Response + transfer buffer + 逐行 SSE 解析状态。包成中立 StreamHandle。
/// 合成 tool_call id 的进程级单调序号(后端漏发 id 时兜底;u64 不 wrap)。
var g_synth_id_serial = std.atomic.Value(u64).init(1);

const OpenAIStream = struct {
    allocator: std.mem.Allocator,
    model: []const u8,
    dialect: dialect_mod.Dialect,
    /// wire 协议(chat/completions 或 Responses):parseChunk 据此分派解析路径。
    protocol: types.OpenAIProtocol = .chat_completions,
    request: *http.Client.Request,
    manager_client: ?*http.Client = null,
    proxied_client: ?*http_proxy.ProxiedClient = null,
    response: http.Client.Response,
    transfer_buf: [8192]u8 = undefined,
    /// 单行 SSE 超出 transfer_buf(8KB)时的溢出累积缓冲(stream.zig 的 takeSseLine 慢路径,
    /// 16MB 硬上限)。Responses 终止事件(output_text.done / completed /
    /// function_call_arguments.done)携带整段累积 payload——超 8KB 的行是常态而非异常。
    /// 复用同一 ArrayList,每次清空再用;deinit 时释放。
    line_overflow: std.ArrayList(u8) = .empty,
    events: api_stream.SseEventAssembler = .{},
    text_decoder: util_json.FragmentDecoder = .{},
    thinking_decoder: util_json.FragmentDecoder = .{},
    refusal_decoder: util_json.FragmentDecoder = .{},
    terminal_usage: ?UsageDelta = null,
    content_emitted: bool = false,
    reader: ?*std.Io.Reader = null,
    /// 字节级活性适配器(见 liveness_reader.zig):首次 next 时包在 body reader 外;heap 分配,地址稳定。
    liveness: liveness_reader.LivenessReader = undefined,
    liveness_buf: [8192]u8 = undefined,
    content_kind: html_portal.ContentKind = .standard,
    portal_replay: html_portal.ReplayReader = undefined,
    abort: ?*const AbortSignal = null,
    abort_registry: ?*provider_mod.RequestAbortRegistry = null,
    id: log.RequestId,
    /// What an error frame in this stream must not repeat.
    credential: ?model_error.SecretPrint,
    http_status: u16 = 0,
    retry_attempt: u32 = 0,
    server_request_id: [256]u8 = undefined,
    server_request_id_len: usize = 0,
    /// 序列化时走占位的图像 tool_result id(owned),随 StreamHandle 回传。
    image_placeholder_ids: []const []const u8 = &.{},
    done: bool = false,
    usage_reports: api_stream.UsageReportCursor = .{},
    /// chat 协议:这条路由的方言怎么读 list 型 `delta.content`(`ModelProfile.content_chunks`,
    /// 建流时从方言 profile 取,没有默认值)。`.none` 时 list 整个忽略,与引入前相同。
    content_chunks: dialect_mod.ContentChunks,
    /// chat 协议:list 型 `delta.content`(Mistral 的 ThinkChunk / TextChunk,issue #437)
    /// 一个 chunk 可产出多个内容事件——过渡块同时带收尾的思考和第一段正文。parseChatDelta
    /// 返回第一个,其余按到达顺序留在这里(owned),takeQueued 最先吐出;读下一行之前必已排空。
    content_q: std.ArrayList(StreamEvent) = .empty,
    content_pos: usize = 0,
    /// Responses 协议:终止事件(completed/incomplete)已处理完(有 usage 对象则已发),
    /// flush 队列排空后补发一个 .done(Responses 无 [DONE] 哨兵行)。
    pending_done: bool = false,
    last_stop: StopReason = .unknown,
    /// 流报告过"怎么停的":chat 的非 null `finish_reason`,或 Responses 的终止事件
    /// (completed/incomplete)。与 last_stop 分开——`.unknown` 也可能是"报了个本端不认识
    /// 的值"。没有它就结束的流(EOF 或只有 `[DONE]`)不是收尾:丢的可能正是
    /// `finish_reason:"length"`(issue #269)。
    stop_reported: bool = false,
    // 并行 tool_calls 增量累积(P0.1):OpenAI 流式把每个 tool_call 按 `index` 分槽分块发
    // (id/name 一次,arguments 跨 chunk 拼)。按 index 找槽累积,done 时把每个槽 flush 成一个
    // tool_use_start 事件排队,next() 逐个 drain → executeSlots 收到多 slot 真并发。
    tcs: std.ArrayList(ToolCallAcc) = .empty,
    tc_active: bool = false,
    flush_q: std.ArrayList(StreamEvent) = .empty, // done 时排队的 tool_use_start
    flush_pos: usize = 0,
    flushed: bool = false,
    /// Responses:已回传过的 reasoning item 去重键(owned)。同一 item 会同时出现在
    /// `response.output_item.done` 与终止事件的 `response.output` 里——两处都独立提取
    /// (服务端漏发任一个都不能丢推理状态),靠键去重保证只回传一次。
    /// 键 = item 的 `id`;无 id 时退化为 item 全文。
    reasoning_keys: std.ArrayList([]u8) = .empty,
    refusal_buf: std.ArrayList(u8) = .empty,
    saw_refusal: bool = false,
    reasoning_details: ?reasoning_capture.ReasoningDetails = null,
    context_window_numbers: error_class.ContextWindowNumbers = .{},

    fn handle(self: *OpenAIStream) StreamHandle {
        return .{ .ctx = @ptrCast(self), .image_placeholder_ids = self.image_placeholder_ids, .nextFn = &hNext, .deinitFn = &hDeinit, .stopReasonFn = &hStop, .requestIdFn = &hRid, .serverRequestIdFn = &hServerRid, .httpStatusFn = &hHttpStatus, .retryAttemptFn = &hRetryAttempt, .contextWindowNumbersFn = &hContextWindowNumbers, .toolCallStartedFn = &hToolCallStarted };
    }
    fn hContextWindowNumbers(ctx: *anyopaque) error_class.ContextWindowNumbers {
        return @as(*OpenAIStream, @ptrCast(@alignCast(ctx))).context_window_numbers;
    }
    /// A `tool_calls` delta (Chat) or a `function_call` item or arguments
    /// delta (Responses) has arrived, flushed or not (#461).
    fn hToolCallStarted(ctx: *anyopaque) bool {
        const s: *OpenAIStream = @ptrCast(@alignCast(ctx));
        return s.tc_active or s.tcs.items.len != 0;
    }
    fn hNext(ctx: *anyopaque) anyerror!?StreamEvent {
        return @as(*OpenAIStream, @ptrCast(@alignCast(ctx))).next();
    }
    fn hDeinit(ctx: *anyopaque) void {
        const s: *OpenAIStream = @ptrCast(@alignCast(ctx));
        const a = s.allocator;
        s.deinit();
        a.destroy(s);
    }
    fn hStop(ctx: *anyopaque) StopReason {
        return @as(*OpenAIStream, @ptrCast(@alignCast(ctx))).last_stop;
    }
    fn hRid(ctx: *anyopaque) log.RequestId {
        return @as(*OpenAIStream, @ptrCast(@alignCast(ctx))).id;
    }
    fn hServerRid(ctx: *anyopaque) []const u8 {
        const s: *OpenAIStream = @ptrCast(@alignCast(ctx));
        return s.server_request_id[0..s.server_request_id_len];
    }
    fn hHttpStatus(ctx: *anyopaque) u16 {
        return @as(*OpenAIStream, @ptrCast(@alignCast(ctx))).http_status;
    }
    fn hRetryAttempt(ctx: *anyopaque) u32 {
        return @as(*OpenAIStream, @ptrCast(@alignCast(ctx))).retry_attempt;
    }

    fn deinit(self: *OpenAIStream) void {
        self.releaseParseState();
        if (self.abort_registry) |registry| registry.unregister(self.request);
        self.request.deinit();
        self.allocator.destroy(self.request);
        http_connection.releaseManagerClient(self.manager_client);
        http_proxy.releaseClient(self.proxied_client);
    }

    /// 释放解析侧状态(累积槽、未 drain 的 flush 事件、去重键、溢出行缓冲),不碰 HTTP
    /// request。deinit 的前半段;单测用固定 reader 直驱 next() 时只走这一半。
    fn releaseParseState(self: *OpenAIStream) void {
        self.allocator.free(self.image_placeholder_ids);
        for (self.tcs.items) |*tc| tc.deinit(self.allocator);
        self.tcs.deinit(self.allocator);
        // 异常拆解时未 drain 的 flush 事件仍持 owned id/name/input_json → 释放,防泄漏。
        for (self.flush_q.items[self.flush_pos..]) |ev| switch (ev) {
            .tool_use_start => |tu| {
                self.allocator.free(tu.id);
                self.allocator.free(tu.name);
                self.allocator.free(tu.input_json);
            },
            .text, .thinking, .reasoning_item => |bytes| self.allocator.free(bytes),
            else => {},
        };
        self.flush_q.deinit(self.allocator);
        // 未 drain 的 list 型 content 事件持 owned 文本。
        for (self.content_q.items[self.content_pos..]) |ev| switch (ev) {
            .text, .thinking => |bytes| self.allocator.free(bytes),
            else => {},
        };
        self.content_q.deinit(self.allocator);
        for (self.reasoning_keys.items) |key| self.allocator.free(key);
        self.reasoning_keys.deinit(self.allocator);
        self.refusal_buf.deinit(self.allocator);
        if (self.reasoning_details) |*capture| capture.deinit();
        self.line_overflow.deinit(self.allocator);
        self.events.deinit(self.allocator);
    }

    /// 读一行(到 '\n',不含)。与另外两个 SSE 客户端共用 stream.zig 的 takeSseLine。
    /// 快路径:takeDelimiter 直接借 reader buffer 里的 slice(短行,无分配)。
    /// 慢路径:行超出 transfer_buf(8KB)→ takeDelimiter 报 StreamTooLong,改用
    ///   streamDelimiterLimit 把整行累积到 line_overflow,并在读取过程中执行 16MB 硬上限。
    /// 返回借用 slice(指向 reader buffer 或 self.line_overflow);null = EOF。
    /// 修复(review F1):Responses 终止事件带完整累积 payload,>8KB 的行曾确定性
    /// StreamTooLong → agent_loop 丢弃整轮流式结果并重试(双计费)。chat 与 responses
    /// 协议同走本函数,两条路径一并覆盖。
    fn takeLine(self: *OpenAIStream, r: *std.Io.Reader) !?[]const u8 {
        return api_stream.takeSseLine(self.allocator, r, &self.line_overflow);
    }

    /// 注册表对这条请求的 stall 判定(null = 没被监视线程 shutdown 过,读错误另有原因)。
    fn stalledVerdict(self: *OpenAIStream) ?provider_mod.RequestAbortRegistry.Stall {
        const registry = self.abort_registry orelse return null;
        return registry.stalled(self.request);
    }

    /// 一条非保活 SSE 行 = 模型在产出 → 续正文空闲时钟(ping/注释行不算,见 stream.zig)。
    fn touchProgress(self: *OpenAIStream) void {
        const registry = self.abort_registry orelse return;
        registry.touch(self.request);
    }

    /// 一条保活行(注释 / ping)= 端点在沉默中开口 → 注册表学习保活节奏(见 provider.zig)。
    fn touchKeepalive(self: *OpenAIStream) void {
        const registry = self.abort_registry orelse return;
        registry.touchKeepalive(self.request);
    }

    fn takeQueued(self: *OpenAIStream) ?StreamEvent {
        if (self.takeContent()) |ev| return ev;
        if (self.terminal_usage) |usage| {
            self.terminal_usage = null;
            return StreamEvent{ .usage = usage };
        }
        if (self.flush_pos < self.flush_q.items.len) {
            const ev = self.flush_q.items[self.flush_pos];
            self.flush_pos += 1;
            return ev;
        }
        if (self.pending_done) {
            self.pending_done = false;
            self.done = true;
            return StreamEvent{ .done = {} };
        }
        return null;
    }

    fn ensureReader(self: *OpenAIStream) anyerror!*std.Io.Reader {
        if (self.reader) |existing| return existing;
        const raw = http_connection.bodyReader(&self.response, &self.transfer_buf);
        // 字节级续命:每次 recv 到字节就 touch——tool_calls 参数增量 chunk 不再是"沉默"。
        // 传输层字节只记"最近字节"时间戳;进展按非保活行续(下方)。
        const base_reader = if (self.abort_registry) |registry| blk: {
            self.liveness = liveness_reader.LivenessReader.init(raw, registry, self.request, &self.liveness_buf, .transport_only);
            break :blk &self.liveness.interface;
        } else raw;
        const checked = html_portal.inspectClassified(&self.portal_replay, base_reader, self.content_kind, .sse_or_json) catch |err| {
            if (self.abort) |ab| if (ab.isAborted()) return error.Aborted;
            if (self.stalledVerdict()) |stall| {
                client_mod.reportBodyStall("openai", self.id, stall);
                return error.StreamStalled;
            }
            if (err == error.UnexpectedHtmlResponse) {
                client_mod.reportUnexpectedHtml("openai", self.id, self.http_status);
                return error.UnexpectedHtmlResponse;
            }
            log.warnId("openai", self.id, "portal inspect failed: {s} ({f})", .{ @errorName(err), client_mod.ReadFailure.of(self.request, &self.response.head) });
            return api_stream.midStreamReadError(err);
        };
        self.reader = checked;
        return checked;
    }

    fn checkHtmlPortal(self: *OpenAIStream) anyerror!void {
        if (self.content_kind == .standard) return;
        _ = try self.ensureReader();
    }

    /// 读下一个中立事件。逐行读 SSE,翻译 OpenAI chunk → StreamEvent。
    fn next(self: *OpenAIStream) anyerror!?StreamEvent {
        if (self.takeQueued()) |ev| return ev;
        if (self.done) return null;
        const r = try self.ensureReader();
        while (true) {
            if (self.abort) |ab| if (ab.isAborted()) return error.Aborted;
            // takeLine:快路径 takeDelimiter(借 buffer),>8KB 行走 line_overflow 慢路径。
            const line_opt = self.takeLine(r) catch |err| {
                // 读取/上限失败可能把传输层留在一行中间;置终态,防调用方再 next()
                // 把行尾当新 SSE 帧解析(对齐 stream.zig next 的 fail-terminal 契约)。
                self.done = true;
                // 取消优先:cancel 关掉了 socket,读才失败的——是 Aborted,不是 API 错误。
                if (self.abort) |ab| if (ab.isAborted()) return error.Aborted;
                if (self.stalledVerdict()) |stall| {
                    client_mod.reportBodyStall("openai", self.id, stall);
                    return error.StreamStalled;
                }
                log.warnId("openai", self.id, "stream read failed: {s} ({f})", .{ @errorName(err), client_mod.ReadFailure.of(self.request, &self.response.head) });
                return api_stream.midStreamReadError(err);
            };
            const line = line_opt orelse {
                self.done = true;
                // 干净 EOF 而无 [DONE]:cancel 关掉的连接也可能这样醒来——是取消,不是收尾。
                if (self.abort) |ab| if (ab.isAborted()) return error.Aborted;
                // 连接若是被监视线程 shutdown 的,这是 stall 而非正常收尾。
                if (self.stalledVerdict()) |stall| {
                    client_mod.reportBodyStall("openai", self.id, stall);
                    return error.StreamStalled;
                }
                // 没报告过停止原因的 EOF:流在说完之前断了(chat 末块 / Responses 终止事件
                // 没到)。报告过则只缺 `[DONE]` 帧尾(与可能跟在后面的 usage 块),回答完整。
                if (!self.stop_reported) return self.incomplete();
                return self.finishFlush();
            };
            // 进展记账:非保活行(含被 continue 掉的 usage/空 chunk)才续正文空闲时钟;
            // 保活行只交给注册表学习端点的保活节奏。
            switch (api_stream.classifyLine(line)) {
                .progress => self.touchProgress(),
                .keepalive => self.touchKeepalive(),
                .separator => {},
            }
            const data = (self.events.push(self.allocator, line) catch |err| {
                self.done = true;
                log.warnId("openai", self.id, "SSE event assembly failed: {s}", .{@errorName(err)});
                return err;
            }) orelse continue;
            if (std.mem.eql(u8, data, "[DONE]")) {
                self.done = true;
                if (!self.stop_reported) return self.incomplete();
                if (try self.finishFlush()) |ev| {
                    if (!self.tc_active) self.pending_done = true;
                    return ev;
                }
                return StreamEvent{ .done = {} };
            }
            if (try self.parseChunk(data)) |ev| return ev;
        }
    }

    fn parseChunk(self: *OpenAIStream, data: []const u8) !?StreamEvent {
        if (self.protocol == .responses) return self.parseResponsesChunk(data);
        std.debug.assert(self.content_q.items.len == 0);
        if (util_json.topLevelObjectField(data, "error")) |err_obj| {
            self.done = true;
            return self.reportStreamServerError(err_obj);
        }
        if (chatUsageObject(data)) |obj| {
            if (chatUsageReport(obj)) |report| self.usage_reports.record(report);
        }
        return try self.parseChatDelta(data);
    }

    /// chat chunk 的内容侧:finish_reason、refusal、content、reasoning(方言)、tool_calls 增量。
    /// 返回至多一个内容事件(text/thinking),或 null(无可 emit 内容 / 增量累积中)。
    fn parseChatDelta(self: *OpenAIStream, data: []const u8) !?StreamEvent {
        const has_choices = util_json.topLevelField(data, "choices") != null;
        const delta_scope: ?[]const u8 = chatFirstChoiceDelta(data) orelse
            if (!has_choices)
                (util_json.topLevelObjectField(data, "delta") orelse data)
            else if (!self.content_emitted and self.tcs.items.len == 0)
                chatFirstChoiceMessage(data)
            else
                null;

        if (delta_scope) |delta_obj| {
            if (util_json.topLevelStringField(delta_obj, "refusal")) |raw_refusal| {
                if (raw_refusal.len > 0) {
                    self.saw_refusal = true;
                    try self.appendRefusal(raw_refusal);
                }
            }

            if (self.reasoning_details) |*capture| try capture.observe(delta_obj);

            // delta.reasoning_content → thinking(DeepSeek/Kimi/Qwen/GLM-5/OpenRouter)。
            // 先于 delta.content 入队:过渡 chunk 同时携带思考收尾与首段正文时保持"先思考后正文"的语义顺序,
            // 且不再提前 return 以免丢弃同 chunk 的 content 或 tool_calls。
            if (self.dialect.rawThinkingDeltaFn) |rawThinkingDelta| {
                if (rawThinkingDelta(self.dialect.ctx, delta_obj)) |raw| try self.queueFragment(.thinking, raw);
            } else if (try self.dialect.extractThinkingDelta(delta_obj, self.allocator)) |reasoning| {
                try self.queueDecoded(.thinking, reasoning);
            }

            // list 型 delta.content(Mistral,issue #437) 与 string 型 delta.content(限定在 delta_obj 顶层,
            // 防止外层网关 citations/metadata 的同名 `"content"` 字段遮蔽或注入噪声)。
            if (self.content_chunks != .none) {
                if (deltaContentList(data)) |list| try self.queueContentChunks(list);
            }
            try self.queueContent(.text, util_json.topLevelField(delta_obj, "content"));

            // delta.tool_calls 增量(P0.1 并行):按 `index` 分槽累积。与 thinking/content 共存于同一 chunk
            // 时照常累积进槽,待流尾 finishFlush 统一吐出 tool_use_start。
            if (findToolCallsArray(delta_obj)) |arr| {
                try self.settleHeld(.text);
                try self.settleHeld(.thinking);
                self.tc_active = true;
                var it = ElemIter{ .s = arr };
                var ordinal: u64 = 0;
                while (it.next()) |elem| : (ordinal += 1) {
                    const idx = if (util_json.topLevelField(elem, "index") != null) util_json.extractIntField(elem, "index") else ordinal;
                    const acc = self.accFor(idx) catch continue;
                    // id:整个 tool_call 只发一次;仅在本槽尚未填时写(防重复拼接)。
                    if (util_json.topLevelStringField(elem, "id") orelse util_json.extractStringField(elem, "id")) |id| {
                        if (id.len > 0 and acc.id.items.len == 0) acc.id.appendSlice(self.allocator, id) catch {};
                    }
                    const fn_obj = util_json.topLevelObjectField(elem, "function") orelse elem;
                    if (util_json.topLevelStringField(fn_obj, "name") orelse util_json.extractStringField(fn_obj, "name")) |name| {
                        acc.name.appendSlice(self.allocator, name) catch {};
                    }
                    // arguments 片段按**原始转义字节**拼接,flush 时一次解码(decode-once,见 buildFlush)。
                    if (util_json.topLevelStringField(fn_obj, "arguments") orelse util_json.extractRawStringField(fn_obj, "arguments")) |args| {
                        try acc.args.appendSlice(self.allocator, args);
                    }
                }
            }
        }

        // finish_reason → StopReason(放在 tool_calls 累积之后,保证单 chunk tool_calls+finish_reason 时 tc_active 已置位)。
        const finish_reason = chatFirstChoiceFinishReason(data) orelse
            if (!has_choices) util_json.extractStringField(data, "finish_reason") else null;
        if (finish_reason) |fr| {
            // 空串与 null 同义:部分兼容端在中间块里发 `"finish_reason":""`,它不是停止报告。
            if (fr.len > 0 and !std.mem.eql(u8, fr, "null")) {
                if (interruptedAnswer(fr)) |failure| {
                    self.done = true;
                    return client_mod.reportServerError("openai", self.id, failure, self.credential);
                }
                var mapped = mapFinish(fr);
                if (self.saw_refusal and mapped == .end_turn and !self.tc_active) mapped = .refusal;
                self.last_stop = mapped;
                self.stop_reported = true;
                if (mapped.isAbnormalTerminal()) {
                    model_error.noteAbnormalStop(
                        if (mapped == .context_window_exceeded) .context_window else .unknown,
                        if (mapped == .refusal) "refusal" else fr,
                        self.refusal_buf.items,
                    );
                }
            }
        }

        // 按到达顺序弹出本 chunk 入队的首个事件;其余由 takeQueued 在读下一行之前逐个吐出。
        return self.takeContent();
    }

    /// content_q 的出口:按到达顺序取下一个,取空后复位(owned 字节交给调用方)。
    fn takeContent(self: *OpenAIStream) ?StreamEvent {
        if (self.content_pos >= self.content_q.items.len) return null;
        const ev = self.content_q.items[self.content_pos];
        self.content_pos += 1;
        if (self.content_pos == self.content_q.items.len) {
            self.content_q.clearRetainingCapacity();
            self.content_pos = 0;
        }
        return ev;
    }

    /// list 型 `delta.content` 的 chunk 按序排进 content_q:`text` chunk 的 `text` 是正文;
    /// `thinking` chunk 的 `thinking` 是一列 chunk,其中 `text` 类的 `text` 是思考。其它
    /// chunk 类型(引用等)既不是正文也不是思考,跳过;空串不产事件。
    fn queueContentChunks(self: *OpenAIStream, list: []const u8) !void {
        var chunks = ElemIter{ .s = list };
        while (chunks.next()) |chunk| {
            const kind = util_json.topLevelField(chunk, "type") orelse continue;
            if (std.mem.eql(u8, kind, "\"text\"")) {
                try self.queueContent(.text, util_json.topLevelField(chunk, "text"));
            } else if (std.mem.eql(u8, kind, "\"thinking\"")) {
                const parts = util_json.topLevelField(chunk, "thinking") orelse continue;
                if (parts[0] != '[') continue;
                var it = ElemIter{ .s = parts };
                while (it.next()) |part| {
                    const part_kind = util_json.topLevelField(part, "type") orelse continue;
                    if (!std.mem.eql(u8, part_kind, "\"text\"")) continue;
                    try self.queueContent(.thinking, util_json.topLevelField(part, "text"));
                }
            }
        }
    }

    /// 一个 JSON string 原值(含两端引号)解码后排进 content_q。不是 string 或解码后为空 → 不排。
    fn queueContent(self: *OpenAIStream, comptime kind: Prose, raw_value: ?[]const u8) !void {
        const raw = raw_value orelse return;
        if (raw.len < 2 or raw[0] != '"') return;
        try self.queueFragment(kind, raw[1 .. raw.len - 1]);
    }

    const Prose = enum { text, thinking };

    fn decoderFor(self: *OpenAIStream, comptime kind: Prose) *util_json.FragmentDecoder {
        return switch (kind) {
            .text => &self.text_decoder,
            .thinking => &self.thinking_decoder,
        };
    }

    fn queueFragment(self: *OpenAIStream, comptime kind: Prose, raw: []const u8) !void {
        if (raw.len == 0) return;
        try self.settleHeld(switch (kind) {
            .text => .thinking,
            .thinking => .text,
        });
        try self.queueDecoded(kind, try self.decoderFor(kind).decode(raw, self.allocator));
    }

    fn settleHeld(self: *OpenAIStream, comptime kind: Prose) !void {
        if (try self.decoderFor(kind).finish(self.allocator)) |decoded| try self.queueDecoded(kind, decoded);
    }

    fn queueDecoded(self: *OpenAIStream, comptime kind: Prose, decoded: []u8) !void {
        errdefer self.allocator.free(decoded);
        if (decoded.len == 0) return self.allocator.free(decoded);
        try self.content_q.append(self.allocator, @unionInit(StreamEvent, @tagName(kind), decoded));
        self.content_emitted = true;
    }

    fn appendRefusal(self: *OpenAIStream, raw: []const u8) !void {
        const text = try self.refusal_decoder.decode(raw, self.allocator);
        defer self.allocator.free(text);
        try self.refusal_buf.appendSlice(self.allocator, text);
    }

    /// 解析一个 Responses API SSE data chunk(typed 事件:`"type":"response.xxx"`)。
    /// 返回可 emit 的中立事件,或 null(增量累积/被忽略的事件类型)。
    /// 未识别的事件类型一律忽略(向前兼容:服务端新增事件不破坏既有流)。
    fn parseResponsesChunk(self: *OpenAIStream, data: []const u8) !?StreamEvent {
        const ev_type = extractResponsesEventType(data) orelse return null;
        // 文本增量:{"type":"response.output_text.delta","delta":"..."}。
        // delta 是 JSON string 片段 → 解除一层转义(同 chat content 分支);空片段不发。
        if (std.mem.eql(u8, ev_type, "response.output_text.delta")) {
            if (util_json.topLevelStringField(data, "delta")) |raw_delta| try self.queueFragment(.text, raw_delta);
            return self.takeContent();
        }
        if (std.mem.eql(u8, ev_type, "response.output_text.done")) {
            try self.settleHeld(.text);
            return self.takeContent();
        }
        // 新 output item:function_call item 携带完整 call_id + name(arguments 后续增量发)。
        // 按 output_index 分槽累积(对齐 chat 的 tool_calls index 分槽)。
        if (std.mem.eql(u8, ev_type, "response.output_item.added")) {
            const item = findObjectField(data, "item") orelse return null;
            const item_type = util_json.extractStringField(item, "type") orelse return null;
            if (!std.mem.eql(u8, item_type, "function_call")) return null;
            self.tc_active = true;
            const acc = self.accFor(util_json.extractIntField(data, "output_index")) catch return null;
            // call_id/name 每 item 只发一次;仅在本槽尚未填时写(防重复拼接,同 chat ~id 守卫)。
            if (util_json.extractStringField(item, "call_id")) |id| {
                if (id.len > 0 and acc.id.items.len == 0) acc.id.appendSlice(self.allocator, id) catch {};
            }
            if (util_json.extractStringField(item, "name")) |name| {
                if (name.len > 0 and acc.name.items.len == 0) acc.name.appendSlice(self.allocator, name) catch {};
            }
            return null;
        }
        // 完整 output item。`store:false` 下服务端不保存响应,推理上下文只能由客户端
        // 逐字节回传(OpenAI "preserve reasoning without stored responses"),故这里把
        // reasoning item 原样捕获。function_call 的完整 arguments 走 *_arguments.done,
        // 本分支不重复处理。
        if (std.mem.eql(u8, ev_type, "response.output_item.done")) {
            const item = findObjectFieldRaw(data, "item") orelse return null;
            if (!itemTypeIs(item, "reasoning")) return null;
            return self.takeReasoningItem(item);
        }
        // arguments 增量:片段按**原始转义字节**按槽拼接,flush 时一次解码(同 chat
        // arguments 的 decode-once 契约,见 buildFlush;review F3 拆代理对场景)。
        if (std.mem.eql(u8, ev_type, "response.function_call_arguments.delta")) {
            if (util_json.extractRawStringField(data, "delta")) |args| {
                const acc = self.accFor(util_json.extractIntField(data, "output_index")) catch return null;
                try acc.args.appendSlice(self.allocator, args);
            }
            return null;
        }
        // arguments 终值:done 事件携带完整 arguments(authoritative)——整体覆盖已拼片段,
        // 漏发/重发 delta 都不会造成错拼。同样存原始转义字节,flush 时一次解码。
        if (std.mem.eql(u8, ev_type, "response.function_call_arguments.done")) {
            if (util_json.extractRawStringField(data, "arguments")) |args| {
                const acc = self.accFor(util_json.extractIntField(data, "output_index")) catch return null;
                acc.args.clearRetainingCapacity();
                try acc.args.appendSlice(self.allocator, args);
            }
            return null;
        }
        if (std.mem.eql(u8, ev_type, "response.refusal.delta")) {
            if (util_json.topLevelStringField(data, "delta")) |raw_delta| {
                self.saw_refusal = true;
                try self.appendRefusal(raw_delta);
            }
            return null;
        }
        if (std.mem.eql(u8, ev_type, "response.refusal.done")) {
            self.saw_refusal = true;
            if (self.refusal_buf.items.len == 0) {
                if (util_json.topLevelStringField(data, "refusal")) |raw_ref| {
                    const text = try util_json.unescapeString(raw_ref, self.allocator);
                    defer self.allocator.free(text);
                    if (text.len > 0) try self.refusal_buf.appendSlice(self.allocator, text);
                }
            }
            return null;
        }
        // 正常终止:usage + stop 归一 + flush tool_call 槽 + 排队 done(Responses 无 [DONE] 行)。
        if (std.mem.eql(u8, ev_type, "response.completed")) {
            if (!self.saw_refusal) try self.captureTerminalResponsesRefusal(data);
            if (self.saw_refusal and !self.tc_active) {
                self.last_stop = .refusal;
                model_error.noteAbnormalStop(.unknown, "refusal", self.refusal_buf.items);
            } else {
                self.last_stop = if (self.tc_active) .tool_use else .end_turn;
            }
            self.stop_reported = true;
            return self.finishResponsesTerminal(data);
        }
        // 截断或受限终止:按结构读 `response.incomplete_details.reason`,避免被回显的 tools schema
        // 里的 `"reason"` 属性名遮蔽。
        if (std.mem.eql(u8, ev_type, "response.incomplete")) {
            if (!self.saw_refusal) try self.captureTerminalResponsesRefusal(data);
            const reason = responsesIncompleteReason(data);
            if (reason) |r| {
                if (std.mem.eql(u8, r, "max_output_tokens")) {
                    self.last_stop = .max_tokens;
                } else if (std.mem.eql(u8, r, "content_filter")) {
                    self.last_stop = .content_filtered;
                    model_error.noteAbnormalStop(.unknown, r, self.refusal_buf.items);
                } else if (isContextWindowStopReason(r)) {
                    self.last_stop = .context_window_exceeded;
                    model_error.noteAbnormalStop(.context_window, r, "");
                } else if (std.mem.eql(u8, r, "pause_turn")) {
                    self.last_stop = .pause_turn;
                    model_error.noteAbnormalStop(.unknown, r, "");
                } else {
                    self.last_stop = .refusal;
                    model_error.noteAbnormalStop(.unknown, r, self.refusal_buf.items);
                }
            } else {
                self.last_stop = .unknown;
            }
            self.stop_reported = true;
            return self.finishResponsesTerminal(data);
        }
        if (std.mem.eql(u8, ev_type, "response.cancelled")) {
            self.last_stop = .cancelled;
            self.stop_reported = true;
            model_error.noteAbnormalStop(.unknown, "cancelled", "The response was cancelled by the provider.");
            return self.finishResponsesTerminal(data);
        }
        // 失败终止(response.failed)/流级 error 事件:服务端声明的失败 → ApiError(不是断连,
        // agent_loop 不兜底重发;见 stream.zig midStreamReadError 的名字约定);过载是
        // ServiceUnavailable,见 client.reportServerError;上下文超限识别并走
        // error.ContextWindowExceeded。
        if (std.mem.eql(u8, ev_type, "response.failed") or std.mem.eql(u8, ev_type, "error")) {
            const response = util_json.topLevelObjectField(data, "response") orelse data;
            const err_obj = util_json.topLevelObjectField(response, "error") orelse
                util_json.topLevelObjectField(data, "error") orelse data;
            self.done = true;
            return self.reportStreamServerError(err_obj);
        }
        return null; // 其它 typed 事件(created/in_progress/output_text.done 等):忽略
    }

    /// Responses 终止事件(completed/incomplete)公共尾:usage 归一 + flush + 排队 done。
    /// 事件顺序:usage(仅当 `response.usage` 是 object)→ reasoning_item → tool_use_start → done。
    fn finishResponsesTerminal(self: *OpenAIStream, data: []const u8) !?StreamEvent {
        try self.settleHeld(.text);
        // 先排 reasoning item、后排 tool_use_start:next() 按入队顺序 drain,消费者
        // 因此在拿到工具调用之前就收齐了本轮的推理状态。
        self.queueTerminalReasoningItems(data);
        self.buildFlush();
        self.flushed = true;
        self.pending_done = true;
        if (responsesUsageObject(data)) |usage_obj| self.usage_reports.record(responsesUsageReport(usage_obj));
        self.terminal_usage = self.usage_reports.finish();
        return self.takeQueued();
    }

    /// 终止事件的 `response.output` 全量数组:补上任何没经 `output_item.done` 到达的
    /// reasoning item。已回传过的按键跳过,故"两个事件都带同一 item"只产出一次,
    /// 且不依赖某个特定事件一定出现。
    fn queueTerminalReasoningItems(self: *OpenAIStream, data: []const u8) void {
        const response_obj = findObjectField(data, "response") orelse return;
        const output = findArrayField(response_obj, "output") orelse return;
        var it = ElemIter{ .s = output };
        while (it.next()) |elem| {
            if (!itemTypeIs(elem, "reasoning")) continue;
            const ev = self.takeReasoningItem(elem) orelse continue;
            self.flush_q.append(self.allocator, ev) catch self.allocator.free(ev.reasoning_item);
        }
    }

    /// 把一条完整的 reasoning item(含花括号)转成 owned 事件;已回传过则返 null。
    /// 分配失败退化为"本项不回传"(推理续传是尽力而为的优化,绝不因它中断流),
    /// 但**留痕**——静默降级回修复前的行为是不可接受的。
    fn takeReasoningItem(self: *OpenAIStream, item: []const u8) ?StreamEvent {
        // 去重键取 item 的 `id`。这里用首次匹配是安全的:reasoning item 的嵌套结构
        // 只有 `summary[]`,其元素带 `type`/`text` 而没有 `id`;真出现别的形态时
        // 首次匹配也只会退化成"键更长",不会把两条不同的 item 判成同一条。
        // 无 id 时退化为整条 item 全文做键。
        const key = util_json.extractStringField(item, "id") orelse item;
        for (self.reasoning_keys.items) |seen| {
            if (std.mem.eql(u8, seen, key)) return null;
        }
        const owned_item = self.allocator.dupe(u8, item) catch return self.noteReasoningDropped();
        const owned_key = self.allocator.dupe(u8, key) catch {
            self.allocator.free(owned_item);
            return self.noteReasoningDropped();
        };
        self.reasoning_keys.append(self.allocator, owned_key) catch {
            self.allocator.free(owned_item);
            self.allocator.free(owned_key);
            return self.noteReasoningDropped();
        };
        return StreamEvent{ .reasoning_item = owned_item };
    }

    fn noteReasoningDropped(self: *OpenAIStream) ?StreamEvent {
        log.warnId("openai", self.id, "reasoning item dropped (allocation failed); continuity for this turn is lost", .{});
        return null;
    }

    /// 按 index 找累积槽,没有则新建。返回稳定指针(ToolCallAcc 的三个 ArrayList 后备内存在堆,
    /// tcs 扩容搬移结构体不影响其后备指针)。
    fn accFor(self: *OpenAIStream, idx: u64) !*ToolCallAcc {
        for (self.tcs.items) |*tc| if (tc.index == idx) return tc;
        try self.tcs.append(self.allocator, .{ .index = idx });
        return &self.tcs.items[self.tcs.items.len - 1];
    }

    /// done 时:把每个累积槽 flush 成一个 tool_use_start 事件排队(仅 name 非空的);之后
    /// next() 逐个 drain。**所有权契约(对齐 Anthropic stream)**:id/name/input_json 是 owned
    /// slice,agent_loop 接管(不 dupe,随 tool_uses 释放),故 toOwnedSlice 转移所有权。
    fn buildFlush(self: *OpenAIStream) void {
        if (self.last_stop.isAbnormalTerminal()) return;
        const a = self.allocator;
        for (self.tcs.items) |*tc| {
            if (tc.name.items.len == 0) continue; // 无 name = 不完整,跳过
            var id = tc.id.toOwnedSlice(a) catch continue;
            if (id.len == 0) {
                // 后端漏发 id → 空串会当 dispatch_id 流进观察日志/审计,
                // trace.py 对空 id fail-closed 且同轮多工具全空必撞重复
                // (2026-08-17 复审发射侧 #1 的 OpenAI 变体)。合成进程级唯一 id。
                a.free(id);
                const serial = g_synth_id_serial.fetchAdd(1, .monotonic);
                id = std.fmt.allocPrint(a, "call_{s}_{d}", .{ self.id.asSlice(), serial }) catch continue;
            }
            const name = tc.name.toOwnedSlice(a) catch {
                a.free(id);
                continue;
            };
            // decode-once(review F3):槽里是原始转义片段的拼接(arguments 自身是装在
            // string 里的 JSON 文档,恰好一层外层转义)。此处一次性解码——更早逐片段解码
            // 会毁掉跨 chunk 拆开的 `\uXXXX` 代理对;不解码则任何 string 参数以非法
            // JSON 进工具层。
            const args = if (tc.args.items.len > 0) blk: {
                const decoded = util_json.unescapeString(tc.args.items, a) catch {
                    a.free(id);
                    a.free(name);
                    continue;
                };
                tc.args.clearAndFree(a);
                break :blk decoded;
            } else (a.dupe(u8, "{}") catch {
                a.free(id);
                a.free(name);
                continue;
            });
            self.flush_q.append(a, StreamEvent{ .tool_use_start = .{ .id = id, .name = name, .input_json = args } }) catch {
                a.free(id);
                a.free(name);
                a.free(args);
            };
        }
    }

    /// 流在报告停止原因之前结束:置终态、留现场、上抛。累积中的 tool_call 槽不 flush——
    /// 没收尾的参数可能残缺,调用方本来也要丢弃整段残片重发(deinit 释放这些槽)。
    /// 取消与 stall 优先:被 cancel / 监视线程关掉的连接,缓冲里剩下的 `[DONE]` 或随后
    /// 的 EOF 都只是它们的症状(issue #269 review)。
    fn incomplete(self: *OpenAIStream) error{ StreamIncomplete, Aborted, StreamStalled } {
        self.done = true;
        if (self.abort) |ab| if (ab.isAborted()) return error.Aborted;
        if (self.stalledVerdict()) |stall| {
            client_mod.reportBodyStall("openai", self.id, stall);
            return error.StreamStalled;
        }
        client_mod.reportStreamIncomplete("openai", self.id);
        return error.StreamIncomplete;
    }

    fn reportStreamServerError(self: *OpenAIStream, err_obj: []const u8) error{ ApiError, ServiceUnavailable, ContextWindowExceeded } {
        const reported = client_mod.reportServerError("openai", self.id, err_obj, self.credential);
        if (error_class.isContextWindowExceeded(err_obj)) {
            self.context_window_numbers = error_class.parseContextWindowNumbers(err_obj);
            return error.ContextWindowExceeded;
        }
        return reported;
    }

    fn finishFlush(self: *OpenAIStream) !?StreamEvent {
        if (!self.flushed) {
            try self.settleHeld(.thinking);
            try self.settleHeld(.text);
            if (self.saw_refusal and self.last_stop == .end_turn and !self.tc_active) {
                self.last_stop = .refusal;
                model_error.noteAbnormalStop(.unknown, "refusal", self.refusal_buf.items);
            }
            if (self.usage_reports.finish()) |u| {
                self.flush_q.append(self.allocator, StreamEvent{ .usage = u }) catch {};
            }
            try self.queueReasoningDetails();
            if (self.tc_active) self.buildFlush();
            self.flushed = true;
        }
        if (self.takeContent()) |ev| return ev;
        if (self.flush_pos < self.flush_q.items.len) {
            const ev = self.flush_q.items[self.flush_pos];
            self.flush_pos += 1;
            return ev;
        }
        return null;
    }

    fn queueReasoningDetails(self: *OpenAIStream) !void {
        if (self.last_stop.isAbnormalTerminal()) return;
        const capture = if (self.reasoning_details) |*details| details else return;
        const item = try capture.finish() orelse return;
        errdefer self.allocator.free(item);
        try self.flush_q.append(self.allocator, .{ .reasoning_item = item });
    }

    fn captureTerminalResponsesRefusal(self: *OpenAIStream, data: []const u8) !void {
        const response = util_json.topLevelObjectField(data, "response") orelse return;
        const output = util_json.topLevelField(response, "output") orelse return;
        if (output.len == 0 or output[0] != '[') return;
        var item_it = ElemIter{ .s = output[1 .. output.len - 1] };
        while (item_it.next()) |item| {
            const content = util_json.topLevelField(item, "content") orelse continue;
            if (content.len == 0 or content[0] != '[') continue;
            var part_it = ElemIter{ .s = content[1 .. content.len - 1] };
            while (part_it.next()) |part| {
                const ptype = util_json.topLevelStringField(part, "type") orelse continue;
                if (!std.mem.eql(u8, ptype, "refusal")) continue;
                self.saw_refusal = true;
                if (self.refusal_buf.items.len == 0) {
                    if (util_json.topLevelStringField(part, "refusal")) |raw_ref| {
                        const text = try util_json.unescapeString(raw_ref, self.allocator);
                        defer self.allocator.free(text);
                        if (text.len > 0) try self.refusal_buf.appendSlice(self.allocator, text);
                    }
                }
            }
        }
    }
};

fn shutdownRequest(raw: *anyopaque) void {
    const request: *http.Client.Request = @ptrCast(@alignCast(raw));
    provider_mod.abortHttpRequest(request);
}

/// 单个并行 tool_call 的按-index 累积槽。
const ToolCallAcc = struct {
    index: u64,
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    args: std.ArrayList(u8) = .empty,
    fn deinit(self: *ToolCallAcc, a: std.mem.Allocator) void {
        self.id.deinit(a);
        self.name.deinit(a);
        self.args.deinit(a);
    }
};

/// 一个 output item 的 `type` 是否等于 `want`。**按值过滤逐个 `"type"`**,而不是
/// `extractStringField` 的首次匹配:reasoning item 的 `summary[]` 元素自己也带
/// `type`("summary_text"),服务端一旦把 summary 排在前面,首次匹配就会静默把整条
/// 推理续传状态丢掉——本文件已经因为同一条假设翻过一次车(见 extractResponsesEventType
/// 的 review F4 注释)。JSON 字符串值里的引号必转义,故嵌套字符串内容撞不上这里的
/// `"type"` 键模式;要匹配的值集合(reasoning/function_call)也与 summary_text 不重叠。
fn itemTypeIs(item: []const u8, want: []const u8) bool {
    var rest: []const u8 = item;
    while (util_json.extractStringField(rest, "type")) |value| {
        if (std.mem.eql(u8, value, want)) return true;
        const value_end = (@intFromPtr(value.ptr) - @intFromPtr(rest.ptr)) + value.len;
        rest = rest[value_end..];
    }
    return false;
}

/// 定位 `"tool_calls":` 后的 array(见 findArrayField)。
fn findToolCallsArray(data: []const u8) ?[]const u8 {
    return findArrayField(data, "tool_calls");
}

/// 定位 `"<key>":` 后的 array,返回 `[` 与配对 `]` 之间的内容(深度感知,跳字符串)。
/// 分块未闭合(部分 chunk)时返回剩余部分。找不到返 null。
fn findArrayField(data: []const u8, key_name: []const u8) ?[]const u8 {
    var pattern_buf: [64]u8 = undefined;
    if (key_name.len + 3 > pattern_buf.len) return null;
    pattern_buf[0] = '"';
    @memcpy(pattern_buf[1..][0..key_name.len], key_name);
    pattern_buf[1 + key_name.len] = '"';
    pattern_buf[2 + key_name.len] = ':';
    const key = pattern_buf[0 .. key_name.len + 3];
    const start = std.mem.indexOf(u8, data, key) orelse return null;
    var i = start + key.len;
    while (i < data.len and data[i] != '[') : (i += 1) {}
    if (i >= data.len) return null;
    const arr_open = i;
    var depth: i32 = 0;
    var in_str = false;
    var esc = false;
    while (i < data.len) : (i += 1) {
        const c = data[i];
        if (in_str) {
            if (esc) esc = false else if (c == '\\') esc = true else if (c == '"') in_str = false;
            continue;
        }
        switch (c) {
            '"' => in_str = true,
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if (depth == 0) return data[arr_open + 1 .. i];
            },
            else => {},
        }
    }
    return data[arr_open + 1 ..]; // 未闭合:返回剩余
}

/// Responses 事件类型提取(review F4):取首个值以 "response." 开头(或恰为流级
/// "error")的 `"type"`。单纯取首个 `"type"` 依赖服务端把顶层 type 序列化在 item 之前
/// ——若 item 在前,会命中嵌套的 item.type("function_call" 等),整个事件被当未知类型
/// 丢弃。事件类型词表全部带 "response." 前缀、流级错误恰为 "error",而 item.type 和
/// 合法 JSON 的 string 内容(引号必转义)都不可能撞上这两种形态——按值过滤等价于
/// top-level 扫描,且对字段顺序不敏感。
fn extractResponsesEventType(data: []const u8) ?[]const u8 {
    var rest: []const u8 = data;
    while (util_json.extractStringField(rest, "type")) |v| {
        if (std.mem.startsWith(u8, v, "response.") or std.mem.eql(u8, v, "error")) return v;
        // 命中嵌套 type:跳过该值,从其后继续扫(每轮严格前进,必终止)。
        const value_end = (@intFromPtr(v.ptr) - @intFromPtr(rest.ptr)) + v.len;
        rest = rest[value_end..];
    }
    return null;
}

/// 定位 `"<key>":` 后的 object,返回 `{` 与配对 `}` 之间的内容(深度感知,跳字符串;
/// 与 findArrayField 同扫描风格,只是括号换成花括号)。分块未闭合时返回剩余部分。
/// 找不到 key 或值不是 object 返 null。
fn findObjectField(data: []const u8, key: []const u8) ?[]const u8 {
    const span = findObjectFieldSpan(data, key) orelse return null;
    return data[span.inner_start..span.inner_end];
}

/// 同 findObjectField,但返回**含两端花括号**的整块 object。reasoning item 必须
/// 逐字节原样回传给服务端,不能只拿内容再自行拼括号。
fn findObjectFieldRaw(data: []const u8, key: []const u8) ?[]const u8 {
    const span = findObjectFieldSpan(data, key) orelse return null;
    if (!span.closed) return null; // 未闭合的分块 object 不是可回传的完整 item
    return data[span.inner_start - 1 .. span.inner_end + 1];
}

const ObjectSpan = struct { inner_start: usize, inner_end: usize, closed: bool };

fn findObjectFieldSpan(data: []const u8, key: []const u8) ?ObjectSpan {
    var pattern_buf: [64]u8 = undefined;
    if (key.len + 3 > pattern_buf.len) return null;
    pattern_buf[0] = '"';
    @memcpy(pattern_buf[1..][0..key.len], key);
    pattern_buf[1 + key.len] = '"';
    pattern_buf[2 + key.len] = ':';
    const pattern = pattern_buf[0 .. key.len + 3];
    const start = std.mem.indexOf(u8, data, pattern) orelse return null;
    var i = start + pattern.len;
    while (i < data.len and data[i] != '{') : (i += 1) {}
    if (i >= data.len) return null;
    const obj_open = i;
    var depth: i32 = 0;
    var in_str = false;
    var esc = false;
    while (i < data.len) : (i += 1) {
        const c = data[i];
        if (in_str) {
            if (esc) esc = false else if (c == '\\') esc = true else if (c == '"') in_str = false;
            continue;
        }
        switch (c) {
            '"' => in_str = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return .{ .inner_start = obj_open + 1, .inner_end = i, .closed = true };
            },
            else => {},
        }
    }
    // 未闭合:返回剩余(与 findArrayField 同款分块容忍)。
    return .{ .inner_start = obj_open + 1, .inner_end = data.len, .closed = false };
}

/// chat chunk 里 `choices[0].delta.content` 是 list 时的原值(含方括号,借用 data);
/// 字符串、null、缺失或结构不全 → null。按结构逐层取顶层成员,不做子串匹配:
/// list 里的 chunk 自己也有 `"text"` 等键。
fn deltaContentList(data: []const u8) ?[]const u8 {
    const choices = util_json.topLevelField(data, "choices") orelse return null;
    if (choices[0] != '[') return null;
    var it = ElemIter{ .s = choices };
    const choice = it.next() orelse return null;
    const delta = util_json.topLevelObjectField(choice, "delta") orelse return null;
    const content = util_json.topLevelField(delta, "content") orelse return null;
    return if (content[0] == '[') content else null;
}

/// 迭代 JSON array slice 里的顶层 `{...}` 对象(深度感知,跳字符串)。
const ElemIter = struct {
    s: []const u8,
    i: usize = 0,
    fn next(self: *ElemIter) ?[]const u8 {
        while (self.i < self.s.len and self.s[self.i] != '{') : (self.i += 1) {}
        if (self.i >= self.s.len) return null;
        const obj_start = self.i;
        var depth: i32 = 0;
        var in_str = false;
        var esc = false;
        while (self.i < self.s.len) : (self.i += 1) {
            const c = self.s[self.i];
            if (in_str) {
                if (esc) esc = false else if (c == '\\') esc = true else if (c == '"') in_str = false;
                continue;
            }
            switch (c) {
                '"' => in_str = true,
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if (depth == 0) {
                        self.i += 1;
                        return self.s[obj_start..self.i];
                    }
                },
                else => {},
            }
        }
        const rest = self.s[obj_start..];
        self.i = self.s.len;
        return rest; // 未闭合元素(部分 chunk)
    }
};

fn chatFirstChoiceObject(data: []const u8) ?[]const u8 {
    const choices = util_json.topLevelField(data, "choices") orelse return null;
    if (choices.len == 0 or choices[0] != '[') return null;
    var it = ElemIter{ .s = choices[1..choices.len -| 1] };
    return it.next();
}

fn chatFirstChoiceDelta(data: []const u8) ?[]const u8 {
    const choice = chatFirstChoiceObject(data) orelse return null;
    return util_json.topLevelObjectField(choice, "delta");
}

fn chatFirstChoiceMessage(data: []const u8) ?[]const u8 {
    const choice = chatFirstChoiceObject(data) orelse return null;
    return util_json.topLevelObjectField(choice, "message");
}

fn chatFirstChoiceFinishReason(data: []const u8) ?[]const u8 {
    const choice = chatFirstChoiceObject(data) orelse return null;
    return util_json.topLevelStringField(choice, "finish_reason");
}

fn responsesIncompleteReason(data: []const u8) ?[]const u8 {
    if (util_json.topLevelObjectField(data, "response")) |response| {
        if (util_json.topLevelObjectField(response, "incomplete_details")) |details| {
            if (util_json.topLevelStringField(details, "reason")) |r| return r;
        }
    }
    if (util_json.topLevelObjectField(data, "incomplete_details")) |details| {
        if (util_json.topLevelStringField(details, "reason")) |r| return r;
    }
    return null;
}

fn isContextWindowStopReason(reason: []const u8) bool {
    return std.mem.eql(u8, reason, "model_length") or
        std.mem.eql(u8, reason, "context_window_exceeded") or
        std.mem.eql(u8, reason, "model_context_window_exceeded") or
        std.mem.eql(u8, reason, "max_input_tokens");
}

fn mapFinish(fr: []const u8) StopReason {
    if (std.mem.eql(u8, fr, "stop")) return .end_turn;
    if (std.mem.eql(u8, fr, "tool_calls") or std.mem.eql(u8, fr, "function_call")) return .tool_use;
    if (std.mem.eql(u8, fr, "length")) return .max_tokens;
    if (std.mem.eql(u8, fr, "content_filter") or std.mem.eql(u8, fr, "sensitive")) return .content_filtered;
    if (isContextWindowStopReason(fr)) return .context_window_exceeded;
    return StopReason.fromStr(fr);
}

fn interruptedAnswer(finish_reason: []const u8) ?[]const u8 {
    const failures = [_]struct { []const u8, []const u8 }{
        .{ "insufficient_system_resource", "{\"code\":\"insufficient_system_resource\",\"message\":\"The provider ran out of inference capacity and interrupted the answer.\"}" },
        .{ "aborted", "{\"code\":\"aborted\",\"message\":\"The provider interrupted the answer before it finished.\"}" },
        .{ "network_error", "{\"code\":\"network_error\",\"message\":\"The provider reported an inference failure and interrupted the answer.\"}" },
        .{ "error", "{\"code\":\"error\",\"message\":\"The provider failed while it was generating the answer.\"}" },
    };
    for (failures) |failure| if (std.mem.eql(u8, finish_reason, failure[0])) return failure[1];
    return null;
}

/// chat chunk 携带的 usage 对象(含两端花括号,借用 data);没有则 null。
/// 只认**值为 JSON object** 的 `usage` 成员,按位置优先级:
///   1. 顶层 `usage`——OpenAI include_usage 的规范位置(末尾 `{"choices":[],"usage":{...}}`,
///      部分兼容端挂在末个内容 chunk 上);
///   2. 否则 `choices[i].usage`——部分兼容端(如 Moonshot)把末块 usage 放进 choice。
///      旧实现的 substring 判定碰巧也接住了这种形态,保留以免回退。
/// `"usage":null`(include_usage 下每个普通 chunk 的常态)、缺失、非 object 值、只出现在
/// 字符串内容里(如 delta.content 恰为 "usage")都不算——issue #258。
fn chatUsageObject(data: []const u8) ?[]const u8 {
    if (util_json.topLevelObjectField(data, "usage")) |obj| return obj;
    const choices = util_json.topLevelField(data, "choices") orelse return null;
    if (choices[0] != '[') return null;
    var it = ElemIter{ .s = choices[1 .. choices.len - 1] };
    while (it.next()) |choice| {
        if (util_json.topLevelObjectField(choice, "usage")) |obj| return obj;
    }
    return null;
}

/// OpenAI chat usage 对象 → 中立 UsageReport(整条响应的累计值)。数值只从 usage 对象本身读,
/// 不扫整个 chunk。语义归一(Anthropic-exclusive):OpenAI 的 prompt_tokens **包含** cached_tokens
/// (prompt_tokens_details 下,经 cache.parseOpenAICacheUsage),中立 usage 约定
/// input_tokens 不含 cache。消费方(usage 锚点/成本累计)按 in+cache_r+cache_w 求和——
/// 不减会把缓存双计。`"prompt_tokens":` 含闭引号+冒号,不会命中 `prompt_tokens_details`。
/// Read a required non-negative integer from a usage object without collapsing
/// a missing or non-numeric value to zero. Optional cache counters keep their
/// historical absent-is-zero behavior; prompt/completion counters are the
/// contract's required pair, so an unreadable one makes the whole sample
/// unavailable and lets the caller preserve `metering:unknown`.
fn chatUsageReport(usage_obj: []const u8) ?api_stream.UsageReport {
    const prompt_tokens = usageIntField(usage_obj, "prompt_tokens") orelse return null;
    const completion_tokens = usageIntField(usage_obj, "completion_tokens") orelse return null;
    const cu = cache.parseOpenAICacheUsage(usage_obj);
    return .{
        .input_tokens = prompt_tokens -| cu.read_tokens,
        .output_tokens = completion_tokens,
        .cache_read_input_tokens = cu.read_tokens,
        .cache_creation_input_tokens = cu.creation_tokens, // OpenAI 无写区分 → 0
    };
}

/// `extractIntField` intentionally returns zero for missing/unreadable values,
/// which is useful for tolerant metadata but loses the accounting distinction
/// between an explicit zero and an unavailable counter. OpenAI chat usage needs
/// that distinction at its provider boundary.
fn usageIntField(usage_obj: []const u8, field: []const u8) ?u64 {
    const raw = util_json.topLevelField(usage_obj, field) orelse return null;
    return std.fmt.parseInt(u64, raw, 10) catch null;
}

/// Responses 终止事件的 `response.usage` 对象(含两端花括号,借用 data);缺失或非 object
/// (如 `"usage":null`)→ null。只在规范位置找:终止事件的 `response` 还回显 tools(参数
/// schema 可能恰有名为 input_tokens 的属性)、instructions 等,扫整个事件会读错数。
fn responsesUsageObject(data: []const u8) ?[]const u8 {
    const response = util_json.topLevelObjectField(data, "response") orelse return null;
    return util_json.topLevelObjectField(response, "usage");
}

/// Responses usage 对象 → 中立 UsageReport(归一同 chatUsageReport:input_tokens **包含**
/// input_tokens_details.cached_tokens,减掉防双计)。`"input_tokens":` 含闭引号+冒号,
/// 不会命中 `"input_tokens_details"`。
fn responsesUsageReport(usage_obj: []const u8) api_stream.UsageReport {
    const cached = util_json.extractIntField(usage_obj, "cached_tokens");
    return .{
        .input_tokens = util_json.extractIntField(usage_obj, "input_tokens") -| cached,
        .output_tokens = util_json.extractIntField(usage_obj, "output_tokens"),
        .cache_read_input_tokens = cached,
        .cache_creation_input_tokens = 0, // Responses 无写区分 → 0
    };
}

/// 中立 Conversation/tools → OpenAI chat/completions 请求 body。caller free。
/// 按 model 查 ModelProfile 决定 thinking wire 格式(GLM prompt 标签 / K3 extra_body / DeepSeek 顶层 / OpenAI effort)。
/// tool_choice 由 dialect.serializeToolChoice 翻译成 OpenAI wire(Anthropic 语义→OpenAI 语义)。
fn chatUnsentOverrides(allocator: std.mem.Allocator, dialect: dialect_mod.Dialect, model: []const u8, o: request_overrides.RequestOverrides) request_overrides.OverrideFields {
    const profile = dialect.profileFor(.openai, model);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);
    return .{
        .temperature = o.temperature != null and profile.fixed_sampling,
        .top_p = o.top_p != null and profile.fixed_sampling,
        .response_format = if (o.response_format) |format| !(dialect.serializeResponseFormat(profile, format, &scratch, allocator) catch true) else false,
        .prompt_cache_key = if (o.prompt_cache_key) |key| !(dialect.serializePromptCacheKey(profile, key, &scratch, allocator) catch true) else false,
        .parallel_tool_calls = if (o.parallel_tool_calls) |enabled| !(dialect.serializeParallelToolCalls(profile, enabled, &scratch, allocator) catch true) else false,
    };
}

pub fn serializeOpenAIRequest(allocator: std.mem.Allocator, model: []const u8, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, reasoning_effort: ?types.ReasoningEffort, tool_choice: ?json_mod.ToolChoice) ![]u8 {
    // Legacy 签名 wrapper:把散落的 reasoning_effort + tool_choice 包成 RequestOverrides
    // 转给 serializeOpenAIRequestWithOverrides。保留向后兼容(既有测试/调用方不动)。
    return serializeOpenAIRequestWithOverrides(allocator, model, messages, system, tools, .{
        .reasoning_effort = reasoning_effort,
        .tool_choice = tool_choice,
    });
}

/// 完整方言字段入口的序列化(阶段 3:接线 dead code)。
/// overrides 非 null 字段 = 显式覆盖;null 字段 = dialect 按 profile 静态推断(现状)。
/// 来源:计划 jolly-glacier(2026-08-11)。
pub fn serializeOpenAIRequestWithOverrides(allocator: std.mem.Allocator, model: []const u8, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, overrides: request_overrides.RequestOverrides) ![]u8 {
    return serializeOpenAIRequestWithOverridesAndDialect(
        allocator,
        model,
        messages,
        system,
        tools,
        overrides,
        dialect_mod.dialectFor(.openai, model),
    );
}

pub fn serializeOpenAIRequestWithOverridesAndDialect(
    allocator: std.mem.Allocator,
    model: []const u8,
    messages: []const types.ApiMessage,
    system: ?[]const u8,
    tools: ?[]const json_mod.ToolDefinition,
    overrides: request_overrides.RequestOverrides,
    dialect: dialect_mod.Dialect,
) ![]u8 {
    var scratch = json_mod.SerializationReport{};
    defer scratch.deinit(allocator);
    return serializeOpenAIRequestWithOverridesAndDialectReport(allocator, model, messages, system, tools, overrides, dialect, &scratch);
}

/// 同上,并把图像 tool_result 的实际序列化决定写入 `report`(见 request.SerializationReport)。
pub fn serializeOpenAIRequestWithOverridesAndDialectReport(
    allocator: std.mem.Allocator,
    model: []const u8,
    messages: []const types.ApiMessage,
    system: ?[]const u8,
    tools: ?[]const json_mod.ToolDefinition,
    overrides: request_overrides.RequestOverrides,
    dialect: dialect_mod.Dialect,
    report: *json_mod.SerializationReport,
) ![]u8 {
    const profile = dialect.profileFor(.openai, model);
    const visible_capabilities = dialect_mod.visibleCapabilities(tools);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"model\":");
    try util_json.serializeString(model, &out, allocator);
    // thinking 控制:委托给 dialect(按 model 选 wire 格式)。
    try dialect.serializeThinking(profile, overrides.reasoning_effort, &out, allocator);
    // 通用采样参数(不经 dialect,所有 OpenAI 协议都认);厂商固定采样参数的型号
    // (profile.fixed_sampling,Kimi K3 / K2.7-code)不发。
    if (overrides.temperature) |t| if (!profile.fixed_sampling) {
        try out.appendSlice(allocator, ",\"temperature\":");
        try util_json.serializeNumber(t, &out, allocator);
    };
    if (overrides.top_p) |p| if (!profile.fixed_sampling) {
        try out.appendSlice(allocator, ",\"top_p\":");
        try util_json.serializeNumber(p, &out, allocator);
    };
    // stream_options.include_usage=true:OpenAI 默认流式不发 usage,显式要求才在末尾发一个
    // {choices:[],usage:{...}} chunk。缓存命中(cached_tokens)就在这个 usage 里。
    try out.appendSlice(allocator, ",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[");
    var first = true;
    // system → 首条 {role:"system"}。The dialect receives an exact typed
    // projection of this request's tool surface before bytes are serialized.
    var sys_buf: std.ArrayList(u8) = .empty;
    defer sys_buf.deinit(allocator);
    if (system) |sys| try sys_buf.appendSlice(allocator, sys);
    try dialect.injectSystemMods(profile, overrides.reasoning_effort, &sys_buf, allocator);
    try dialect.activateCapabilities(
        profile,
        visible_capabilities,
        &sys_buf,
        allocator,
    );
    if (sys_buf.items.len != 0) {
        try out.appendSlice(allocator, "{\"role\":\"system\",\"content\":");
        try util_json.serializeString(sys_buf.items, &out, allocator);
        try out.append(allocator, '}');
        first = false;
    }
    var prefix: ?reasoning_item.RequestPrefix = if (profile.echoes_reasoning_details)
        try openAIRequestPrefix(allocator, sys_buf.items, tools)
    else
        null;
    for (messages) |m| {
        if (!first) try out.append(allocator, ',');
        first = false;
        const start = out.items.len;
        const gate: ?reasoning_item.Gate = if (prefix) |p|
            .{ .model = model, .prefix = if (profile.thinking_bound_to_prefix) p.digest() else null }
        else
            null;
        try serializeOpenAIMessage(allocator, &out, m, dialect, profile, gate, report);
        if (prefix) |*p| p.addMessage(out.items[start..]);
    }
    if (prefix) |p| report.request_prefix = p.digest();
    try out.append(allocator, ']');
    // tools → OpenAI function 形态
    if (tools) |tl| {
        if (tl.len > 0) {
            try out.appendSlice(allocator, ",\"tools\":[");
            for (tl, 0..) |t, i| {
                if (i > 0) try out.append(allocator, ',');
                try serializeOpenAITool(allocator, &out, t);
            }
            try out.append(allocator, ']');
        }
    }
    // tool_choice:委托给 dialect(按 model 翻译 + 能力降级 GLM-5)。
    const route_already_invoked = if (visible_capabilities.required_first) |route|
        route.satisfied or dialect_mod.hasSuccessfulRequiredFirst(messages, route)
    else
        false;
    const effective_tool_choice = dialect.routeToolChoice(
        profile,
        visible_capabilities,
        route_already_invoked,
        overrides.tool_choice,
    );
    if (effective_tool_choice) |tc| {
        _ = try dialect.serializeToolChoice(profile, tc, &out, allocator);
    }
    // response_format:阶段 3 接线(此前 dead code)。能力守门在 dialect 内(GLM-5 json_schema→json_object)。
    if (overrides.response_format) |rf| {
        _ = try dialect.serializeResponseFormat(profile, rf, &out, allocator);
    }
    // prompt_cache_key:阶段 3 接线。能力守门(supports_prompt_cache_key=false 的 dialect 返 false 不发)。
    if (overrides.prompt_cache_key) |key| {
        _ = try dialect.serializePromptCacheKey(profile, key, &out, allocator);
    }
    // parallel_tool_calls:阶段 3 接线。能力守门(supports_parallel_tool_calls=false 的 dialect 返 false 不发)。
    if (overrides.parallel_tool_calls) |b| {
        _ = try dialect.serializeParallelToolCalls(profile, b, &out, allocator);
    }
    if (overrides.output_limit) |limit| {
        try out.append(allocator, ',');
        try limit.appendMember(&out, allocator);
    }
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

fn openAIRequestPrefix(allocator: std.mem.Allocator, system: []const u8, tools: ?[]const json_mod.ToolDefinition) !reasoning_item.RequestPrefix {
    var serialized: std.ArrayList(u8) = .empty;
    defer serialized.deinit(allocator);
    for (tools orelse &.{}) |t| try serializeOpenAITool(allocator, &serialized, t);
    return .init(system, serialized.items);
}

fn appendReasoningDetails(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    content: []const types.ApiContent,
    gate: reasoning_item.Gate,
) !bool {
    var any = false;
    for (content) |c| {
        if (c != .reasoning_item) continue;
        const details = reasoning_item.openRouterDetails(c.reasoning_item, gate) orelse continue;
        try out.appendSlice(allocator, if (any) "," else ",\"reasoning_details\":[");
        any = true;
        try out.appendSlice(allocator, std.mem.trim(u8, details[1 .. details.len - 1], " \t\r\n"));
    }
    if (any) try out.append(allocator, ']');
    return any;
}

fn serializeOpenAIMessage(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    m: types.ApiMessage,
    dialect: dialect_mod.Dialect,
    profile: dialect_mod.ModelProfile,
    gate: ?reasoning_item.Gate,
    report: *json_mod.SerializationReport,
) !void {
    // 收集 text / tool_use / tool_result。OpenAI:assistant 的 tool_use → tool_calls;
    // tool_result → 独立 {role:"tool"} 消息。MVP:每个 tool_result 拆成单独 message。
    // 简化:先处理 tool_result(它要 role:"tool"),再处理 text+tool_use 的 user/assistant 消息。
    var has_tool_result = false;
    for (m.content) |c| if (c == .tool_result) {
        has_tool_result = true;
    };
    if (has_tool_result) {
        // tool_result 消息在 OpenAI wire 上先投影 {role:"tool"} 项。同消息内的 text 块
        // (agent_loop 追加进同一 user 消息的 PostToolUse additionalContext、验证检查点、
        // 需求台账提示等)不能内联进 tool 消息(官方 content 只收工具输出),在所有 tool
        // 消息之后以一条 user 消息补发——此前被静默丢弃,模型从未收到这些控制文本。
        // image 受 issue #10"绝不静默丢"铁律保护,防御性显式报错(正常路径永不产出此混合)。
        for (m.content) |c| if (c == .image) return error.ImageWithToolResultUnsupported;
        // OpenAI 要求每个 tool_result 是独立 {role:"tool"} message。并行工具一轮有多个
        // tool_result,**全部展开**成逗号分隔的多条 message(P0.1:旧版只发首个 → 并行回合
        // 下一次请求缺 tool_call_id 配对被 OpenAI 400)。调用方在本消息前已加分隔逗号。
        //
        // 图像 tool_result(Read 工具,dialect.extractImageResult 命中):chat/completions
        // 的 {role:"tool"} 消息 content 只接受文本,不接受 image part——官方推荐做法是
        // tool 消息回短文本、图像本体放进**紧随其后的 {role:"user"} 消息**(image_url
        // data URL part,与一等图像输入同一方言 wire)。每张图前置一个 text part 标注
        // 来源 tool_call_id,并行多图也能配对。非 vision 模型(方言返 false)tool 消息
        // 发短占位文本。两种情况都绝不把 MB 级 base64 原文当纯文本塞给模型。
        var image_parts: std.ArrayList(u8) = .empty;
        defer image_parts.deinit(allocator);
        var first_tr = true;
        for (m.content) |c| switch (c) {
            .tool_result => |tr| {
                if (!first_tr) try out.append(allocator, ',');
                first_tr = false;
                try out.appendSlice(allocator, "{\"role\":\"tool\",\"tool_call_id\":");
                try util_json.serializeString(tr.tool_use_id, out, allocator);
                try out.appendSlice(allocator, ",\"content\":");
                if (dialect_mod.extractImageResult(tr.content)) |img| {
                    report.image_results += 1;
                    // scratch 先渲染方言图像 part:方言返回值是 vision/占位的唯一分支决策点,
                    // 指向文本与图像本体不可能不一致。
                    const mark = image_parts.items.len;
                    if (mark > 0) try image_parts.append(allocator, ',');
                    try image_parts.appendSlice(allocator, "{\"type\":\"text\",\"text\":");
                    var label: std.ArrayList(u8) = .empty;
                    defer label.deinit(allocator);
                    try label.appendSlice(allocator, "Image result of tool call ");
                    try label.appendSlice(allocator, tr.tool_use_id);
                    try label.append(allocator, ':');
                    try util_json.serializeString(label.items, &image_parts, allocator);
                    try image_parts.appendSlice(allocator, "},");
                    if (try dialect.serializeImagePart(profile, img, &image_parts, allocator)) {
                        var pointer: std.ArrayList(u8) = .empty;
                        defer pointer.deinit(allocator);
                        try pointer.appendSlice(allocator, "[image (");
                        try pointer.appendSlice(allocator, img.media_type);
                        try pointer.appendSlice(allocator, ") attached in the following user message]");
                        try util_json.serializeString(pointer.items, out, allocator);
                    } else {
                        image_parts.shrinkRetainingCapacity(mark);
                        try report.notePlaceholder(allocator, tr.tool_use_id);
                        var placeholder: std.ArrayList(u8) = .empty;
                        defer placeholder.deinit(allocator);
                        try dialect_mod.appendImageOmittedPlaceholder(img.media_type, &placeholder, allocator);
                        try util_json.serializeString(placeholder.items, out, allocator);
                    }
                } else {
                    try util_json.serializeString(tr.content, out, allocator);
                }
                try out.append(allocator, '}');
            },
            else => {},
        };
        var trailing_text: std.ArrayList(u8) = .empty;
        defer trailing_text.deinit(allocator);
        for (m.content) |c| switch (c) {
            .text => |t| try trailing_text.appendSlice(allocator, t),
            else => {},
        };
        if (image_parts.items.len > 0) {
            try out.appendSlice(allocator, ",{\"role\":\"user\",\"content\":[");
            try out.appendSlice(allocator, image_parts.items);
            if (trailing_text.items.len > 0) {
                try out.appendSlice(allocator, ",{\"type\":\"text\",\"text\":");
                try util_json.serializeString(trailing_text.items, out, allocator);
                try out.append(allocator, '}');
            }
            try out.appendSlice(allocator, "]}");
        } else if (trailing_text.items.len > 0) {
            try out.appendSlice(allocator, ",{\"role\":\"user\",\"content\":");
            try util_json.serializeString(trailing_text.items, out, allocator);
            try out.append(allocator, '}');
        }
        return;
    }
    const role_str = switch (m.role) {
        .user => "user",
        .assistant => "assistant",
    };
    try out.appendSlice(allocator, "{\"role\":\"");
    try out.appendSlice(allocator, role_str);
    try out.appendSlice(allocator, "\"");
    var has_tool_use = false;
    var has_image = false;
    for (m.content) |c| switch (c) {
        .tool_use => has_tool_use = true,
        .image => has_image = true,
        else => {},
    };
    // 思考以 thinking chunk 回传(Mistral,issue #437):带非空思考的 assistant 消息,
    // content 换成 chunk 列表,thinking 与 text 保持原顺序。没有思考的消息、以及其余方言
    // 仍走下方原来的形态,字节不变。
    const echo_think_chunks = m.role == .assistant and
        profile.content_chunks == .read_and_echo and hasThinking(m.content);
    try out.appendSlice(allocator, ",\"content\":");
    if (has_image or echo_think_chunks) {
        // 一等图像内容(issue #10):content 切换为 parts 数组,text/image 按原始顺序
        // 交错输出。图像 wire 形态委托方言;方言返 false = 不支持 → 显式能力错误。
        // 纯文本消息仍走下方 string 形态——请求字节与图像特性引入前逐字节相同
        // (provider prefix cache 契约:不含图的会话字节不变)。
        try out.append(allocator, '[');
        var first_part = true;
        for (m.content) |c| switch (c) {
            .text => |t| {
                // chunk 回传时空正文不成 chunk;图像路径保持原字节(空 text part 照发)。
                if (echo_think_chunks and t.len == 0) continue;
                if (!first_part) try out.append(allocator, ',');
                first_part = false;
                try out.appendSlice(allocator, "{\"type\":\"text\",\"text\":");
                try util_json.serializeString(t, out, allocator);
                try out.append(allocator, '}');
            },
            .image => |img| {
                if (!first_part) try out.append(allocator, ',');
                first_part = false;
                const emitted = try dialect.serializeImagePart(profile, img, out, allocator);
                if (!emitted) return error.ImageInputUnsupported;
            },
            .thinking => |t| {
                if (!echo_think_chunks or t.len == 0) continue;
                if (!first_part) try out.append(allocator, ',');
                first_part = false;
                try out.appendSlice(allocator, "{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":");
                try util_json.serializeString(t, out, allocator);
                try out.appendSlice(allocator, "}]}");
            },
            else => {},
        };
        try out.append(allocator, ']');
    } else {
        // text content(既有路径:拼接为单 string)
        var text_buf: std.ArrayList(u8) = .empty;
        defer text_buf.deinit(allocator);
        for (m.content) |c| switch (c) {
            .text => |t| try text_buf.appendSlice(allocator, t),
            else => {},
        };
        try util_json.serializeString(text_buf.items, out, allocator);
    }
    // 思考回传:声明了回传的方言(DeepSeek/Kimi 在启用 thinking 且历史含 tool_calls 时强制要求
    // 每条 assistant tool-call 消息都携带 `reasoning_content` 键,哪怕思考为空串 `""`,缺键直接 400)
    // 把 assistant 消息的 thinking 块按序拼成 `reasoning_content`。无思考且无 tool_use 的普通
    // 历史文本消息仍省略该键,保持跨普通对话轮次的既有请求形态。
    const details_sent = if (gate) |g| m.role == .assistant and try appendReasoningDetails(allocator, out, m.content, g) else false;
    if (details_sent) report.signed_thinking_sent = true;
    if (m.role == .assistant and profile.echoes_reasoning_content and !echo_think_chunks and !details_sent) {
        var reasoning: std.ArrayList(u8) = .empty;
        defer reasoning.deinit(allocator);
        for (m.content) |c| switch (c) {
            .thinking => |t| try reasoning.appendSlice(allocator, t),
            else => {},
        };
        if (reasoning.items.len > 0 or has_tool_use) {
            try out.appendSlice(allocator, ",\"reasoning_content\":");
            try util_json.serializeString(reasoning.items, out, allocator);
        }
    }
    // assistant tool_use → tool_calls
    if (has_tool_use) {
        try out.appendSlice(allocator, ",\"tool_calls\":[");
        var ti: usize = 0;
        for (m.content) |c| switch (c) {
            .tool_use => |tu| {
                if (ti > 0) try out.append(allocator, ',');
                ti += 1;
                try out.appendSlice(allocator, "{\"id\":");
                try util_json.serializeString(tu.id, out, allocator);
                try out.appendSlice(allocator, ",\"type\":\"function\",\"function\":{\"name\":");
                try util_json.serializeString(tu.name, out, allocator);
                try out.appendSlice(allocator, ",\"arguments\":");
                try util_json.serializeString(tool_args_wire.sanitizeObject(tu.input), out, allocator);
                try out.appendSlice(allocator, "}}");
            },
            else => {},
        };
        try out.append(allocator, ']');
    }
    try out.append(allocator, '}');
}

/// 消息里有没有非空的思考块(空块不是推理,不回传)。
fn hasThinking(content: []const types.ApiContent) bool {
    for (content) |c| switch (c) {
        .thinking => |t| if (t.len > 0) return true,
        else => {},
    };
    return false;
}

fn serializeOpenAITool(allocator: std.mem.Allocator, out: *std.ArrayList(u8), t: json_mod.ToolDefinition) !void {
    try out.appendSlice(allocator, "{\"type\":\"function\",\"function\":{\"name\":");
    try util_json.serializeString(t.name, out, allocator);
    try out.appendSlice(allocator, ",\"description\":");
    try util_json.serializeString(t.description, out, allocator);
    // parameters = input_schema(中立 schema,OpenAI 直接吃 JSON schema)。
    try out.appendSlice(allocator, ",\"parameters\":");
    try @import("request.zig").serializeInputSchema(t.input_schema, out, allocator);
    try out.appendSlice(allocator, "}}");
}

/// The token of an `authorization: Bearer <token>` value; the value itself
/// for any other scheme.
fn bearerToken(header_value: []const u8) []const u8 {
    const prefix = "Bearer ";
    return if (std.mem.startsWith(u8, header_value, prefix)) header_value[prefix.len..] else header_value;
}

/// A Codex backend usage refusal (`codex_usage.zig`) in the words the failure
/// line shows, with the wait in the Run's failure detail. False for any other
/// failure, which keeps the generic classification.
fn noteCodexUsageRefusal(status: u16, body: []const u8) bool {
    var scratch: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&scratch);
    const refusal = codex_usage.parse(fba.allocator(), status, body) orelse return false;
    const now = @import("metacodes-base").util.time.nowUnix();
    const offset_minutes = if (@import("platform").timezone.boundedLocal(now)) |zone| zone.offset_minutes else 0;
    var detail_buffer: [256]u8 = undefined;
    const summary = codex_usage.summarize(refusal, now, offset_minutes, &detail_buffer);
    log.err("openai", "{s}: {s}", .{ summary.kind, summary.detail });
    last_error.recordNamed(summary.kind, summary.detail);
    if (codex_usage.waitMs(refusal, now)) |wait| model_error.noteRetryAfterInBody(wait);
    return true;
}

/// 中立 Conversation/tools → OpenAI **Responses API** 请求 body(/v1/responses)。caller free。
/// 与 chat/completions 的 wire 差异(本函数锁住的全部脏活):
///   - messages → `input` items:text-bearing user/assistant 是 {role,content};tool_use 是
///     顶层 {"type":"function_call",call_id,name,arguments};tool_result 是
///     {"type":"function_call_output",call_id,output}。thinking block 跳过(不回传)。
///   - system → 顶层 `instructions`(经 dialect.injectSystemMods + activateCapabilities,
///     同 chat 的 system 组装;非空才发)。
///   - thinking 控制:顶层 `reasoning:{effort}`,活跃档位按名字原样发(GPT-6 的 xhigh 与 max 是两档)——
///     不走 dialect.serializeThinking(那是 chat body 的字段形态)。
///   - tools 扁平:{"type":"function",name,description,parameters,strict:false}(无嵌套 function)。
///   - response_format → 顶层 `text:{format:{...}}`(chat 的 response_format 字段形态
///     Responses 不认);prompt_cache_key / parallel_tool_calls 与 chat 同名顶层字段。
///   - `store:false`(agent loop 自管上下文,不用服务端存储);`max_output_tokens` 只在
///     `overrides.output_limit` 非空时发;无 stream_options(Responses 流式默认带 usage)。
pub fn serializeOpenAIResponsesRequest(
    allocator: std.mem.Allocator,
    model: []const u8,
    messages: []const types.ApiMessage,
    system: ?[]const u8,
    tools: ?[]const json_mod.ToolDefinition,
    overrides: request_overrides.RequestOverrides,
    dialect: dialect_mod.Dialect,
) ![]u8 {
    var scratch = json_mod.SerializationReport{};
    defer scratch.deinit(allocator);
    return serializeOpenAIResponsesRequestReport(allocator, model, messages, system, tools, overrides, dialect, &scratch);
}

/// 同上,并把图像 tool_result 的实际序列化决定写入 `report`。
pub fn serializeOpenAIResponsesRequestReport(
    allocator: std.mem.Allocator,
    model: []const u8,
    messages: []const types.ApiMessage,
    system: ?[]const u8,
    tools: ?[]const json_mod.ToolDefinition,
    overrides: request_overrides.RequestOverrides,
    dialect: dialect_mod.Dialect,
    report: *json_mod.SerializationReport,
) ![]u8 {
    return serializeOpenAIResponsesRequestProfiled(allocator, model, messages, system, tools, overrides, dialect, null, report);
}

/// 同上,再按路由的请求档案(`request_profile.zig`)补上该端点要求的字段:
/// Codex 后端要 `include:["reasoning.encrypted_content"]`(`store:false` 下推理只能
/// 加密回传),且 `instructions` 必须出现(无 system 时发空串)。null = 不加任何东西。
pub fn serializeOpenAIResponsesRequestProfiled(
    allocator: std.mem.Allocator,
    model: []const u8,
    messages: []const types.ApiMessage,
    system: ?[]const u8,
    tools: ?[]const json_mod.ToolDefinition,
    overrides: request_overrides.RequestOverrides,
    dialect: dialect_mod.Dialect,
    request_profile: ?RequestProfile,
    report: *json_mod.SerializationReport,
) ![]u8 {
    const profile = dialect.profileFor(.openai, model);
    const visible_capabilities = dialect_mod.visibleCapabilities(tools);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"model\":");
    try util_json.serializeString(model, &out, allocator);
    // reasoning.effort: only an active level is sent, by its own name. GPT-6
    // accepts low..max with xhigh and max as distinct levels (developers.openai.com
    // models/gpt-6-astra, 2026-10); capping xhigh at high sent a weaker level
    // than the one chosen. Which levels a model takes is its offer's control
    // vocabulary, so the picker never offers one the model refuses.
    if (overrides.reasoning_effort) |e| if (e != .none and e != .minimal) {
        try out.appendSlice(allocator, ",\"reasoning\":{\"effort\":");
        try util_json.serializeString(e.name(), &out, allocator);
        try out.append(allocator, '}');
    };
    // 通用采样参数(同 chat)。
    if (overrides.temperature) |t| {
        try out.appendSlice(allocator, ",\"temperature\":");
        try util_json.serializeNumber(t, &out, allocator);
    }
    if (overrides.top_p) |p| {
        try out.appendSlice(allocator, ",\"top_p\":");
        try util_json.serializeNumber(p, &out, allocator);
    }
    try out.appendSlice(allocator, ",\"stream\":true,\"store\":false");
    if (request_profile) |route_profile| {
        const include = route_profile.responsesInclude();
        if (include.len > 0) {
            try out.appendSlice(allocator, ",\"include\":[");
            for (include, 0..) |entry, index| {
                if (index > 0) try out.append(allocator, ',');
                try util_json.serializeString(entry, &out, allocator);
            }
            try out.append(allocator, ']');
        }
    }
    // system → instructions。组装链与 chat 一致(dialect 注入 + 能力激活),非空才发
    // (请求档案要求时空串也发)。
    var sys_buf: std.ArrayList(u8) = .empty;
    defer sys_buf.deinit(allocator);
    if (system) |sys| try sys_buf.appendSlice(allocator, sys);
    try dialect.injectSystemMods(profile, overrides.reasoning_effort, &sys_buf, allocator);
    try dialect.activateCapabilities(
        profile,
        visible_capabilities,
        &sys_buf,
        allocator,
    );
    const instructions_required = if (request_profile) |route_profile| route_profile.requiresInstructions() else false;
    if (sys_buf.items.len != 0 or instructions_required) {
        try out.appendSlice(allocator, ",\"instructions\":");
        try util_json.serializeString(sys_buf.items, &out, allocator);
    }
    try out.appendSlice(allocator, ",\"input\":[");
    var first = true;
    for (messages) |m| {
        try serializeResponsesInputItems(allocator, &out, m, &first, profile, model, report);
    }
    try out.append(allocator, ']');
    // tools:Responses 扁平形态(name/description/parameters 顶层;strict:false 不强制 schema 严格模式)。
    if (tools) |tl| {
        if (tl.len > 0) {
            try out.appendSlice(allocator, ",\"tools\":[");
            for (tl, 0..) |t, i| {
                if (i > 0) try out.append(allocator, ',');
                try out.appendSlice(allocator, "{\"type\":\"function\",\"name\":");
                try util_json.serializeString(t.name, &out, allocator);
                try out.appendSlice(allocator, ",\"description\":");
                try util_json.serializeString(t.description, &out, allocator);
                try out.appendSlice(allocator, ",\"parameters\":");
                try @import("request.zig").serializeInputSchema(t.input_schema, &out, allocator);
                try out.appendSlice(allocator, ",\"strict\":false}");
            }
            try out.append(allocator, ']');
        }
    }
    try serializeResponsesToolChoice(overrides.tool_choice, &out, allocator);
    // response_format → Responses 顶层 text.format(review F2:此前三个 override 在
    // responses 路径静默 no-op——CLI 传了却不上 wire)。responses-local,不走
    // dialect.serializeResponseFormat(那是 chat 的 response_format 字段形态;
    // protocol=responses 是显式 OpenAI 原生配置,无三方兼容端点的能力守门问题)。
    // 字段用法镜像 chat 序列化:json_object 只发 type;json_schema 内联 schema + 必填
    // name(Responses 的 text.format 是平铺形态,name 在 format 层;缺 name 服务端 400,
    // R2-4 修),schema 缺失退化 json_object(同 chat 降级语义)。
    if (overrides.response_format) |rf| {
        if (rf.kind == .json_schema and rf.schema != null) {
            try out.appendSlice(allocator, ",\"text\":{\"format\":{\"type\":\"json_schema\",\"name\":\"response\",\"schema\":");
            try out.appendSlice(allocator, rf.schema.?);
            try out.appendSlice(allocator, "}}");
        } else if (rf.kind != .none) {
            try out.appendSlice(allocator, ",\"text\":{\"format\":{\"type\":\"json_object\"}}");
        }
    }
    // prompt_cache_key / parallel_tool_calls:与 chat 同名顶层字段(Responses 同样支持)。
    if (overrides.prompt_cache_key) |key| {
        try out.appendSlice(allocator, ",\"prompt_cache_key\":");
        try util_json.serializeString(key, &out, allocator);
    }
    if (overrides.parallel_tool_calls) |b| {
        try out.appendSlice(allocator, ",\"parallel_tool_calls\":");
        try out.appendSlice(allocator, if (b) "true" else "false");
    }
    if (overrides.output_limit) |limit| {
        try out.append(allocator, ',');
        try limit.appendMember(&out, allocator);
    }
    try out.append(allocator, '}');
    return out.toOwnedSlice(allocator);
}

/// 一条中立 ApiMessage → 0..N 个 Responses `input` items(逗号管理经 first 指针)。
/// text-bearing 消息 → {role,content}(拼接 .text block,跳 .thinking);每个 tool_use →
/// {"type":"function_call"};每个 tool_result → {"type":"function_call_output"}。
/// 含 image 的消息 → content 变 parts 数组(input_text/input_image 按原始顺序交错);
/// input_image 是 responses-local wire 形态(同 text.format 先例,不走 dialect——
/// protocol=responses 是显式 OpenAI 原生配置),能力守门仍查 profile.supports_image_input。
/// 图像 tool_result(Read 工具形态)→ vision 模型 output 发 input_image parts 数组
/// (官方 2025-09-26 起支持,call_id 原生配对);非 vision 模型 output 发短占位文本。
/// reasoning item(issue #23)→ 顶层 item **逐字节原样**回传,排在本条消息的其余
/// item 之前(服务端 `output` 就是 reasoning 在前)。
fn serializeResponsesInputItems(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    m: types.ApiMessage,
    first: *bool,
    profile: dialect_mod.ModelProfile,
    model: []const u8,
    report: *json_mod.SerializationReport,
) !void {
    // `store:false` 时服务端不保存推理状态,只能由客户端把带 encrypted_content 的
    // reasoning item 原样发回(OpenAI "preserve reasoning without stored responses")。
    // **不重新序列化**:重排字段或再转义一次都可能让服务端拒绝解密。
    // 模型门控:加密推理状态是模型作用域的,会话中途换模型后旧 item 不再有效,
    // 与其让整个请求被服务端拒掉,不如安静地不回传那几项(等价于修复前的行为)。
    for (m.content) |c| switch (c) {
        .reasoning_item => |item| {
            if (!std.mem.eql(u8, item.model, model)) continue;
            if (reasoning_item.wireOf(item.json) != .openai_responses) continue;
            if (!first.*) try out.append(allocator, ',');
            first.* = false;
            try out.appendSlice(allocator, item.json);
            report.encrypted_reasoning_sent = true;
        },
        else => {},
    };
    var has_image = false;
    var has_tool_result = false;
    var text_len: usize = 0;
    for (m.content) |c| switch (c) {
        .image => has_image = true,
        .tool_result => has_tool_result = true,
        .text => |t| text_len += t.len,
        else => {},
    };
    if (has_image) {
        // 与 chat/Gemini 的守卫对称:tool_result+image 混合消息在 Responses 上会被
        // 拆成两个 wire item(image 抢在 function_call_output 配对前),同样防御性显式
        // 报错而非静默重排(正常路径经 merge 守护永不产出此混合)。
        if (has_tool_result) return error.ImageWithToolResultUnsupported;
        if (!profile.supports_image_input) return error.ImageInputUnsupported;
        if (!first.*) try out.append(allocator, ',');
        first.* = false;
        try out.appendSlice(allocator, "{\"role\":\"");
        try out.appendSlice(allocator, switch (m.role) {
            .user => "user",
            .assistant => "assistant",
        });
        try out.appendSlice(allocator, "\",\"content\":[");
        var first_part = true;
        for (m.content) |c| switch (c) {
            .text => |t| {
                if (!first_part) try out.append(allocator, ',');
                first_part = false;
                try out.appendSlice(allocator, "{\"type\":\"input_text\",\"text\":");
                try util_json.serializeString(t, out, allocator);
                try out.append(allocator, '}');
            },
            .image => |img| {
                if (!first_part) try out.append(allocator, ',');
                first_part = false;
                // data-URL 核心与 chat 的 image_url 共享(dialects/openai.writeImageDataUrl,
                // 注入安全同源);仅外围 input_image 信封是 responses-local。
                try out.appendSlice(allocator, "{\"type\":\"input_image\",\"image_url\":\"");
                try @import("dialects/openai.zig").writeImageDataUrl(img, out, allocator);
                try out.appendSlice(allocator, "\"}");
            },
            else => {},
        };
        try out.appendSlice(allocator, "]}");
    } else if (text_len > 0) {
        var text_buf: std.ArrayList(u8) = .empty;
        defer text_buf.deinit(allocator);
        for (m.content) |c| switch (c) {
            .text => |t| try text_buf.appendSlice(allocator, t),
            else => {},
        };
        if (!first.*) try out.append(allocator, ',');
        first.* = false;
        try out.appendSlice(allocator, "{\"role\":\"");
        try out.appendSlice(allocator, switch (m.role) {
            .user => "user",
            .assistant => "assistant",
        });
        try out.appendSlice(allocator, "\",\"content\":");
        try util_json.serializeString(text_buf.items, out, allocator);
        try out.append(allocator, '}');
    }
    for (m.content) |c| switch (c) {
        .tool_use => |tu| {
            if (!first.*) try out.append(allocator, ',');
            first.* = false;
            try out.appendSlice(allocator, "{\"type\":\"function_call\",\"call_id\":");
            try util_json.serializeString(tu.id, out, allocator);
            try out.appendSlice(allocator, ",\"name\":");
            try util_json.serializeString(tu.name, out, allocator);
            // arguments 是装在 string 里的 JSON 文档(serializeString 加回一层转义)。
            try out.appendSlice(allocator, ",\"arguments\":");
            try util_json.serializeString(tool_args_wire.sanitizeObject(tu.input), out, allocator);
            try out.append(allocator, '}');
        },
        .tool_result => |tr| {
            if (!first.*) try out.append(allocator, ',');
            first.* = false;
            try out.appendSlice(allocator, "{\"type\":\"function_call_output\",\"call_id\":");
            try util_json.serializeString(tr.tool_use_id, out, allocator);
            try out.appendSlice(allocator, ",\"output\":");
            if (dialect_mod.extractImageResult(tr.content)) |img| {
                report.image_results += 1;
                if (profile.supports_image_input) {
                    // 官方形态(2025-09-26 起):output 接受 content parts **数组**(真数组,
                    // 非 JSON 字符串化数组);input_image 与一等图像输入同 responses-local
                    // wire,call_id 原生配对,无需追加消息。detail 不发(服务端默认 auto)。
                    try out.appendSlice(allocator, "[{\"type\":\"input_image\",\"image_url\":\"data:");
                    try util_json.serializeStringContents(img.media_type, out, allocator);
                    try out.appendSlice(allocator, ";base64,");
                    try util_json.serializeStringContents(img.data, out, allocator);
                    try out.appendSlice(allocator, "\"}]");
                } else {
                    // 非 vision:显式占位文本,绝不把 base64 原文当 output 字符串发。
                    try report.notePlaceholder(allocator, tr.tool_use_id);
                    var placeholder: std.ArrayList(u8) = .empty;
                    defer placeholder.deinit(allocator);
                    try dialect_mod.appendImageOmittedPlaceholder(img.media_type, &placeholder, allocator);
                    try util_json.serializeString(placeholder.items, out, allocator);
                }
            } else {
                try util_json.serializeString(tr.content, out, allocator);
            }
            try out.append(allocator, '}');
        },
        else => {},
    };
}

/// Responses API 的 tool_choice(responses-local,不走 dialect.serializeToolChoice——
/// 那是 chat 的嵌套 function 形态)。中立语义映射:auto→"auto",any/required→"required",
/// none→"none",tool+name→扁平 {"type":"function","name":..},tool 缺 name→"required"。
/// 未识别 type 不发(服务端用默认)。
fn serializeResponsesToolChoice(tc_opt: ?json_mod.ToolChoice, out: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
    const tc = tc_opt orelse return;
    if (std.mem.eql(u8, tc.type, "auto")) {
        try out.appendSlice(allocator, ",\"tool_choice\":\"auto\"");
    } else if (std.mem.eql(u8, tc.type, "none")) {
        try out.appendSlice(allocator, ",\"tool_choice\":\"none\"");
    } else if (std.mem.eql(u8, tc.type, "any") or std.mem.eql(u8, tc.type, "required")) {
        try out.appendSlice(allocator, ",\"tool_choice\":\"required\"");
    } else if (std.mem.eql(u8, tc.type, "tool")) {
        if (tc.name) |n| {
            try out.appendSlice(allocator, ",\"tool_choice\":{\"type\":\"function\",\"name\":");
            try util_json.serializeString(n, out, allocator);
            try out.append(allocator, '}');
        } else {
            try out.appendSlice(allocator, ",\"tool_choice\":\"required\"");
        }
    }
}

test "OpenAI 请求翻译:中立 Conversation → chat/completions body" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "hello" }} },
    };
    const body = try serializeOpenAIRequest(a, "gpt-4o", &msgs, "you are helpful", null, .high, null);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"gpt-4o\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"role\":\"system\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"role\":\"user\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stream\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\":\"high\"") != null);
}

test "serializeOpenAIRequest: GLM-5.2 effort=high 走顶层 reasoning_effort body(非 system 标签)" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const body = try serializeOpenAIRequest(a, "glm-5.2", &msgs, "sys", null, .high, null);
    defer a.free(body);
    // GLM-5.2:顶层 reasoning_effort body + thinking:{type:enabled};不再注入 system 标签。
    // 来源:docs.z.ai/guides/capabilities/thinking(2026-08 KnowForge 调研)。
    try std.testing.expect(std.mem.indexOf(u8, body, "<reasoning_effort>") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\":\"high\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"thinking\":{\"type\":\"enabled\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "clear_thinking") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "Model-specific capability activation") == null);
}

test "serializeOpenAIRequest: GLM Skill capability activation is typed and byte-stable" {
    const allocator = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const skill = json_mod.ToolDefinition{
        .name = "Skill",
        .description = "invoke a bound skill",
        .input_schema = .{},
        .model_activation = .{
            .mode = .required_first,
            .argument_name = "name",
            .argument_value = "verify-change",
        },
    };
    const first = try serializeOpenAIRequest(allocator, "glm-5.2", &msgs, "sys", &.{skill}, .high, null);
    defer allocator.free(first);
    const second = try serializeOpenAIRequest(allocator, "glm-5.2", &msgs, "sys", &.{skill}, .high, null);
    defer allocator.free(second);

    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(std.mem.indexOf(u8, first, "Model-specific capability activation") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "blocking requirement") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "`verify-change`") != null);
    // GLM's OpenAI-compatible profile is auto-only: exact-name guidance is
    // emitted, but an unsupported forced-function value is not.
    try std.testing.expect(std.mem.indexOf(u8, first, "\"tool_choice\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"name\":\"Skill\"") != null);
}

test "serializeOpenAIRequest: Kimi K3 effort=high 走顶层 reasoning_effort(不发 thinking body)" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const body = try serializeOpenAIRequest(a, "kimi-k3", &msgs, "sys", null, .high, null);
    defer a.free(body);
    // K3:顶层 reasoning_effort,不发 thinking:{} body(那是 K2.6)。
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\":\"high\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"thinking\":") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"keep\":\"all\"") == null);
}

test "serializeOpenAIRequest: Kimi K3 effort=null 默认 max" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const body = try serializeOpenAIRequest(a, "kimi-k3", &msgs, "sys", null, null, null);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\":\"max\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"thinking\":") == null);
}

test "serializeOpenAIRequest: Kimi K2.6 effort=high 走 extra_body thinking" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const body = try serializeOpenAIRequest(a, "kimi-k2", &msgs, "sys", null, .high, null);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"thinking\":{\"type\":\"enabled\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"keep\":\"all\"") != null);
    // K2.6 的 thinking 对象只有 type / keep(platform.kimi.ai/docs/api/chat,2026-11),
    // 也不发顶层 reasoning_effort(那是 K3 的)。
    try std.testing.expect(std.mem.indexOf(u8, body, "\"effort\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\":") == null);
}

test "serializeOpenAIRequest: DeepSeek effort=high 走顶层 reasoning_effort" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const body = try serializeOpenAIRequest(a, "deepseek-chat", &msgs, "sys", null, .high, null);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\":\"high\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"thinking\":{\"type\":\"enabled\"}") != null);
}

test "serializeOpenAIRequest: DeepSeek effort=xhigh → reasoning_effort=max(V4 修正)" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const body = try serializeOpenAIRequest(a, "deepseek-chat", &msgs, "sys", null, .xhigh, null);
    defer a.free(body);
    // V4 文档明确 xhigh → max(此前误为 high,2026-08 KnowForge 调研修正)
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\":\"max\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\":\"high\"") == null);
}

// ── M3:tool_choice 端到端字节断言(声明=接线=测试 DoD)───────────────────────────

test "M3 serializeOpenAIRequest: tool_choice=auto 发 \"auto\"" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const tc = json_mod.ToolChoice{ .type = "auto" };
    const body = try serializeOpenAIRequest(a, "gpt-4o", &msgs, "sys", null, null, tc);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_choice\":\"auto\"") != null);
}

test "M3 serializeOpenAIRequest: tool_choice=any → \"required\"(OpenAI 语义)" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const tc = json_mod.ToolChoice{ .type = "any" };
    const body = try serializeOpenAIRequest(a, "gpt-4o", &msgs, "sys", null, null, tc);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_choice\":\"required\"") != null);
}

test "M3 serializeOpenAIRequest: tool_choice=tool+name → function 指定" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const tc = json_mod.ToolChoice{ .type = "tool", .name = "web_search" };
    const body = try serializeOpenAIRequest(a, "gpt-4o", &msgs, "sys", null, null, tc);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_choice\":{\"type\":\"function\",\"function\":{\"name\":\"web_search\"}}") != null);
}

test "M3 serializeOpenAIRequest: tool_choice=none → \"none\"" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const tc = json_mod.ToolChoice{ .type = "none" };
    const body = try serializeOpenAIRequest(a, "gpt-4o", &msgs, "sys", null, null, tc);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_choice\":\"none\"") != null);
}

test "M3 serializeOpenAIRequest: tool_choice=tool 缺 name → 退到 required" {
    // tool 类型但 name=null,无法指定具体工具,退到 required(强制选一个)。
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const tc = json_mod.ToolChoice{ .type = "tool", .name = null };
    const body = try serializeOpenAIRequest(a, "gpt-4o", &msgs, "sys", null, null, tc);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_choice\":\"required\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"type\":\"function\"") == null);
}

test "M3 serializeOpenAIRequest: GLM-5 tool_choice=required 降级为 auto(能力守门)" {
    // 声明=接线=测试:GLM-5 profile.tool_choice_support==.auto_only,任何非 auto/none 都必须降级。
    // 不降级 → 服务端 400;dialect 必须守门。
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const tc = json_mod.ToolChoice{ .type = "required" };
    const body = try serializeOpenAIRequest(a, "glm-5.2", &msgs, "sys", null, null, tc);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_choice\":\"auto\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_choice\":\"required\"") == null);
}

test "M3 serializeOpenAIRequest: GLM-5 tool_choice=none 不降级(通用语义)" {
    // none=不调用工具,所有 OpenAI-compatible 服务端都认,不该降级成 auto(会变允许工具)。
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const tc = json_mod.ToolChoice{ .type = "none" };
    const body = try serializeOpenAIRequest(a, "glm-5.2", &msgs, "sys", null, null, tc);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_choice\":\"none\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_choice\":\"auto\"") == null);
}

test "M3 serializeOpenAIRequest: tool_choice=null 不发 tool_choice 字段" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "go" }} },
    };
    const body = try serializeOpenAIRequest(a, "gpt-4o", &msgs, "sys", null, null, null);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "tool_choice") == null);
}

// ── issue #10:一等图像输入(chat/completions + Responses)────────────────────────

test "chat: 含 image 的 user 消息 → content parts 数组(text/image_url 按序)" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{
            .{ .text = "describe" },
            .{ .image = .{ .media_type = "image/png", .data = "UE5HREFUQQ==" } },
        } },
    };
    const body = try serializeOpenAIRequest(a, "gpt-4o", &msgs, null, null, null, null);
    defer a.free(body);
    const arr = std.mem.indexOf(u8, body, "\"content\":[{\"type\":\"text\",\"text\":\"describe\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,UE5HREFUQQ==\"}}]");
    try std.testing.expect(arr != null);
}

test "chat: 纯文本消息 content 仍是 string(请求字节稳定,prompt cache 契约)" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "hi" }} },
    };
    const body = try serializeOpenAIRequest(a, "gpt-4o", &msgs, null, null, null, null);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":\"hi\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "image_url") == null);
}

test "chat: 不支持 vision 的模型带 image → 显式能力错误(不静默丢图)" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{
            .{ .image = .{ .media_type = "image/png", .data = "QUJD" } },
        } },
    };
    try std.testing.expectError(
        error.ImageInputUnsupported,
        serializeOpenAIRequest(a, "deepseek-chat", &msgs, null, null, null, null),
    );
}

const IMG_TOOL_RESULT_JSON = "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"UE5HREFUQQ==\"}";

test "chat: vision 模型的图像 tool_result → tool 消息短文本 + 紧随 user 消息 image_url" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .assistant, .content = &[_]types.ApiContent{
            .{ .tool_use = .{ .id = "call_1", .name = "Read", .input = "{}" } },
        } },
        .{ .role = .user, .content = &[_]types.ApiContent{
            .{ .tool_result = .{ .tool_use_id = "call_1", .content = IMG_TOOL_RESULT_JSON } },
        } },
    };
    const body = try serializeOpenAIRequest(a, "gpt-4o", &msgs, null, null, null, null);
    defer a.free(body);
    // tool 消息:短指向文本,不含 base64;图像本体在紧随其后的 user 消息(官方约定:
    // chat 的 tool 消息 content 不接受 image part)。字节级锁定完整序列。
    try std.testing.expect(std.mem.indexOf(u8, body, "{\"role\":\"tool\",\"tool_call_id\":\"call_1\",\"content\":\"[image (image/png) attached in the following user message]\"},{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Image result of tool call call_1:\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,UE5HREFUQQ==\"}}]}") != null);
    // 原始 JSON 绝不作为文本出现(仅 data URL 内出现一次 base64)。
    try std.testing.expect(std.mem.indexOf(u8, body, "{\\\"type\\\":\\\"image\\\"") == null);
}

test "chat: 非 vision 模型的图像 tool_result → 占位文本,无 base64 无追加消息" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{
            .{ .tool_result = .{ .tool_use_id = "call_1", .content = IMG_TOOL_RESULT_JSON } },
        } },
    };
    const body = try serializeOpenAIRequest(a, "deepseek-chat", &msgs, null, null, null, null);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "{\"role\":\"tool\",\"tool_call_id\":\"call_1\",\"content\":\"[image (image/png) was read successfully but omitted: this model does not support image input]\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "UE5HREFUQQ==") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "image_url") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"role\":\"user\"") == null);
}

test "chat: 并行 tool_result 文本+图像混合 → 文本字节不变,单条追加 user 消息配对 id" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{
            .{ .tool_result = .{ .tool_use_id = "call_a", .content = "file contents" } },
            .{ .tool_result = .{ .tool_use_id = "call_b", .content = IMG_TOOL_RESULT_JSON } },
        } },
    };
    const body = try serializeOpenAIRequest(a, "gpt-4o", &msgs, null, null, null, null);
    defer a.free(body);
    // 非图像 tool_result 字节与图像特性引入前逐字节相同(prompt cache 契约)。
    try std.testing.expect(std.mem.indexOf(u8, body, "{\"role\":\"tool\",\"tool_call_id\":\"call_a\",\"content\":\"file contents\"}") != null);
    // 图像统一收尾在**单条**追加 user 消息,text part 配对 tool_call_id。
    const trailer = std.mem.indexOf(u8, body, "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Image result of tool call call_b:\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,UE5HREFUQQ==\"}}]}").?;
    const tool_b = std.mem.indexOf(u8, body, "\"tool_call_id\":\"call_b\"").?;
    try std.testing.expect(tool_b < trailer);
}

test "responses: 含 image 的 user 消息 → input_text/input_image parts(按序)" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{
            .{ .text = "what is this" },
            .{ .image = .{ .media_type = "image/jpeg", .data = "SlBFRw==" } },
        } },
    };
    const body = try serializeOpenAIResponsesRequest(a, "gpt-5.2", &msgs, null, null, .{}, dialect_mod.dialectFor(.openai, "gpt-5.2"));
    defer a.free(body);
    const arr = std.mem.indexOf(u8, body, "\"content\":[{\"type\":\"input_text\",\"text\":\"what is this\"},{\"type\":\"input_image\",\"image_url\":\"data:image/jpeg;base64,SlBFRw==\"}]");
    try std.testing.expect(arr != null);
}

test "responses: 不支持 vision 的模型带 image → 显式能力错误" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{
            .{ .image = .{ .media_type = "image/png", .data = "QUJD" } },
        } },
    };
    try std.testing.expectError(
        error.ImageInputUnsupported,
        serializeOpenAIResponsesRequest(a, "qwen3-235b", &msgs, null, null, .{}, dialect_mod.dialectFor(.openai, "qwen3-235b")),
    );
}

test "chat: tool_result 消息混入 image → 显式错误(防 wire 投影静默丢图)" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{
            .{ .tool_result = .{ .tool_use_id = "t1", .content = "ok" } },
            .{ .image = .{ .media_type = "image/png", .data = "QUJD" } },
        } },
    };
    try std.testing.expectError(
        error.ImageWithToolResultUnsupported,
        serializeOpenAIRequest(a, "gpt-4o", &msgs, null, null, null, null),
    );
}

test "responses: vision 模型的图像 tool_result → output 为 input_image parts 数组" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{
            .{ .tool_result = .{ .tool_use_id = "call_1", .content = IMG_TOOL_RESULT_JSON } },
        } },
    };
    const body = try serializeOpenAIResponsesRequest(a, "gpt-5.2", &msgs, null, null, .{}, dialect_mod.dialectFor(.openai, "gpt-5.2"));
    defer a.free(body);
    // 官方形态:output 是真 JSON 数组(非字符串化数组),call_id 原生配对。字节级锁定。
    try std.testing.expect(std.mem.indexOf(u8, body, "{\"type\":\"function_call_output\",\"call_id\":\"call_1\",\"output\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,UE5HREFUQQ==\"}]}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "{\\\"type\\\":\\\"image\\\"") == null);
}

test "responses: 非 vision 模型的图像 tool_result → output 占位字符串,无 base64" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{
            .{ .tool_result = .{ .tool_use_id = "call_1", .content = IMG_TOOL_RESULT_JSON } },
        } },
    };
    const body = try serializeOpenAIResponsesRequest(a, "qwen3-235b", &msgs, null, null, .{}, dialect_mod.dialectFor(.openai, "qwen3-235b"));
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"output\":\"[image (image/png) was read successfully but omitted: this model does not support image input]\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "UE5HREFUQQ==") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "input_image") == null);
}

test "SerializationReport(OpenAI): chat 走 fail-closed 方言计占位;Responses 按 profile 计" {
    const a = std.testing.allocator;
    const tool_use = [_]types.ApiContent{.{ .tool_use = .{ .id = "call_img", .name = "Read", .input = "{}" } }};
    const tool_result = [_]types.ApiContent{.{ .tool_result = .{ .tool_use_id = "call_img", .content = "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"QUJD\"}" } }};
    const msgs = [_]types.ApiMessage{ .{ .role = .assistant, .content = &tool_use }, .{ .role = .user, .content = &tool_result } };
    // chat/completions + 默认 fail-closed 方言(gpt-4o 的 profile 支持 vision,方言仍拒绝)。
    var chat_closed = json_mod.SerializationReport{};
    defer chat_closed.deinit(a);
    const body_closed = try serializeOpenAIRequestWithOverridesAndDialectReport(a, "gpt-4o", &msgs, null, null, .{}, .{ .ctx = undefined }, &chat_closed);
    defer a.free(body_closed);
    try std.testing.expectEqual(@as(usize, 1), chat_closed.image_results);
    try std.testing.expectEqual(@as(usize, 1), chat_closed.image_placeholders);
    try std.testing.expect(!chat_closed.imagesNative());
    // chat/completions + 内建方言:原生 image_url,不计占位。
    var chat_native = json_mod.SerializationReport{};
    defer chat_native.deinit(a);
    const body_native = try serializeOpenAIRequestWithOverridesAndDialectReport(a, "gpt-4o", &msgs, null, null, .{}, dialect_mod.Resolver.builtin().resolve(.openai, null, "gpt-4o"), &chat_native);
    defer a.free(body_native);
    try std.testing.expect(chat_native.imagesNative());
    // Responses:非 vision 模型计占位,vision 模型不计。
    var resp_closed = json_mod.SerializationReport{};
    defer resp_closed.deinit(a);
    const body_resp_closed = try serializeOpenAIResponsesRequestReport(a, "deepseek-chat", &msgs, null, null, .{}, dialect_mod.Resolver.builtin().resolve(.openai, null, "deepseek-chat"), &resp_closed);
    defer a.free(body_resp_closed);
    try std.testing.expectEqual(@as(usize, 1), resp_closed.image_placeholders);
    var resp_native = json_mod.SerializationReport{};
    defer resp_native.deinit(a);
    const body_resp_native = try serializeOpenAIResponsesRequestReport(a, "gpt-5.2", &msgs, null, null, .{}, dialect_mod.Resolver.builtin().resolve(.openai, null, "gpt-5.2"), &resp_native);
    defer a.free(body_resp_native);
    try std.testing.expect(resp_native.imagesNative());
}

test "OpenAI chat: tool_result 消息里的同消息 text(hook 上下文/检查点)在 tool 消息之后以 user 消息补发" {
    const a = std.testing.allocator;
    const tool_use = [_]types.ApiContent{.{ .tool_use = .{ .id = "call_1", .name = "Bash", .input = "{}" } }};
    const mixed = [_]types.ApiContent{
        .{ .tool_result = .{ .tool_use_id = "call_1", .content = "ok" } },
        .{ .text = "[PostToolUse hook]\npost-check ok" },
    };
    const msgs = [_]types.ApiMessage{ .{ .role = .assistant, .content = &tool_use }, .{ .role = .user, .content = &mixed } };
    const body = try serializeOpenAIRequestWithOverridesAndDialect(a, "gpt-4o", &msgs, null, null, .{}, dialect_mod.Resolver.builtin().resolve(.openai, null, "gpt-4o"));
    defer a.free(body);
    const tool_at = std.mem.indexOf(u8, body, "{\"role\":\"tool\",\"tool_call_id\":\"call_1\",\"content\":\"ok\"}").?;
    const text_at = std.mem.indexOf(u8, body, "{\"role\":\"user\",\"content\":\"[PostToolUse hook]\\npost-check ok\"}").?;
    try std.testing.expect(tool_at < text_at);
    // 图像结果 + 文本:文本作为紧随 user 消息的最后一个 text part。
    const img_mixed = [_]types.ApiContent{
        .{ .tool_result = .{ .tool_use_id = "call_1", .content = "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"QUJD\"}" } },
        .{ .text = "post-check ok" },
    };
    const img_msgs = [_]types.ApiMessage{ .{ .role = .assistant, .content = &tool_use }, .{ .role = .user, .content = &img_mixed } };
    const img_body = try serializeOpenAIRequestWithOverridesAndDialect(a, "gpt-4o", &img_msgs, null, null, .{}, dialect_mod.Resolver.builtin().resolve(.openai, null, "gpt-4o"));
    defer a.free(img_body);
    const image_at = std.mem.indexOf(u8, img_body, "{\"type\":\"image_url\"").?;
    const part_at = std.mem.indexOf(u8, img_body, ",{\"type\":\"text\",\"text\":\"post-check ok\"}]}").?;
    try std.testing.expect(image_at < part_at);
}

const REASONING_ITEM_JSON =
    "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"opaque-ciphertext\"}";

test "responses: reasoning item 逐字节回传,排在同消息的 function_call 之前" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "what time is it" }} },
        .{ .role = .assistant, .content = &[_]types.ApiContent{
            .{ .reasoning_item = .{ .model = "gpt-5.2", .json = REASONING_ITEM_JSON } },
            .{ .tool_use = .{ .id = "call_1", .name = "get_time", .input = "{}" } },
        } },
        .{ .role = .user, .content = &[_]types.ApiContent{
            .{ .tool_result = .{ .tool_use_id = "call_1", .content = "{\"t\":42}" } },
        } },
    };
    const body = try serializeOpenAIResponsesRequest(a, "gpt-5.2", &msgs, null, null, .{}, dialect_mod.dialectFor(.openai, "gpt-5.2"));
    defer a.free(body);
    // 原样(未再转义)出现:重新序列化或多包一层字符串都会让服务端拒绝解密。
    const reasoning = std.mem.indexOf(u8, body, REASONING_ITEM_JSON) orelse return error.TestUnexpectedResult;
    const call = std.mem.indexOf(u8, body, "\"type\":\"function_call\"").?;
    const output = std.mem.indexOf(u8, body, "\"type\":\"function_call_output\"").?;
    const user = std.mem.indexOf(u8, body, "what time is it").?;
    try std.testing.expect(user < reasoning);
    try std.testing.expect(reasoning < call);
    try std.testing.expect(call < output);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"store\":false") != null);
    // 不得被当成字符串塞进某个字段(那是"转义过的原始 JSON"形态)。
    try std.testing.expect(std.mem.indexOf(u8, body, "\\\"type\\\":\\\"reasoning\\\"") == null);
}

test "responses: 换模型后旧 reasoning item 不回传(加密状态是模型作用域的)" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .assistant, .content = &[_]types.ApiContent{
            .{ .reasoning_item = .{ .model = "gpt-5.2", .json = REASONING_ITEM_JSON } },
            .{ .text = "let me check" },
        } },
    };
    const body = try serializeOpenAIResponsesRequest(a, "o4-mini", &msgs, null, null, .{}, dialect_mod.dialectFor(.openai, "o4-mini"));
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "rs_1") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "opaque-ciphertext") == null);
    // 同消息的其余内容照常发(丢的只是那一项 provider 私有状态)。
    try std.testing.expect(std.mem.indexOf(u8, body, "let me check") != null);
}

test "responses: 无 reasoning item 时请求字节与既有实现完全一致" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "hi" }} },
        .{ .role = .assistant, .content = &[_]types.ApiContent{
            .{ .tool_use = .{ .id = "call_1", .name = "get_time", .input = "{}" } },
        } },
    };
    const body = try serializeOpenAIResponsesRequest(a, "gpt-5.2", &msgs, null, null, .{}, dialect_mod.dialectFor(.openai, "gpt-5.2"));
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"input\":[{\"role\":\"user\",\"content\":\"hi\"},{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"get_time\",\"arguments\":\"{}\"}]") != null);
}

test "Anthropic 序列化跳过 reasoning item(无多余逗号,其余 block 字节不变)" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .assistant, .content = &[_]types.ApiContent{
            .{ .reasoning_item = .{ .model = "gpt-5.2", .json = REASONING_ITEM_JSON } },
            .{ .text = "hello" },
            .{ .reasoning_item = .{ .model = "gpt-5.2", .json = REASONING_ITEM_JSON } },
            .{ .tool_use = .{ .id = "call_1", .name = "get_time", .input = "{}" } },
        } },
    };
    const body = try json_mod.serializeMessagesRequest(.{
        .model = "claude-sonnet-4",
        .max_tokens = 64,
        .messages = &msgs,
        .stream = true,
    }, a);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "rs_1") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "[{\"type\":\"text\",\"text\":\"hello\"},{\"type\":\"tool_use\",\"id\":\"call_1\"") != null);
}

test "itemTypeIs: 按值过滤,不依赖服务端把顶层 type 排在嵌套对象之前" {
    const ordered = "{\"id\":\"rs_1\",\"type\":\"reasoning\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"x\"}]}";
    const reordered = "{\"summary\":[{\"type\":\"summary_text\",\"text\":\"x\"}],\"id\":\"rs_1\",\"type\":\"reasoning\"}";
    const call = "{\"id\":\"fc_1\",\"call_id\":\"c1\",\"type\":\"function_call\",\"name\":\"f\",\"arguments\":\"{}\"}";
    try std.testing.expect(itemTypeIs(ordered, "reasoning"));
    // 首次匹配会在这里读到 "summary_text" 并静默丢掉整条推理状态。
    try std.testing.expect(itemTypeIs(reordered, "reasoning"));
    try std.testing.expect(!itemTypeIs(call, "reasoning"));
    try std.testing.expect(itemTypeIs(call, "function_call"));
    // 转义后的字符串内容撞不上键模式(工具参数里出现同样的文本也不会误判)。
    const escaped = "{\"id\":\"fc_2\",\"type\":\"function_call\",\"arguments\":\"{\\\"type\\\":\\\"reasoning\\\"}\"}";
    try std.testing.expect(!itemTypeIs(escaped, "reasoning"));
}

// ── issue #258:`usage:null` 不得截断 chunk;usage 只从 usage 对象读 ────────────────
//
// 直驱真实的 OpenAIStream.next()(含 takeQueued 出队顺序),只把 HTTP body reader 换成
// 固定字节——SSE 分行、parseChunk、flush、事件顺序都与生产同一条路径。每个 usage:null
// 用例配一个"只删掉 usage 字段"的对照,断言两者事件序列逐项一致(双侧)。

/// 接管自 tool_use_start 的 owned 三元组(Replay.deinit 释放)。
const ReplayTool = struct { id: []const u8, name: []const u8, input: []const u8 };

/// 一次回放的可观察结果:事件种类序列 + 拼接文本/思考 + 工具调用 + usage 序列 + stop。
const Replay = struct {
    kinds: std.ArrayList(std.meta.Tag(StreamEvent)) = .empty,
    text: std.ArrayList(u8) = .empty,
    thinking: std.ArrayList(u8) = .empty,
    tools: std.ArrayList(ReplayTool) = .empty,
    usages: std.ArrayList(UsageDelta) = .empty,
    stop: StopReason = .unknown,

    fn deinit(self: *Replay, a: std.mem.Allocator) void {
        self.kinds.deinit(a);
        self.text.deinit(a);
        self.thinking.deinit(a);
        for (self.tools.items) |t| {
            a.free(t.id);
            a.free(t.name);
            a.free(t.input);
        }
        self.tools.deinit(a);
        self.usages.deinit(a);
    }

    fn expectSame(expected: *const Replay, actual: *const Replay) !void {
        try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), expected.kinds.items, actual.kinds.items);
        try std.testing.expectEqualStrings(expected.text.items, actual.text.items);
        try std.testing.expectEqualStrings(expected.thinking.items, actual.thinking.items);
        try std.testing.expectEqual(expected.tools.items.len, actual.tools.items.len);
        for (expected.tools.items, actual.tools.items) |e, g| {
            try std.testing.expectEqualStrings(e.id, g.id);
            try std.testing.expectEqualStrings(e.name, g.name);
            try std.testing.expectEqualStrings(e.input, g.input);
        }
        try std.testing.expectEqualSlices(UsageDelta, expected.usages.items, actual.usages.items);
        try std.testing.expectEqual(expected.stop, actual.stop);
    }
};

fn replaySse(a: std.mem.Allocator, model: []const u8, protocol: types.OpenAIProtocol, sse: []const u8) !Replay {
    var stream = OpenAIStream{
        .allocator = a,
        .model = model,
        .dialect = dialect_mod.dialectFor(.openai, model),
        .content_chunks = dialect_mod.dialectFor(.openai, model).profileFor(.openai, model).content_chunks,
        .protocol = protocol,
        .request = undefined, // 固定 reader 直驱:不建 HTTP 请求,releaseParseState 不碰它
        .response = undefined,
        .id = .{ .bytes = .{0} ** 12 },
        .credential = null,
    };
    defer stream.releaseParseState();
    var body = std.Io.Reader.fixed(sse);
    stream.reader = &body;

    var out: Replay = .{};
    errdefer out.deinit(a);
    while (try stream.next()) |ev| {
        switch (ev) {
            .text => |t| {
                defer a.free(t);
                try out.text.appendSlice(a, t);
            },
            .thinking => |t| {
                defer a.free(t);
                try out.thinking.appendSlice(a, t);
            },
            .tool_use_start => |tu| out.tools.append(a, .{ .id = tu.id, .name = tu.name, .input = tu.input_json }) catch |e| {
                a.free(tu.id);
                a.free(tu.name);
                a.free(tu.input_json);
                return e;
            },
            .reasoning_item => |bytes| a.free(bytes),
            .web_search_result => |w| {
                a.free(w.ui_text);
                a.free(w.content_json);
            },
            .web_search_query => |q| a.free(q),
            .usage => |u| try out.usages.append(a, u),
            .done => {},
        }
        try out.kinds.append(a, std.meta.activeTag(ev));
    }
    out.stop = stream.last_stop;
    return out;
}

/// 回放 `with_usage_null` 与其去掉 usage 字段的对照,断言两者一致并返回前者(caller deinit)。
fn replayAgainstControl(a: std.mem.Allocator, model: []const u8, with_usage_null: []const u8, control: []const u8) !Replay {
    var got = try replaySse(a, model, .chat_completions, with_usage_null);
    errdefer got.deinit(a);
    var want = try replaySse(a, model, .chat_completions, control);
    defer want.deinit(a);
    try Replay.expectSame(&want, &got);
    return got;
}

test "issue #258: usage:null 在 choices 之后——文本与 stop 照常,不产 usage 事件(对照同)" {
    const a = std.testing.allocator;
    var got = try replayAgainstControl(
        a,
        "gpt-4o",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hello\"}}],\"usage\":null}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":null}\n\n" ++
            "data: [DONE]\n\n",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hello\"}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
            "data: [DONE]\n\n",
    );
    defer got.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .done }, got.kinds.items);
    try std.testing.expectEqualStrings("Hello", got.text.items);
    try std.testing.expectEqual(StopReason.end_turn, got.stop);
    try std.testing.expectEqual(@as(usize, 0), got.usages.items.len);
}

test "issue #258: usage:null 在 choices 之前 + role-only delta + 空 delta/finish_reason(对照同)" {
    const a = std.testing.allocator;
    var got = try replayAgainstControl(
        a,
        "gpt-4o",
        "data: {\"usage\":null,\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\"}}]}\n\n" ++
            "data: {\"usage\":null,\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"}}]}\n\n" ++
            "data: {\"usage\":null,\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hi\"}}]}\n\n" ++
            "data: {\"usage\": null, \"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n\n" ++
            "data: [DONE]\n\n",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\"}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hi\"}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n\n" ++
            "data: [DONE]\n\n",
    );
    defer got.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .done }, got.kinds.items);
    try std.testing.expectEqualStrings("Hi", got.text.items);
    // 末块 finish_reason 与 usage:null 同 chunk 也必须被记下(旧实现会提前 return 丢掉)。
    try std.testing.expectEqual(StopReason.max_tokens, got.stop);
    try std.testing.expectEqual(@as(usize, 0), got.usages.items.len);
}

test "issue #258: tool_call 增量带 usage:null 仍完整成型(对照同)" {
    const a = std.testing.allocator;
    var got = try replayAgainstControl(
        a,
        "gpt-4o",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"get_time\",\"arguments\":\"\"}}]}}],\"usage\":null}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"tz\\\":\"}}]}}],\"usage\":null}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"utc\\\"}\"}}]}}],\"usage\":null}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":null}\n\n" ++
            "data: [DONE]\n\n",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"get_time\",\"arguments\":\"\"}}]}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"tz\\\":\"}}]}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"utc\\\"}\"}}]}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
            "data: [DONE]\n\n",
    );
    defer got.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{.tool_use_start}, got.kinds.items);
    try std.testing.expectEqualStrings("call_1", got.tools.items[0].id);
    try std.testing.expectEqualStrings("get_time", got.tools.items[0].name);
    try std.testing.expectEqualStrings("{\"tz\":\"utc\"}", got.tools.items[0].input);
    try std.testing.expectEqual(StopReason.tool_use, got.stop);
    try std.testing.expectEqual(@as(usize, 0), got.usages.items.len);
}

test "issue #258: reasoning_content 带 usage:null 仍产 thinking(deepseek 方言,对照同)" {
    const a = std.testing.allocator;
    var got = try replayAgainstControl(
        a,
        "deepseek-chat",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":null,\"reasoning_content\":\"think\"}}],\"usage\":null}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\",\"reasoning_content\":null}}],\"usage\":null}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":null}\n\n" ++
            "data: [DONE]\n\n",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":null,\"reasoning_content\":\"think\"}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\",\"reasoning_content\":null}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
            "data: [DONE]\n\n",
    );
    defer got.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .thinking, .text, .done }, got.kinds.items);
    try std.testing.expectEqualStrings("think", got.thinking.items);
    try std.testing.expectEqualStrings("ok", got.text.items);
    try std.testing.expectEqual(StopReason.end_turn, got.stop);
}

test "issue #258: 末尾 {choices:[],usage:{...}} 仍产正确 token/缓存数(前面 chunk 带 usage:null,对照同)" {
    const a = std.testing.allocator;
    const final_usage = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":2006,\"completion_tokens\":10,\"total_tokens\":2016," ++
        "\"prompt_tokens_details\":{\"cached_tokens\":1920},\"completion_tokens_details\":{\"reasoning_tokens\":0}}}\n\n";
    var got = try replayAgainstControl(
        a,
        "gpt-4o",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"}}],\"usage\":null}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":null}\n\n" ++
            final_usage ++ "data: [DONE]\n\n",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
            final_usage ++ "data: [DONE]\n\n",
    );
    defer got.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .usage, .done }, got.kinds.items);
    // prompt_tokens 含 cached:input = 2006-1920 = 86;cache_read = 1920;output = completion。
    try std.testing.expectEqualSlices(UsageDelta, &.{.{
        .input_tokens = 86,
        .output_tokens = 10,
        .cache_read_input_tokens = 1920,
        .cache_creation_input_tokens = 0,
    }}, got.usages.items);
    try std.testing.expectEqual(StopReason.end_turn, got.stop);
}

test "issue #258: 同 chunk 既有内容又有 usage 对象——两个都发,内容在前 usage 在后" {
    const a = std.testing.allocator;
    const want_usage = [_]UsageDelta{.{ .input_tokens = 8, .output_tokens = 2, .cache_read_input_tokens = 4 }};
    // usage 在 choices 之后 / 之前,结果一致。
    const fixtures = [_][]const u8{
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hel\"}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"lo\"},\"finish_reason\":\"stop\"}]," ++
            "\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":2,\"prompt_tokens_details\":{\"cached_tokens\":4}}}\n\n" ++
            "data: [DONE]\n\n",
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hel\"}}]}\n\n" ++
            "data: {\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":2,\"prompt_tokens_details\":{\"cached_tokens\":4}}," ++
            "\"choices\":[{\"index\":0,\"delta\":{\"content\":\"lo\"},\"finish_reason\":\"stop\"}]}\n\n" ++
            "data: [DONE]\n\n",
    };
    for (fixtures) |sse| {
        var got = try replaySse(a, "gpt-4o", .chat_completions, sse);
        defer got.deinit(a);
        try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .text, .usage, .done }, got.kinds.items);
        try std.testing.expectEqualStrings("Hello", got.text.items);
        try std.testing.expectEqualSlices(UsageDelta, &want_usage, got.usages.items);
        try std.testing.expectEqual(StopReason.end_turn, got.stop);
    }

    var reasoning = try replaySse(
        a,
        "deepseek-chat",
        .chat_completions,
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"r\"}}],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":1}}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"a\"},\"finish_reason\":\"stop\"}]}\n\n" ++
            "data: [DONE]\n\n",
    );
    defer reasoning.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .thinking, .text, .usage, .done }, reasoning.kinds.items);
    try std.testing.expectEqualSlices(UsageDelta, &.{.{ .input_tokens = 3, .output_tokens = 1 }}, reasoning.usages.items);

    // tool_call 增量 + finish_reason + usage 同 chunk:增量不产事件,usage 先发,tool_use_start 在 flush 时到。
    var tool = try replaySse(
        a,
        "gpt-4o",
        .chat_completions,
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_9\",\"type\":\"function\"," ++
            "\"function\":{\"name\":\"get_time\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}]," ++
            "\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":3}}\n\n" ++
            "data: [DONE]\n\n",
    );
    defer tool.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .usage, .tool_use_start }, tool.kinds.items);
    try std.testing.expectEqualStrings("call_9", tool.tools.items[0].id);
    try std.testing.expectEqual(StopReason.tool_use, tool.stop);
    try std.testing.expectEqualSlices(UsageDelta, &.{.{ .input_tokens = 5, .output_tokens = 3 }}, tool.usages.items);
}

test "issue #258: content 恰为 \"usage\" 是文本,不是 usage 事件" {
    const a = std.testing.allocator;
    var got = try replaySse(
        a,
        "gpt-4o",
        .chat_completions,
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"usage\"}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
            "data: [DONE]\n\n",
    );
    defer got.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .done }, got.kinds.items);
    try std.testing.expectEqualStrings("usage", got.text.items);
    try std.testing.expectEqual(@as(usize, 0), got.usages.items.len);
}

test "issue #258: choices[i].usage(兼容端位置)按 object 才计,null 不计;同块 finish_reason 保留" {
    const a = std.testing.allocator;
    var obj = try replaySse(
        a,
        "moonshot-v1-8k",
        .chat_completions,
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"},\"usage\":null}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"," ++
            "\"usage\":{\"prompt_tokens\":19,\"completion_tokens\":13,\"total_tokens\":32}}]}\n\n" ++
            "data: [DONE]\n\n",
    );
    defer obj.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .usage, .done }, obj.kinds.items);
    try std.testing.expectEqualStrings("hi", obj.text.items);
    try std.testing.expectEqualSlices(UsageDelta, &.{.{ .input_tokens = 19, .output_tokens = 13 }}, obj.usages.items);
    try std.testing.expectEqual(StopReason.end_turn, obj.stop);

    // 顶层 usage 对象优先于 choice 内的(只发一次,数取顶层)。
    var both = try replaySse(
        a,
        "gpt-4o",
        .chat_completions,
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\",\"usage\":{\"prompt_tokens\":1}}]," ++
            "\"usage\":{\"prompt_tokens\":40,\"completion_tokens\":2}}\n\n" ++
            "data: [DONE]\n\n",
    );
    defer both.deinit(a);
    try std.testing.expectEqualSlices(UsageDelta, &.{.{ .input_tokens = 40, .output_tokens = 2 }}, both.usages.items);
}

// Responses:usage 只在 `response.usage` 是 object 时发,数值只从该对象读。
test "chat usage repeated on every chunk settles once with final cache split" {
    const a = std.testing.allocator;
    var got = try replaySse(
        a,
        "gpt-4o",
        .chat_completions,
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hel\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":1}}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"lo\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":2,\"prompt_tokens_details\":{\"cached_tokens\":80}}}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":3,\"prompt_tokens_details\":{\"cached_tokens\":80}}}\n\n" ++
            "data: [DONE]\n\n",
    );
    defer got.deinit(a);
    try std.testing.expectEqualStrings("Hello", got.text.items);
    try std.testing.expectEqualSlices(UsageDelta, &.{
        .{ .input_tokens = 20, .output_tokens = 3, .cache_read_input_tokens = 80 },
    }, got.usages.items);
}

test "issue #258 Responses: usage 从 response.usage 读——回显的 tools schema 里同名属性不干扰" {
    const a = std.testing.allocator;
    var got = try replaySse(
        a,
        "gpt-5.2",
        .responses,
        "event: response.created\n" ++
            "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\",\"status\":\"in_progress\",\"usage\":null}}\n\n" ++
            "event: response.output_text.delta\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"delta\":\"hi\"}\n\n" ++
            "event: response.completed\n" ++
            "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\"," ++
            "\"tools\":[{\"type\":\"function\",\"name\":\"count\",\"parameters\":{\"type\":\"object\",\"properties\":" ++
            "{\"input_tokens\":{\"type\":\"integer\"},\"output_tokens\":{\"type\":\"integer\"},\"cached_tokens\":{\"type\":\"integer\"}}}}]," ++
            "\"usage\":{\"input_tokens\":2006,\"input_tokens_details\":{\"cached_tokens\":1920},\"output_tokens\":10}}}\n\n",
    );
    defer got.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .usage, .done }, got.kinds.items);
    try std.testing.expectEqualStrings("hi", got.text.items);
    try std.testing.expectEqualSlices(UsageDelta, &.{.{
        .input_tokens = 86,
        .output_tokens = 10,
        .cache_read_input_tokens = 1920,
    }}, got.usages.items);
    try std.testing.expectEqual(StopReason.end_turn, got.stop);
}

test "issue #258 Responses: 终止事件 usage:null 不伪造全零 usage,flush 与 done 照常" {
    const a = std.testing.allocator;
    var text = try replaySse(
        a,
        "gpt-5.2",
        .responses,
        "event: response.output_text.delta\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"delta\":\"hi\"}\n\n" ++
            "event: response.completed\n" ++
            "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_2\",\"status\":\"completed\",\"usage\":null}}\n\n",
    );
    defer text.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .done }, text.kinds.items);
    try std.testing.expectEqualStrings("hi", text.text.items);
    try std.testing.expectEqual(@as(usize, 0), text.usages.items.len);
    try std.testing.expectEqual(StopReason.end_turn, text.stop);

    var tool = try replaySse(
        a,
        "gpt-5.2",
        .responses,
        "event: response.output_item.added\n" ++
            "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_r1\",\"name\":\"get_time\",\"arguments\":\"\"}}\n\n" ++
            "event: response.function_call_arguments.done\n" ++
            "data: {\"type\":\"response.function_call_arguments.done\",\"item_id\":\"fc_1\",\"output_index\":0,\"arguments\":\"{}\"}\n\n" ++
            "event: response.incomplete\n" ++
            "data: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_3\",\"status\":\"incomplete\"," ++
            "\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}\n\n",
    );
    defer tool.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .tool_use_start, .done }, tool.kinds.items);
    try std.testing.expectEqualStrings("call_r1", tool.tools.items[0].id);
    try std.testing.expectEqual(@as(usize, 0), tool.usages.items.len);
    try std.testing.expectEqual(StopReason.max_tokens, tool.stop);
}

// ── issue #269:流在报告停止原因之前结束,不是收尾 ─────────────────────────────

/// 驱动 OpenAIStream 直到流结束或出错,把出错前收到的事件种类追加进 `kinds`;错误原样上抛。
fn replayUntilError(a: std.mem.Allocator, protocol: types.OpenAIProtocol, sse: []const u8, kinds: *std.ArrayList(std.meta.Tag(StreamEvent))) !void {
    var stream = OpenAIStream{
        .allocator = a,
        .model = "m",
        .dialect = dialect_mod.dialectFor(.openai, "m"),
        .content_chunks = .none,
        .protocol = protocol,
        .request = undefined,
        .response = undefined,
        .id = .{ .bytes = .{0} ** 12 },
        .credential = null,
    };
    defer stream.releaseParseState();
    var body = std.Io.Reader.fixed(sse);
    stream.reader = &body;
    while (stream.next() catch |err| {
        // 失败即终态:之后不再读出任何东西(对齐 stream.zig 的 fail-terminal 契约)。
        try std.testing.expect((try stream.next()) == null);
        return err;
    }) |ev| {
        switch (ev) {
            .text, .thinking, .reasoning_item, .web_search_query => |bytes| a.free(bytes),
            .tool_use_start => |tu| {
                a.free(tu.id);
                a.free(tu.name);
                a.free(tu.input_json);
            },
            .web_search_result => |w| {
                a.free(w.ui_text);
                a.free(w.content_json);
            },
            .usage, .done => {},
        }
        try kinds.append(a, std.meta.activeTag(ev));
    }
}

test "issue #269 chat: [DONE] without any finish_reason is StreamIncomplete, not end_turn" {
    const a = std.testing.allocator;
    var kinds: std.ArrayList(std.meta.Tag(StreamEvent)) = .empty;
    defer kinds.deinit(a);
    // The final chunk carrying finish_reason never arrived; `[DONE]` did.
    try std.testing.expectError(error.StreamIncomplete, replayUntilError(a, .chat_completions, "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"part one\"},\"finish_reason\":null}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\" part two\"},\"finish_reason\":null}]}\n\n" ++
        "data: [DONE]\n\n", &kinds));
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .text }, kinds.items);
}

test "issue #269 chat: clean EOF with neither finish_reason nor [DONE] is StreamIncomplete" {
    const a = std.testing.allocator;
    var kinds: std.ArrayList(std.meta.Tag(StreamEvent)) = .empty;
    defer kinds.deinit(a);
    try std.testing.expectError(error.StreamIncomplete, replayUntilError(a, .chat_completions, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"},\"finish_reason\":null}]}\n\n", &kinds));
}

test "issue #269 chat: half-built tool_calls are not flushed from an unterminated stream" {
    const a = std.testing.allocator;
    var kinds: std.ArrayList(std.meta.Tag(StreamEvent)) = .empty;
    defer kinds.deinit(a);
    try std.testing.expectError(error.StreamIncomplete, replayUntilError(a, .chat_completions, "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"Read\",\"arguments\":\"{\\\"file_path\\\":\"}}]},\"finish_reason\":null}]}\n\n" ++
        "data: [DONE]\n\n", &kinds));
    // No tool_use_start: arguments that never finished must not reach a tool.
    try std.testing.expectEqual(@as(usize, 0), kinds.items.len);
}

test "issue #269 chat: finish_reason then EOF without [DONE] keeps the answer and its stop" {
    const a = std.testing.allocator;
    // Only the frame tail (and any usage chunk after it) is missing; the stop
    // status — here the `length` marker the continuation net needs — arrived.
    var got = try replaySse(a, "m", .chat_completions, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"cut\"},\"finish_reason\":null}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n\n");
    defer got.deinit(a);
    try std.testing.expectEqualStrings("cut", got.text.items);
    try std.testing.expectEqual(StopReason.max_tokens, got.stop);
}

test "issue #317 chat: successful stream without usage stays accepted and emits no zero sample" {
    const a = std.testing.allocator;
    var got = try replaySse(a, "gpt-4o", .chat_completions, "data: {\"choices\":[{\"delta\":{\"content\":\"HELLO\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n");
    defer got.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .done }, got.kinds.items);
    try std.testing.expectEqualStrings("HELLO", got.text.items);
    try std.testing.expectEqual(StopReason.end_turn, got.stop);
    try std.testing.expectEqual(@as(usize, 0), got.usages.items.len);
}

test "issue #317 chat: accepted tail loss keeps answer and marks usage unavailable" {
    const a = std.testing.allocator;
    // The provider reported how the answer stopped, then the clean EOF lost
    // both the optional usage tail and [DONE]. The existing acceptance rule is
    // deliberate: answer bytes and stop status remain usable.
    var got = try replaySse(a, "gpt-4o", .chat_completions, "data: {\"choices\":[{\"delta\":{\"content\":\"TAIL\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n");
    defer got.deinit(a);
    try std.testing.expectEqualStrings("TAIL", got.text.items);
    try std.testing.expectEqual(StopReason.end_turn, got.stop);
    // A clean EOF after the stop marker is accepted, but there is no trailing
    // [DONE] frame from which to synthesize a separate done event.
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{.text}, got.kinds.items);
    try std.testing.expectEqual(@as(usize, 0), got.usages.items.len);
}

test "issue #317 chat: unreadable usage counters do not become known zero" {
    const a = std.testing.allocator;
    var unreadable = try replaySse(a, "gpt-4o", .chat_completions, "data: {\"choices\":[{\"delta\":{\"content\":\"OK\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":\"11\",\"completion_tokens\":\"7\"}}\n\n" ++
        "data: [DONE]\n\n");
    defer unreadable.deinit(a);
    try std.testing.expectEqualStrings("OK", unreadable.text.items);
    try std.testing.expectEqual(StopReason.end_turn, unreadable.stop);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .done }, unreadable.kinds.items);
    try std.testing.expectEqual(@as(usize, 0), unreadable.usages.items.len);

    // Explicit numeric zero is a real report and must remain distinguishable
    // from the unavailable cases above.
    var known_zero = try replaySse(a, "gpt-4o", .chat_completions, "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0}}\n\n" ++
        "data: [DONE]\n\n");
    defer known_zero.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .usage, .done }, known_zero.kinds.items);
    try std.testing.expectEqualSlices(UsageDelta, &.{.{}}, known_zero.usages.items);
}

test "issue #269 chat: an empty finish_reason on an intermediate chunk is not a stop report" {
    const a = std.testing.allocator;
    var kinds: std.ArrayList(std.meta.Tag(StreamEvent)) = .empty;
    defer kinds.deinit(a);
    try std.testing.expectError(error.StreamIncomplete, replayUntilError(a, .chat_completions, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"x\"},\"finish_reason\":\"\"}]}\n\n" ++
        "data: [DONE]\n\n", &kinds));
}

test "issue #269 chat: an unrecognized finish_reason still counts as reported" {
    const a = std.testing.allocator;
    var got = try replaySse(a, "m", .chat_completions, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"x\"},\"finish_reason\":\"future_finish_reason\"}]}\n\n" ++
        "data: [DONE]\n\n");
    defer got.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .done }, got.kinds.items);
    try std.testing.expectEqual(StopReason.unknown, got.stop);
}

test "OpenAI Chat and Responses classify content_filter, refusal, and cancelled as abnormal stops (#1731)" {
    const a = std.testing.allocator;

    // 1. Chat finish_reason: content_filter
    {
        var capture: model_error.Capture = .{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        var got = try replaySse(a, "gpt-4o", .chat_completions, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"cut\"},\"finish_reason\":\"content_filter\"}]}\n\ndata: [DONE]\n\n");
        defer got.deinit(a);
        try std.testing.expectEqual(StopReason.content_filtered, got.stop);
        var detail: model_error.Detail = .{};
        capture.finish(&detail);
        try std.testing.expectEqualStrings("content_filter", detail.view().code.?);
    }

    // 2. Chat delta.refusal with finish_reason: stop
    {
        var capture: model_error.Capture = .{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        var got = try replaySse(a, "gpt-4o", .chat_completions, "data: {\"choices\":[{\"index\":0,\"delta\":{\"refusal\":\"Cannot help with that.\"},\"finish_reason\":null}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n");
        defer got.deinit(a);
        try std.testing.expectEqual(StopReason.refusal, got.stop);
        var detail: model_error.Detail = .{};
        capture.finish(&detail);
        try std.testing.expectEqualStrings("refusal", detail.view().code.?);
        try std.testing.expectEqualStrings("Cannot help with that.", detail.view().message);
    }

    // 3. Responses response.incomplete(content_filter) & echoed tool schema "reason" does NOT shadow max_output_tokens
    {
        var capture: model_error.Capture = .{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        var got = try replaySse(a, "gpt-5", .responses, "data: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"r1\",\"tools\":[{\"type\":\"function\",\"name\":\"t\",\"parameters\":{\"properties\":{\"reason\":{\"type\":\"string\"}}}}],\"incomplete_details\":{\"reason\":\"content_filter\"}}}\n\n");
        defer got.deinit(a);
        try std.testing.expectEqual(StopReason.content_filtered, got.stop);
        var detail: model_error.Detail = .{};
        capture.finish(&detail);
        try std.testing.expectEqualStrings("content_filter", detail.view().code.?);
    }
    {
        var got = try replaySse(a, "gpt-5", .responses, "data: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"r2\",\"tools\":[{\"type\":\"function\",\"name\":\"t\",\"parameters\":{\"properties\":{\"reason\":{\"type\":\"string\"}}}}],\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}\n\n");
        defer got.deinit(a);
        try std.testing.expectEqual(StopReason.max_tokens, got.stop);
    }

    // 4. Responses response.refusal.delta + response.completed & response.cancelled
    {
        var capture: model_error.Capture = .{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        var got = try replaySse(a, "gpt-5", .responses, "data: {\"type\":\"response.refusal.delta\",\"delta\":\"Policy refusal.\"}\n\n" ++
            "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r3\",\"status\":\"completed\"}}\n\n");
        defer got.deinit(a);
        try std.testing.expectEqual(StopReason.refusal, got.stop);
        var detail: model_error.Detail = .{};
        capture.finish(&detail);
        try std.testing.expectEqualStrings("Policy refusal.", detail.view().message);
    }
    {
        var capture: model_error.Capture = .{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        var got = try replaySse(a, "gpt-5", .responses, "data: {\"type\":\"response.cancelled\",\"response\":{\"id\":\"r4\",\"status\":\"cancelled\"}}\n\n");
        defer got.deinit(a);
        try std.testing.expectEqual(StopReason.cancelled, got.stop);
    }
}

test "OpenAIStream preserves reasoning_content, content, and tool_calls in one chunk and ignores outer metadata" {
    const a = std.testing.allocator;
    var got = try replaySse(
        a,
        "deepseek-reasoner",
        .chat_completions,
        "data: {\"citations\":[{\"content\":\"NOISE\",\"finish_reason\":\"stop\"}],\"reasoning_content\":\"OUTER_NOISE\",\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"think-tail\",\"content\":\"Let me read it.\",\"tool_calls\":[{\"index\":0,\"id\":\"call_mixed\",\"type\":\"function\",\"function\":{\"name\":\"Read\",\"arguments\":\"{\\\"path\\\":\"}}]},\"finish_reason\":null}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"a.zig\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
            "data: [DONE]\n\n",
    );
    defer got.deinit(a);

    try std.testing.expectEqual(StopReason.tool_use, got.stop);
    try std.testing.expectEqualStrings("think-tail", got.thinking.items);
    try std.testing.expectEqualStrings("Let me read it.", got.text.items);
    try std.testing.expectEqual(@as(usize, 1), got.tools.items.len);
    try std.testing.expectEqualStrings("call_mixed", got.tools.items[0].id);
    try std.testing.expectEqualStrings("Read", got.tools.items[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"a.zig\"}", got.tools.items[0].input);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .thinking, .text, .tool_use_start }, got.kinds.items);
}

test "issue #269 Responses: EOF without response.completed/incomplete is StreamIncomplete" {
    const a = std.testing.allocator;
    var kinds: std.ArrayList(std.meta.Tag(StreamEvent)) = .empty;
    defer kinds.deinit(a);
    try std.testing.expectError(error.StreamIncomplete, replayUntilError(a, .responses, "event: response.output_text.delta\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"delta\":\"hi\"}\n\n" ++
        "event: response.output_text.done\n" ++
        "data: {\"type\":\"response.output_text.done\",\"item_id\":\"msg_1\",\"output_index\":0,\"text\":\"hi\"}\n\n", &kinds));
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{.text}, kinds.items);
}

test "issue #269 chat: a cancelled stream's leftover [DONE] is Aborted, not StreamIncomplete" {
    // Cancellation closes the socket; a [DONE] already buffered is a symptom
    // of the cancel, and the loop must see a cancel (no retry, partial kept).
    const a = std.testing.allocator;
    var signal = AbortSignal.init();
    var stream = OpenAIStream{
        .allocator = a,
        .model = "m",
        .dialect = dialect_mod.dialectFor(.openai, "m"),
        .content_chunks = .none,
        .protocol = .chat_completions,
        .request = undefined,
        .response = undefined,
        .id = .{ .bytes = .{0} ** 12 },
        .credential = null,
        .abort = &signal,
    };
    defer stream.releaseParseState();
    var body = std.Io.Reader.fixed("data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"part\"},\"finish_reason\":null}]}\n\n" ++
        "data: [DONE]\n\n");
    stream.reader = &body;
    const first = (try stream.next()).?;
    a.free(first.text);
    signal.abort(.user_ctrl_c);
    // The line loop checks abort before reading; reproduce the race where the
    // flag lands after the [DONE] line was read by calling the terminal path.
    try std.testing.expectError(error.Aborted, @as(anyerror!void, stream.incomplete()));
}

test "issue #269 Responses: a [DONE] sentinel does not stand in for the terminal event" {
    const a = std.testing.allocator;
    var kinds: std.ArrayList(std.meta.Tag(StreamEvent)) = .empty;
    defer kinds.deinit(a);
    try std.testing.expectError(error.StreamIncomplete, replayUntilError(a, .responses, "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"delta\":\"hi\"}\n\n" ++
        "data: [DONE]\n\n", &kinds));
}

test "OpenAIClient: catalog then Host declarations answer image input, Host first (issue #273)" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = OpenAIClient.init(a, io_rt.io(), "k", "vendor-x", "http://localhost");
    defer client.deinit();
    const p = client.provider();
    // The family table alone.
    try std.testing.expectEqual(false, p.supports(.image_input));
    try std.testing.expectEqual(
        if (false) image_capability.Source.model_family else image_capability.Source.unknown,
        p.imageInput(null).source,
    );
    // A catalog declaration overrides the family table, in both directions.
    var catalog = catalog_mod.Catalog.init(a);
    try catalog.loadFromModelsListJson("{\"data\":[{\"id\":\"vendor-x\",\"capabilities\":{\"image_input\":{\"supported\":true}}}]}");
    client.catalog = catalog;
    try std.testing.expectEqual(!false, p.supports(.image_input));
    try std.testing.expectEqual(image_capability.Source.catalog, p.imageInput(null).source);
    try std.testing.expectEqual(!false, client.dialectFor("vendor-x").profileFor(.openai, "vendor-x").supports_image_input);
    // A Host declaration outranks the catalog, for this and any named model.
    client.host_capabilities = try image_capability.Declarations.init(a, &.{.{ .model = "vendor-x", .image_input = false }});
    try std.testing.expectEqual(false, p.supports(.image_input));
    try std.testing.expectEqual(image_capability.Source.host, p.imageInput(null).source);
    try std.testing.expectEqual(image_capability.Source.unknown, p.imageInput("vendor-unlisted").source);
}

// ── Issue #437: list-typed delta.content (Mistral ThinkChunk / TextChunk) ────
//
// Mistral describes its reasoning stream in prose only: while the model thinks,
// `delta.content` is a list holding a ThinkChunk; at the transition one list
// holds the closing ThinkChunk and the first TextChunk; after that it is a plain
// string. The chunk shapes are the openapi schema's (`ThinkChunk` carries
// `signature` / `closed` too, and its `thinking` list may hold reference
// chunks). No official raw stream exists, so these cassettes are built from
// those shapes.

const MISTRAL_REASONING_SSE =
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"model\":\"mistral-medium-3-5\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":\"need \\\"the\\\" \"}]}]},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"model\":\"mistral-medium-3-5\",\"choices\":[{\"index\":0,\"delta\":{\"content\":[{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":\"clock\"},{\"type\":\"reference\",\"reference_ids\":[1]},{\"type\":\"text\",\"text\":\"\\n\\u4f60\"}],\"closed\":false}]},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"model\":\"mistral-medium-3-5\",\"choices\":[{\"index\":0,\"delta\":{\"content\":[{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":\" first\"}],\"signature\":null,\"closed\":true},{\"type\":\"text\",\"text\":\"It \"}]},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"model\":\"mistral-medium-3-5\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"is \"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"model\":\"mistral-medium-3-5\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"42.\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":20,\"total_tokens\":29}}\n\n" ++
    "data: [DONE]\n\n";

/// MISTRAL_REASONING_SSE with every list-typed content taken out: what any
/// stream that ignores lists has always yielded.
const MISTRAL_REASONING_SSE_WITHOUT_LISTS =
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"model\":\"mistral-medium-3-5\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"model\":\"mistral-medium-3-5\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"model\":\"mistral-medium-3-5\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"model\":\"mistral-medium-3-5\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"is \"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"model\":\"mistral-medium-3-5\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"42.\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":20,\"total_tokens\":29}}\n\n" ++
    "data: [DONE]\n\n";

test "issue #437: Mistral list-typed content yields thinking then text, in wire order, split across events" {
    const a = std.testing.allocator;
    inline for (.{ "mistral-medium-3-5", "mistral-small-2603", "mistral-large-4-0", "magistral-medium-2509", "mistral-large-latest" }) |model| {
        var got = try replaySse(a, model, .chat_completions, MISTRAL_REASONING_SSE);
        defer got.deinit(a);
        // One event per text part: the reference chunk inside `thinking` is
        // neither reasoning nor answer. The transition list yields its closing
        // thinking before its first text; usage follows the chunk's content.
        try std.testing.expectEqualSlices(
            std.meta.Tag(StreamEvent),
            &.{ .thinking, .thinking, .thinking, .thinking, .text, .text, .text, .usage, .done },
            got.kinds.items,
        );
        try std.testing.expectEqualStrings("need \"the\" clock\n你 first", got.thinking.items);
        try std.testing.expectEqualStrings("It is 42.", got.text.items);
        try std.testing.expectEqual(StopReason.end_turn, got.stop);
        try std.testing.expectEqual(@as(u64, 9), got.usages.items[0].input_tokens);
    }
}

test "issue #437: every other dialect's stream yields exactly what it did before (list content ignored)" {
    const a = std.testing.allocator;
    inline for (.{ "gpt-4o", "gpt-5.2", "some-unknown-model", "deepseek-chat", "kimi-k3", "glm-5.2", "qwen3-235b-a22b", "MiniMax-M3", "minimax-m2.5" }) |model| {
        var got = try replaySse(a, model, .chat_completions, MISTRAL_REASONING_SSE);
        defer got.deinit(a);
        var want = try replaySse(a, model, .chat_completions, MISTRAL_REASONING_SSE_WITHOUT_LISTS);
        defer want.deinit(a);
        try Replay.expectSame(&want, &got);
        try std.testing.expectEqualStrings("is 42.", got.text.items);
        try std.testing.expectEqual(@as(usize, 0), got.thinking.items.len);
    }
}

test "issue #437: a list chunk's content comes before its usage and before the tool calls it finishes" {
    const a = std.testing.allocator;
    const sse =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":\"t1\"}]},{\"type\":\"text\",\"text\":\"\"},{\"type\":\"text\",\"text\":\"a1\"},{\"type\":\"thinking\",\"thinking\":[]},{\"type\":\"text\",\"text\":\"a2\"}],\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"get_time\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":2}}\n\n" ++
        "data: [DONE]\n\n";
    var got = try replaySse(a, "mistral-large-4-0", .chat_completions, sse);
    defer got.deinit(a);
    try std.testing.expectEqualSlices(
        std.meta.Tag(StreamEvent),
        &.{ .thinking, .text, .text, .usage, .tool_use_start },
        got.kinds.items,
    );
    try std.testing.expectEqualStrings("t1", got.thinking.items);
    try std.testing.expectEqualStrings("a1a2", got.text.items);
    try std.testing.expectEqual(@as(usize, 1), got.tools.items.len);
    try std.testing.expectEqualStrings("get_time", got.tools.items[0].name);
    try std.testing.expectEqual(StopReason.tool_use, got.stop);
}

test "issue #437: queued list events still owned at teardown are freed" {
    const a = std.testing.allocator;
    var stream = OpenAIStream{
        .allocator = a,
        .model = "mistral-medium-3-5",
        .dialect = dialect_mod.dialectFor(.openai, "mistral-medium-3-5"),
        .content_chunks = .read_and_echo,
        .request = undefined,
        .response = undefined,
        .id = .{ .bytes = .{0} ** 12 },
        .credential = null,
    };
    defer stream.releaseParseState();
    var body = std.Io.Reader.fixed(MISTRAL_REASONING_SSE);
    stream.reader = &body;
    // Take the first chunk's event and the first of the second chunk's; the
    // second chunk's other text part stays queued.
    for (0..2) |_| {
        const ev = (try stream.next()).?;
        switch (ev) {
            .text, .thinking => |t| a.free(t),
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(stream.content_q.items.len > stream.content_pos);
}

test "issue #437: Mistral reasoning models send thinking back as ThinkChunks, in order, only when there is some" {
    const a = std.testing.allocator;
    const with = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "what time" }} },
        .{ .role = .assistant, .content = &[_]types.ApiContent{
            .{ .thinking = "need \"the\" clock" },
            .{ .text = "checking" },
            .{ .tool_use = .{ .id = "call_1", .name = "get_time", .input = "{}" } },
        } },
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .tool_result = .{ .tool_use_id = "call_1", .content = "42" } }} },
        .{ .role = .assistant, .content = &[_]types.ApiContent{ .{ .thinking = "" }, .{ .text = "it is 42" } } },
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "thanks" }} },
    };
    inline for (.{ "mistral-medium-3-5", "mistral-small-2603", "mistral-large-4-0", "magistral-medium-2509" }) |model| {
        const body = try serializeOpenAIRequest(a, model, &with, "sys", null, null, null);
        defer a.free(body);
        try std.testing.expect(std.mem.indexOf(
            u8,
            body,
            "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":\"need \\\"the\\\" clock\"}]},{\"type\":\"text\",\"text\":\"checking\"}],\"tool_calls\":[{\"id\":\"call_1\",",
        ) != null);
        // An empty thinking block is not reasoning: that message stays a string.
        try std.testing.expect(std.mem.indexOf(u8, body, "{\"role\":\"assistant\",\"content\":\"it is 42\"}") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "reasoning_content") == null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\"type\":\"thinking\""));
    }
    // Thinking and a tool call with no answer text: the list holds the ThinkChunk alone.
    const tool_only = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "what time" }} },
        .{ .role = .assistant, .content = &[_]types.ApiContent{
            .{ .thinking = "t" },
            .{ .text = "" },
            .{ .tool_use = .{ .id = "call_1", .name = "get_time", .input = "{}" } },
        } },
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .tool_result = .{ .tool_use_id = "call_1", .content = "42" } }} },
    };
    const body = try serializeOpenAIRequest(a, "mistral-large-4-0", &tool_only, null, null, null, null);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(
        u8,
        body,
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":\"t\"}]}],\"tool_calls\":[",
    ) != null);
}

test "issue #437: Mistral models without documented reasoning, and every other dialect, send no ThinkChunk" {
    const a = std.testing.allocator;
    const with = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "hi" }} },
        .{ .role = .assistant, .content = &[_]types.ApiContent{ .{ .thinking = "secret" }, .{ .text = "hello" } } },
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "again" }} },
    };
    const without = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "hi" }} },
        .{ .role = .assistant, .content = &[_]types.ApiContent{.{ .text = "hello" }} },
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "again" }} },
    };
    inline for (.{ "mistral-large-latest", "mistral-large", "open-mistral-nemo", "gpt-4o", "glm-5.2", "qwen3-235b-a22b", "minimax-m2.5" }) |model| {
        const got = try serializeOpenAIRequest(a, model, &with, "sys", null, .high, null);
        defer a.free(got);
        const want = try serializeOpenAIRequest(a, model, &without, "sys", null, .high, null);
        defer a.free(want);
        try std.testing.expectEqualStrings(want, got);
    }
}

test "OpenAI direct and compat fallback omit reasoning fields for minimal while keeping low" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "hi" }} },
    };
    const native = dialect_mod.Resolver.builtin().resolve(.openai, null, "gpt-5");

    const chat_none = try serializeOpenAIRequest(a, "custom-compat-model", &msgs, null, null, .none, null);
    defer a.free(chat_none);
    const chat_minimal = try serializeOpenAIRequest(a, "custom-compat-model", &msgs, null, null, .minimal, null);
    defer a.free(chat_minimal);
    const chat_low = try serializeOpenAIRequest(a, "custom-compat-model", &msgs, null, null, .low, null);
    defer a.free(chat_low);
    try std.testing.expectEqualStrings(chat_none, chat_minimal);
    try std.testing.expect(std.mem.indexOf(u8, chat_minimal, "\"reasoning_effort\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, chat_low, "\"reasoning_effort\":\"low\"") != null);

    const resp_none = try serializeOpenAIResponsesRequest(a, "gpt-5", &msgs, null, null, .{ .reasoning_effort = .none }, native);
    defer a.free(resp_none);
    const resp_minimal = try serializeOpenAIResponsesRequest(a, "gpt-5", &msgs, null, null, .{ .reasoning_effort = .minimal }, native);
    defer a.free(resp_minimal);
    const resp_low = try serializeOpenAIResponsesRequest(a, "gpt-5", &msgs, null, null, .{ .reasoning_effort = .low }, native);
    defer a.free(resp_low);
    try std.testing.expectEqualStrings(resp_none, resp_minimal);
    try std.testing.expect(std.mem.indexOf(u8, resp_minimal, "\"reasoning\":") == null);
    try std.testing.expect(std.mem.indexOf(u8, resp_low, "\"reasoning\":{\"effort\":\"low\"}") != null);
}

test "OpenAIClient setReasoningEffort syncs overrides.reasoning_effort across none and null" {
    const a = std.testing.allocator;
    var io_rt = @import("platform").signal.threadedIo(a, .{});
    defer io_rt.deinit();
    var client = OpenAIClient.init(a, io_rt.io(), "sk-loopback-test-only", "glm-5.3-flash", "http://127.0.0.1:1/v1");
    defer client.deinit();
    const provider = client.provider();
    try provider.setReasoningEffort(.high);
    const mirrored = provider.requestOverrides();
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .high), mirrored.reasoning_effort);
    try provider.setRequestOverrides(mirrored);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .high), client.overrides.reasoning_effort);
    try provider.setReasoningEffort(.none);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .none), client.reasoning_effort);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .none), client.overrides.reasoning_effort);
    try provider.setReasoningEffort(null);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), client.reasoning_effort);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), client.overrides.reasoning_effort);
}

test "OpenAIClient: aborting during stalled DNS resolution returns Aborted promptly for chat_completions and responses" {
    const platform = @import("platform");
    const util_time = @import("metacodes-base").util.time;
    const a = std.testing.allocator;

    for ([_]struct { protocol: types.OpenAIProtocol, url: []const u8 }{
        .{ .protocol = .chat_completions, .url = "http://stalled.localhost/v1/chat/completions" },
        .{ .protocol = .responses, .url = "http://stalled.localhost/v1/responses" },
    }) |case| {
        var stalled = platform.test_support.StalledNameLookup.install();
        defer stalled.remove();

        var io_rt = platform.signal.threadedIo(a, .{});
        defer io_rt.deinit();
        var client = OpenAIClient.init(a, io_rt.io(), "sk-loopback-test-only", "gpt-4o", case.url);
        defer client.deinit();
        client.protocol = case.protocol;

        var err_capture: model_error.Capture = .{};
        const err_scope = model_error.Scope.enter(&err_capture);
        defer err_scope.exit();
        var abort = AbortSignal.init();
        const Aborter = struct {
            stalled: *const platform.test_support.StalledNameLookup,
            abort: *AbortSignal,
            io: std.Io,
            abort_sent_ms: std.atomic.Value(i64) = .init(0),
            called: std.atomic.Value(bool) = .init(false),

            fn run(ctx: *@This()) void {
                ctx.stalled.awaitAsked(ctx.io, 1) catch return;
                ctx.abort_sent_ms.store(util_time.nowMs(), .release);
                ctx.called.store(true, .release);
                ctx.abort.abort(.user_interrupt);
            }
        };
        var aborter = Aborter{ .stalled = &stalled, .abort = &abort, .io = io_rt.io() };
        const thread = try std.Thread.spawn(.{}, Aborter.run, .{&aborter});

        const msgs = [_]types.ApiMessage{
            .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "hi" }} },
        };
        try std.testing.expectError(
            error.Aborted,
            client.provider().sendStreamRetry(&msgs, null, null, &abort, null, null, 3, 10, null, ""),
        );
        const ended_ms = util_time.nowMs();
        thread.join();
        try std.testing.expect(aborter.called.load(.acquire));
        try std.testing.expect(ended_ms - aborter.abort_sent_ms.load(.acquire) < 500);
        try std.testing.expectEqual(@as(u32, 1), stalled.asked());
        try std.testing.expect(!err_capture.has_failure);

        stalled.release();
        var waited_ms: u32 = 0;
        while (name_lookup.inFlight() != 0) : (waited_ms += 5) {
            if (waited_ms >= 10_000) return error.TestUnexpectedResult;
            try io_rt.io().sleep(.fromMilliseconds(5), .awake);
        }
    }
}

test "DeepSeek and Kimi serialize empty reasoning_content on assistant tool_calls without thinking" {
    const a = std.testing.allocator;
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "check file" }} },
        .{ .role = .assistant, .content = &[_]types.ApiContent{
            .{ .tool_use = .{ .id = "call_1", .name = "Read", .input = "{\"path\":\"a.zig\"}" } },
        } },
        .{ .role = .user, .content = &[_]types.ApiContent{
            .{ .tool_result = .{ .tool_use_id = "call_1", .content = "ok" } },
        } },
        .{ .role = .assistant, .content = &[_]types.ApiContent{.{ .text = "done" }} },
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "next" }} },
    };
    inline for (.{ "deepseek-reasoner", "kimi-k2.5" }) |model| {
        const body = try serializeOpenAIRequest(a, model, &msgs, null, null, null, null);
        defer a.free(body);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_content\":\"\",\"tool_calls\":[{\"id\":\"call_1\"") != null);
        // Plain assistant text message without tool_use still omits empty reasoning_content.
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\"reasoning_content\":"));
    }
}

const DONE_LINE = "data: [DONE]\n\n";
const STOP_CHUNK = "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++ DONE_LINE;

const FragmentWire = struct {
    model: []const u8,
    protocol: types.OpenAIProtocol = .chat_completions,
    before: []const u8,
    after: []const u8,
    end: []const u8 = STOP_CHUNK,
    thinking: bool = false,

    fn split(self: FragmentWire, a: std.mem.Allocator, raw: []const u8, cut: usize) ![]u8 {
        return std.mem.concat(a, u8, &.{ "data: ", self.before, raw[0..cut], self.after, "\n\ndata: ", self.before, raw[cut..], self.after, "\n\n", self.end });
    }
};

const COMPLETED = "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"usage\":{\"input_tokens\":3,\"output_tokens\":4}}}\n\n";
const FRAGMENT_WIRES = [_]FragmentWire{
    .{ .model = "gpt-4o", .before = "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"", .after = "\"}}]}" },
    .{ .model = "deepseek-reasoner", .before = "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"", .after = "\"}}]}", .thinking = true },
    .{ .model = "magistral-medium-latest", .before = "{\"choices\":[{\"index\":0,\"delta\":{\"content\":[{\"type\":\"text\",\"text\":\"", .after = "\"}]}}]}" },
    .{ .model = "magistral-medium-latest", .before = "{\"choices\":[{\"index\":0,\"delta\":{\"content\":[{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":\"", .after = "\"}]}]}}]}", .thinking = true },
    .{ .model = "gpt-5", .protocol = .responses, .before = "{\"type\":\"response.output_text.delta\",\"delta\":\"", .after = "\"}", .end = COMPLETED },
};

fn cutsAnEscape(part: []const u8) bool {
    var run: usize = 0;
    while (run < part.len and part[part.len - 1 - run] == '\\') run += 1;
    return run % 2 == 1;
}

test "OpenAIStream: a surrogate pair cut at any byte arrives whole on every text and thinking wire" {
    const a = std.testing.allocator;
    const raw = "a\\n\\uD83D\\uDE00\\\\b";
    for (FRAGMENT_WIRES) |wire| {
        for (1..raw.len) |cut| {
            if (cutsAnEscape(raw[0..cut])) continue;
            const sse = try wire.split(a, raw, cut);
            defer a.free(sse);
            var got = try replaySse(a, wire.model, wire.protocol, sse);
            defer got.deinit(a);
            try std.testing.expectEqualStrings("a\n\u{1F600}\\b", if (wire.thinking) got.thinking.items else got.text.items);
        }
        const lone = try wire.split(a, "x\\uD83D", 1);
        defer a.free(lone);
        var got = try replaySse(a, wire.model, wire.protocol, lone);
        defer got.deinit(a);
        try std.testing.expectEqualStrings("x\u{FFFD}", if (wire.thinking) got.thinking.items else got.text.items);
        try std.testing.expectEqual(StreamEvent.done, got.kinds.items[got.kinds.items.len - 1]);
    }
}

test "OpenAIStream: a held high surrogate leaves before usage, the other kind and the tool calls" {
    const a = std.testing.allocator;
    var switched = try replaySse(a, "deepseek-reasoner", .chat_completions, "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"\\uD83D\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"y\\uD83D\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"Read\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":2}}\n\n" ++ DONE_LINE);
    defer switched.deinit(a);
    try std.testing.expectEqualStrings("\u{FFFD}", switched.thinking.items);
    try std.testing.expectEqualStrings("y\u{FFFD}", switched.text.items);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .thinking, .text, .text, .usage, .tool_use_start }, switched.kinds.items);

    var ended = try replaySse(a, "gpt-5", .responses, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"\\uD83D\"}\n\n" ++ COMPLETED);
    defer ended.deinit(a);
    try std.testing.expectEqualStrings("\u{FFFD}", ended.text.items);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .usage, .done }, ended.kinds.items);
}

test "OpenAIStream: a surrogate pair cut inside a refusal reaches the model error whole" {
    const a = std.testing.allocator;
    var capture: model_error.Capture = .{};
    const scope = model_error.Scope.enter(&capture);
    defer scope.exit();
    var got = try replaySse(a, "gpt-5", .responses, "data: {\"type\":\"response.refusal.delta\",\"delta\":\"no \\uD83D\"}\n\n" ++
        "data: {\"type\":\"response.refusal.delta\",\"delta\":\"\\uDE00\"}\n\n" ++ COMPLETED);
    defer got.deinit(a);
    var detail: model_error.Detail = .{};
    capture.finish(&detail);
    try std.testing.expectEqualStrings("no \u{1F600}", detail.view().message);
}

const PRETTY_CHAT = "data: {\ndata:   \"id\": \"c\",\ndata:   \"choices\": [\ndata:     {\ndata:       \"index\": 0,\ndata:       \"delta\": {\ndata:         \"reasoning_content\": \"t\",\ndata:         \"content\": \"hi ]\",\ndata:         \"tool_calls\": [\ndata:           {\ndata:             \"index\": 0,\ndata:             \"id\": \"c0\",\ndata:             \"function\": {\ndata:               \"name\": \"Read\",\ndata:               \"arguments\": \"{\\\"p\\\":1}\"\ndata:             }\ndata:           }\ndata:         ]\ndata:       },\ndata:       \"finish_reason\": \"tool_calls\"\ndata:     }\ndata:   ],\ndata:   \"usage\": {\ndata:     \"prompt_tokens\": 10,\ndata:     \"completion_tokens\": 5\ndata:   }\ndata: }\n\n" ++ DONE_LINE;
const PRETTY_RESPONSES = "event: response.output_text.delta\ndata: {\ndata:   \"type\": \"response.output_text.delta\",\n: keep-alive\ndata:   \"delta\": \"hi ]\"\ndata: }\n\n" ++
    "data: {\ndata:   \"type\": \"response.completed\",\ndata:   \"response\": {\ndata:     \"id\": \"r\",\ndata:     \"usage\": {\ndata:       \"input_tokens\": 3,\ndata:       \"output_tokens\": 4\ndata:     }\ndata:   }\ndata: }";

test "OpenAIStream: pretty-printed events over several data lines read like single-line ones" {
    const a = std.testing.allocator;
    var chat = try replaySse(a, "deepseek-reasoner", .chat_completions, PRETTY_CHAT);
    defer chat.deinit(a);
    try std.testing.expectEqualStrings("t", chat.thinking.items);
    try std.testing.expectEqualStrings("hi ]", chat.text.items);
    try std.testing.expectEqualStrings("{\"p\":1}", chat.tools.items[0].input);
    try std.testing.expectEqual(StopReason.tool_use, chat.stop);
    try std.testing.expectEqual(@as(u64, 5), chat.usages.items[0].output_tokens);

    var responses = try replaySse(a, "gpt-5", .responses, PRETTY_RESPONSES);
    defer responses.deinit(a);
    try std.testing.expectEqualStrings("hi ]", responses.text.items);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{ .text, .usage, .done }, responses.kinds.items);

    try std.testing.expectError(error.StreamIncomplete, replaySse(a, "gpt-4o", .chat_completions, "data: {\ndata: \"choices\":[{\"finish_reason\":\"stop\",\ndata: \"delta\":{"));
}

test "OpenAIStream: a filtered or cancelled answer flushes no half-built tool call" {
    const a = std.testing.allocator;
    var chat = try replaySse(a, "gpt-4o", .chat_completions, "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"Read\",\"arguments\":\"{\\\"p\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"content_filter\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":2}}\n\n" ++ DONE_LINE);
    defer chat.deinit(a);
    try std.testing.expectEqual(StopReason.content_filtered, chat.stop);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{.usage}, chat.kinds.items);

    var responses = try replaySse(a, "gpt-5", .responses, "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"Read\"}}\n\n" ++
        "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{\\\"p\"}\n\n" ++
        "data: {\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"content_filter\"}}}\n\n");
    defer responses.deinit(a);
    try std.testing.expectEqual(StopReason.content_filtered, responses.stop);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{.done}, responses.kinds.items);
}

test "OpenAIStream: a choice that carries message instead of delta is read once" {
    const a = std.testing.allocator;
    const whole = "data: {\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"whole\"},\"finish_reason\":\"stop\"}]}\n\n" ++ DONE_LINE;
    var only = try replaySse(a, "gpt-4o", .chat_completions, whole);
    defer only.deinit(a);
    try std.testing.expectEqualStrings("whole", only.text.items);
    var repeated = try replaySse(a, "gpt-4o", .chat_completions, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"whole\"}}]}\n\n" ++ whole);
    defer repeated.deinit(a);
    try std.testing.expectEqualStrings("whole", repeated.text.items);
    var tools = try replaySse(a, "gpt-4o", .chat_completions, "data: {\"choices\":[{\"index\":0,\"message\":{\"content\":null,\"tool_calls\":[{\"id\":\"a\",\"function\":{\"name\":\"Read\",\"arguments\":\"{}\"}},{\"id\":\"b\",\"function\":{\"name\":\"Glob\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++ DONE_LINE);
    defer tools.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), tools.tools.items.len);
    try std.testing.expectEqualStrings("Read", tools.tools.items[0].name);
    try std.testing.expectEqualStrings("Glob", tools.tools.items[1].name);
}

test "OpenAIStream: allocation failures anywhere in a joined, held or refused stream never leak" {
    const Case = struct { model: []const u8, protocol: types.OpenAIProtocol, sse: []const u8 };
    for ([_]Case{
        .{ .model = "deepseek-reasoner", .protocol = .chat_completions, .sse = "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"t\\uD83D\",\"content\":\"b\\uD83D\"}}]}\n\n" ++ PRETTY_CHAT },
        .{ .model = "gpt-5", .protocol = .responses, .sse = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"x\\uD83D\"}\n\n" ++ PRETTY_RESPONSES },
        .{ .model = "gpt-4o", .protocol = .chat_completions, .sse = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"p\\uD83D\",\"refusal\":\"no\\uD83D\"}}]}\n\n" ++ STOP_CHUNK },
    }) |case| {
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            const a = failing.allocator();
            if (replaySse(a, case.model, case.protocol, case.sse)) |replayed| {
                var got = replayed;
                got.deinit(a);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            if (!failing.has_induced_failure) break;
        }
    }
}

test "OpenAIStream: a dialect without a raw thinking reader still marks the answer as started" {
    const a = std.testing.allocator;
    var dialect = dialect_mod.dialectFor(.openai, "deepseek-reasoner");
    dialect.rawThinkingDeltaFn = null;
    var stream = OpenAIStream{
        .allocator = a,
        .model = "deepseek-reasoner",
        .dialect = dialect,
        .content_chunks = .none,
        .request = undefined,
        .response = undefined,
        .id = .{ .bytes = .{0} ** 12 },
        .credential = null,
    };
    defer stream.releaseParseState();
    var body = std.Io.Reader.fixed("data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"t\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"message\":{\"reasoning_content\":\"t\"},\"finish_reason\":\"stop\"}]}\n\n" ++ DONE_LINE);
    stream.reader = &body;
    const first = (try stream.next()).?;
    defer a.free(first.thinking);
    try std.testing.expectEqualStrings("t", first.thinking);
    try std.testing.expectEqual(StreamEvent.done, (try stream.next()).?);
}

const DetailsRead = struct {
    kinds: std.ArrayList(std.meta.Tag(StreamEvent)) = .empty,
    item: ?[]u8 = null,

    fn read(a: std.mem.Allocator, sse: []const u8) !DetailsRead {
        const model = "anthropic/claude-sonnet-4.6";
        const dialect = @import("dialects/openrouter.zig").dialect(.openai, model).?;
        var stream = OpenAIStream{
            .allocator = a,
            .model = model,
            .dialect = dialect,
            .content_chunks = .none,
            .request = undefined,
            .response = undefined,
            .id = .{ .bytes = .{0} ** 12 },
            .credential = null,
            .reasoning_details = .init(a, @splat('a')),
        };
        defer stream.releaseParseState();
        var body = std.Io.Reader.fixed(sse);
        stream.reader = &body;
        var out: DetailsRead = .{};
        errdefer out.deinit(a);
        while (try stream.next()) |ev| {
            defer switch (ev) {
                .text, .thinking, .reasoning_item => |bytes| a.free(bytes),
                .tool_use_start => |call| {
                    a.free(call.id);
                    a.free(call.name);
                    a.free(call.input_json);
                },
                else => {},
            };
            try out.kinds.append(a, std.meta.activeTag(ev));
            if (ev != .reasoning_item) continue;
            try std.testing.expect(out.item == null);
            out.item = try a.dupe(u8, ev.reasoning_item);
        }
        return out;
    }

    fn deinit(self: *DetailsRead, a: std.mem.Allocator) void {
        self.kinds.deinit(a);
        if (self.item) |item| a.free(item);
    }
};

const DETAILS_TOOL_TURN = "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\"a\\uD83D\",\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"a\\uD83D\",\"index\":0}]}}]}\n\n" ++
    "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\"\\uDE00\\uD83D\",\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"\\uDE00\\uD83D\",\"signature\":\"SIG\",\"index\":0}]}}]}\n\n" ++
    "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"x\\uD83D\"}}]}\n\n" ++
    "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"Read\",\"arguments\":\"{}\"}}]}}]}\n\n";

fn finishWith(comptime reason: []const u8) []const u8 {
    return "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"" ++ reason ++ "\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":2}}\n\n" ++ DONE_LINE;
}

test "reasoning_details: held half escapes leave before the item, and the item before the tool call" {
    const a = std.testing.allocator;
    var got = try DetailsRead.read(a, DETAILS_TOOL_TURN ++ comptime finishWith("tool_calls"));
    defer got.deinit(a);
    try std.testing.expectEqualSlices(std.meta.Tag(StreamEvent), &.{
        .thinking, .thinking, .thinking, .text, .text, .usage, .reasoning_item, .tool_use_start,
    }, got.kinds.items);
    try std.testing.expect(std.mem.indexOf(u8, got.item.?, "\"text\":\"a\\uD83D\\uDE00\\uD83D\"") != null);
}

test "reasoning_details: a filtered or refused answer keeps the item back" {
    const a = std.testing.allocator;
    const refused = "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"X\"}],\"refusal\":\"no\"}}]}\n\n" ++ comptime finishWith("stop");
    for ([_][]const u8{ DETAILS_TOOL_TURN ++ comptime finishWith("content_filter"), refused }) |wire| {
        var got = try DetailsRead.read(a, wire);
        defer got.deinit(a);
        try std.testing.expect(got.item == null);
        try std.testing.expect(std.mem.indexOfScalar(std.meta.Tag(StreamEvent), got.kinds.items, .tool_use_start) == null);
    }
}

test "reasoning_details: allocation failures across held escapes and the item never leak" {
    for ([_][]const u8{ DETAILS_TOOL_TURN ++ comptime finishWith("tool_calls"), DETAILS_TOOL_TURN ++ comptime finishWith("content_filter") }) |wire| {
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
            const a = failing.allocator();
            if (DetailsRead.read(a, wire)) |read| {
                var got = read;
                got.deinit(a);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            if (!failing.has_induced_failure) break;
        }
    }
}

test "chat finish reasons outside the OpenAI set map to a known stop or a provider failure" {
    const a = std.testing.allocator;
    const half = "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"Write\",\"arguments\":\"{\\\"file_path\\\":\\\"a\\\"\"}}]}}]}\n\n";
    const tail = "\"}]}\n\ndata: [DONE]\n\n";
    const finish = "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"";

    inline for (.{
        .{ "insufficient_system_resource", error.ServiceUnavailable, model_error.Category.overloaded, model_error.Retry.retryable },
        .{ "aborted", error.ApiError, model_error.Category.server_error, model_error.Retry.retryable },
        .{ "network_error", error.ApiError, model_error.Category.server_error, model_error.Retry.retryable },
        .{ "error", error.ApiError, model_error.Category.unknown, model_error.Retry.unknown },
    }) |case| {
        var capture: model_error.Capture = .{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        try std.testing.expectError(case[1], replaySse(a, "deepseek-reasoner", .chat_completions, half ++ finish ++ case[0] ++ tail));
        var detail: model_error.Detail = .{};
        capture.finish(&detail);
        try std.testing.expectEqualStrings(case[0], detail.view().code.?);
        try std.testing.expectEqual(case[2], detail.category);
        try std.testing.expectEqual(case[3], detail.retry);
    }

    inline for (.{
        .{ "tool_use", StopReason.tool_use },
        .{ "end_turn", StopReason.end_turn },
        .{ "max_tokens", StopReason.max_tokens },
        .{ "refusal", StopReason.refusal },
        .{ "model_context_window_exceeded", StopReason.context_window_exceeded },
        .{ "model_length", StopReason.context_window_exceeded },
        .{ "sensitive", StopReason.content_filtered },
        .{ "future_finish_reason", StopReason.unknown },
    }) |case| {
        var capture: model_error.Capture = .{};
        const scope = model_error.Scope.enter(&capture);
        defer scope.exit();
        var got = try replaySse(a, "mistral-large-latest", .chat_completions, finish ++ case[0] ++ tail);
        defer got.deinit(a);
        try std.testing.expectEqual(case[1], got.stop);
        try std.testing.expectEqual(case[1].isAbnormalTerminal(), capture.has_failure);
        if (case[1] == .context_window_exceeded) try std.testing.expectEqual(model_error.Category.context_window, capture.failure.category);
    }
}

fn replayInterruptedAnswer(a: std.mem.Allocator) !void {
    var got = replaySse(a, "deepseek-reasoner", .chat_completions, "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"think\",\"content\":\"text\"},\"finish_reason\":\"aborted\"}]}\n\n") catch |err| {
        if (err == error.ApiError) return;
        return err;
    };
    got.deinit(a);
    return error.TestUnexpectedResult;
}

test "an interrupted chat answer releases everything it queued when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, replayInterruptedAnswer, .{});
}

test "serializeOpenAIRequest synthesizes items for external array schemas and preserves complete schemas" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const msgs = [_]types.ApiMessage{
        .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "hi" }} },
    };
    const missing_props = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"tags\":{\"type\":\"array\"},\"matrix\":{\"type\":\"array\",\"items\":{\"type\":\"array\"}}}",
        .{},
    )).object;
    const tools = [_]json_mod.ToolDefinition{.{
        .name = "ext_tool",
        .description = "external",
        .input_schema = .{ .type = "object", .properties = missing_props },
    }};
    const body = try serializeOpenAIRequest(std.testing.allocator, "gemini-2.5-pro", &msgs, null, &tools, null, null);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tags\":{\"type\":\"array\",\"items\":{}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"matrix\":{\"type\":\"array\",\"items\":{\"type\":\"array\",\"items\":{}}}") != null);

    const complete_props = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"tags\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}",
        .{},
    )).object;
    const complete_tools = [_]json_mod.ToolDefinition{.{
        .name = "ext_tool",
        .description = "external",
        .input_schema = .{ .type = "object", .properties = complete_props },
    }};
    const complete_body = try serializeOpenAIRequest(std.testing.allocator, "gemini-2.5-pro", &msgs, null, &complete_tools, null, null);
    defer std.testing.allocator.free(complete_body);
    try std.testing.expect(std.mem.indexOf(u8, complete_body, "\"properties\":{\"tags\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}") != null);
}

test "OpenAIStream: Chat and Responses map all four context-window stop reasons and drop half-built tool calls" {
    const a = std.testing.allocator;
    const reasons = [_][]const u8{
        "model_length",
        "context_window_exceeded",
        "model_context_window_exceeded",
        "max_input_tokens",
    };

    for (reasons) |reason| {
        {
            var capture: model_error.Capture = .{};
            const scope = model_error.Scope.enter(&capture);
            defer scope.exit();
            const chat_sse = try std.fmt.allocPrint(
                a,
                "data: {{\"choices\":[{{\"index\":0,\"delta\":{{\"content\":\"half \",\"tool_calls\":[{{\"index\":0,\"id\":\"c_half\",\"function\":{{\"name\":\"Read\",\"arguments\":\"{{\\\"file_path\\\":\"}}}}]}}}}]}}\n\n" ++
                    "data: {{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"{s}\"}}],\"usage\":{{\"prompt_tokens\":900,\"completion_tokens\":25}}}}\n\n" ++
                    DONE_LINE,
                .{reason},
            );
            defer a.free(chat_sse);
            var chat = try replaySse(a, "gpt-4o", .chat_completions, chat_sse);
            defer chat.deinit(a);
            try std.testing.expectEqualStrings("half ", chat.text.items);
            try std.testing.expectEqual(@as(usize, 0), chat.tools.items.len);
            try std.testing.expectEqual(StopReason.context_window_exceeded, chat.stop);
            try std.testing.expect(capture.has_failure);
            try std.testing.expectEqual(model_error.Category.context_window, capture.failure.category);
        }
        {
            var capture: model_error.Capture = .{};
            const scope = model_error.Scope.enter(&capture);
            defer scope.exit();
            const resp_sse = try std.fmt.allocPrint(
                a,
                "data: {{\"type\":\"response.output_text.delta\",\"delta\":\"half \"}}\n\n" ++
                    "data: {{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{{\"type\":\"function_call\",\"call_id\":\"c_half\",\"name\":\"Read\"}}}}\n\n" ++
                    "data: {{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{{\\\"file_path\\\":\"}}\n\n" ++
                    "data: {{\"type\":\"response.incomplete\",\"response\":{{\"incomplete_details\":{{\"reason\":\"{s}\"}},\"usage\":{{\"input_tokens\":900,\"output_tokens\":25}}}}}}\n\n",
                .{reason},
            );
            defer a.free(resp_sse);
            var resp = try replaySse(a, "gpt-5", .responses, resp_sse);
            defer resp.deinit(a);
            try std.testing.expectEqualStrings("half ", resp.text.items);
            try std.testing.expectEqual(@as(usize, 0), resp.tools.items.len);
            try std.testing.expectEqual(StopReason.context_window_exceeded, resp.stop);
            try std.testing.expect(capture.has_failure);
            try std.testing.expectEqual(model_error.Category.context_window, capture.failure.category);
        }
    }
}

test "OpenAIStream: Chat and Responses mid-stream context-window error frames raise ContextWindowExceeded with parsed numbers" {
    const a = std.testing.allocator;

    {
        var stream = OpenAIStream{
            .allocator = a,
            .model = "gpt-4o",
            .dialect = dialect_mod.dialectFor(.openai, "gpt-4o"),
            .content_chunks = .none,
            .protocol = .chat_completions,
            .request = undefined,
            .response = undefined,
            .id = .{ .bytes = .{0} ** 12 },
            .credential = null,
        };
        defer stream.releaseParseState();
        var body = std.Io.Reader.fixed(
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"half\"}}]}\n\n" ++
                "data: {\"error\":{\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\",\"message\":\"This model's maximum context length is 128000 tokens. However, you requested 131000 tokens (120000 in the messages, 11000 in the completion).\"}}\n\n",
        );
        stream.reader = &body;
        const h = stream.handle();
        const first = (try h.next()).?;
        defer a.free(first.text);
        try std.testing.expectEqualStrings("half", first.text);
        try std.testing.expectError(error.ContextWindowExceeded, h.next());
        const nums = h.contextWindowNumbers();
        try std.testing.expectEqual(@as(?u64, 128_000), nums.total_limit);
        try std.testing.expectEqual(@as(?u64, 120_000), nums.input_actual);
        try std.testing.expectEqual(@as(?u64, 11_000), nums.completion);
    }

    {
        var stream = OpenAIStream{
            .allocator = a,
            .model = "gpt-5",
            .dialect = dialect_mod.dialectFor(.openai, "gpt-5"),
            .content_chunks = .none,
            .protocol = .responses,
            .request = undefined,
            .response = undefined,
            .id = .{ .bytes = .{0} ** 12 },
            .credential = null,
        };
        defer stream.releaseParseState();
        var body = std.Io.Reader.fixed(
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"half\"}\n\n" ++
                "data: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Input exceeds the context limit (150000 tokens).\"}}}\n\n",
        );
        stream.reader = &body;
        const h = stream.handle();
        const first = (try h.next()).?;
        defer a.free(first.text);
        try std.testing.expectEqualStrings("half", first.text);
        try std.testing.expectError(error.ContextWindowExceeded, h.next());
        const nums = h.contextWindowNumbers();
        try std.testing.expectEqual(@as(?u64, 150_000), nums.unspecified_limit);
    }

    {
        var stream = OpenAIStream{
            .allocator = a,
            .model = "gpt-4o",
            .dialect = dialect_mod.dialectFor(.openai, "gpt-4o"),
            .content_chunks = .none,
            .protocol = .chat_completions,
            .request = undefined,
            .response = undefined,
            .id = .{ .bytes = .{0} ** 12 },
            .credential = null,
        };
        defer stream.releaseParseState();
        var body = std.Io.Reader.fixed("data: {\"error\":{\"type\":\"server_error\",\"message\":\"internal failure\"}}\n\n");
        stream.reader = &body;
        try std.testing.expectError(error.ApiError, stream.handle().next());
    }
}

test "serializeOpenAIRequest and Responses replace over-deep tool_use arguments deterministically while preserving pairing" {
    const a = std.testing.allocator;
    const jd = @import("metacodes-base").util.json_depth;
    const expected_omitted = "{\"_omitted\":\"Original tool arguments were omitted because they exceeded the maximum JSON nesting depth (100 levels).\"}";
    const quoted_omitted = try std.json.Stringify.valueAlloc(a, expected_omitted, .{});
    defer a.free(quoted_omitted);
    const expected_chat_call = try std.mem.concat(a, u8, &.{
        "{\"id\":\"tu_deep\",\"type\":\"function\",\"function\":{\"name\":\"Bash\",\"arguments\":",
        quoted_omitted,
        "}}",
    });
    defer a.free(expected_chat_call);
    const expected_resp_call = try std.mem.concat(a, u8, &.{
        "{\"type\":\"function_call\",\"call_id\":\"tu_deep\",\"name\":\"Bash\",\"arguments\":",
        quoted_omitted,
        "}",
    });
    defer a.free(expected_resp_call);

    for ([_]usize{ jd.max_depth, 300 }) |inner_levels| {
        const deep = try jd.nested(a, "{\"x\":", inner_levels, "}");
        defer a.free(deep);
        const msgs = [_]types.ApiMessage{
            .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "hi" }} },
            .{ .role = .assistant, .content = &[_]types.ApiContent{.{ .tool_use = .{ .id = "tu_deep", .name = "Bash", .input = deep } }} },
            .{ .role = .user, .content = &[_]types.ApiContent{.{ .tool_result = .{ .tool_use_id = "tu_deep", .content = "ArgumentsTooDeep", .is_error = true } }} },
        };

        const chat_1 = try serializeOpenAIRequest(a, "gpt-5", &msgs, null, null, null, null);
        defer a.free(chat_1);
        const chat_2 = try serializeOpenAIRequest(a, "gpt-5", &msgs, null, null, null, null);
        defer a.free(chat_2);
        try std.testing.expectEqualStrings(chat_1, chat_2);
        try std.testing.expect(std.mem.indexOf(u8, chat_1, "[[[[[") == null);
        try std.testing.expect(std.mem.indexOf(u8, chat_1, expected_chat_call) != null);
        try std.testing.expect(std.mem.indexOf(u8, chat_1, "{\"role\":\"tool\",\"tool_call_id\":\"tu_deep\",\"content\":\"ArgumentsTooDeep\"}") != null);

        const resp_1 = try serializeOpenAIResponsesRequest(a, "gpt-5", &msgs, null, null, .{}, dialect_mod.dialectFor(.openai, "gpt-5"));
        defer a.free(resp_1);
        const resp_2 = try serializeOpenAIResponsesRequest(a, "gpt-5", &msgs, null, null, .{}, dialect_mod.dialectFor(.openai, "gpt-5"));
        defer a.free(resp_2);
        try std.testing.expectEqualStrings(resp_1, resp_2);
        try std.testing.expect(std.mem.indexOf(u8, resp_1, "[[[[[") == null);
        try std.testing.expect(std.mem.indexOf(u8, resp_1, expected_resp_call) != null);
        try std.testing.expect(std.mem.indexOf(u8, resp_1, "{\"type\":\"function_call_output\",\"call_id\":\"tu_deep\",\"output\":\"ArgumentsTooDeep\"}") != null);
    }
}

test "serializeOpenAIRequest and Responses prompt-cache zero-byte-drift for normal, string-bracket and at-limit tool arguments" {
    const a = std.testing.allocator;
    const jd = @import("metacodes-base").util.json_depth;
    const at_limit = try jd.nested(a, "{\"x\":", jd.max_depth - 1, "}");
    defer a.free(at_limit);
    const brackets_in_str = "{\"note\":\"" ++ ("[" ** 300) ++ "\"}";
    const cases = [_][]const u8{
        "{}",
        "{\"command\":\"echo hi\",\"env\":{\"A\":\"1\",\"LIST\":[1,2,{\"ok\":true}]}}",
        brackets_in_str,
        at_limit,
    };
    for (cases) |input| {
        var quoted_buf: std.ArrayList(u8) = .empty;
        defer quoted_buf.deinit(a);
        try util_json.serializeString(input, &quoted_buf, a);
        const msgs = [_]types.ApiMessage{
            .{ .role = .user, .content = &[_]types.ApiContent{.{ .text = "hi" }} },
            .{ .role = .assistant, .content = &[_]types.ApiContent{.{ .tool_use = .{ .id = "tu_1", .name = "Bash", .input = input } }} },
            .{ .role = .user, .content = &[_]types.ApiContent{.{ .tool_result = .{ .tool_use_id = "tu_1", .content = "ok" } }} },
        };

        const chat_body = try serializeOpenAIRequest(a, "gpt-5", &msgs, null, null, null, null);
        defer a.free(chat_body);
        const expected_chat = try std.mem.concat(a, u8, &.{
            "{\"model\":\"gpt-5\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"tu_1\",\"type\":\"function\",\"function\":{\"name\":\"Bash\",\"arguments\":",
            quoted_buf.items,
            "}}]},{\"role\":\"tool\",\"tool_call_id\":\"tu_1\",\"content\":\"ok\"}]}",
        });
        defer a.free(expected_chat);
        try std.testing.expectEqualStrings(expected_chat, chat_body);

        const resp_body = try serializeOpenAIResponsesRequest(a, "gpt-5", &msgs, null, null, .{}, dialect_mod.dialectFor(.openai, "gpt-5"));
        defer a.free(resp_body);
        const expected_resp = try std.mem.concat(a, u8, &.{
            "{\"model\":\"gpt-5\",\"stream\":true,\"store\":false,\"input\":[{\"role\":\"user\",\"content\":\"hi\"},{\"type\":\"function_call\",\"call_id\":\"tu_1\",\"name\":\"Bash\",\"arguments\":",
            quoted_buf.items,
            "},{\"type\":\"function_call_output\",\"call_id\":\"tu_1\",\"output\":\"ok\"}]}",
        });
        defer a.free(expected_resp);
        try std.testing.expectEqualStrings(expected_resp, resp_body);
    }
}
