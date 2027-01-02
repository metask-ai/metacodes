const std = @import("std");
const core = @import("core_imports.zig");
const auth = @import("auth.zig");
const offer_catalog = @import("catalog.zig");
const ai = @import("metacodes-ai");
const provider_oauth = ai.provider.oauth;
const Slug = ai.provider.ids.Slug;
const provider_factory = ai.api.provider_factory;

const allocator = std.heap.c_allocator;
const Provider = core.api_provider.Provider;
const RetryReporter = core.api_provider.RetryReporter;
const AgentSession = core.agent_session.AgentSession;
const AbortSignal = core.util_abort.AbortSignal;

pub const UNSUPPORTED_ENDPOINT = "unsupported_endpoint";
const WEB_SEARCH_LOST = " WebSearch is not available there without a search backend; give the session one to search again.";

pub const Notice = struct {
    ctx: *anyopaque,
    publish: *const fn (ctx: *anyopaque, message: []const u8) void,
};

pub const ChatFallback = struct {
    session: *AgentSession,
    base: Provider,
    notice: Notice,
    armed: std.atomic.Value(bool),
    chat: ?provider_factory.OwnedProvider = null,
    chat_url: ?[]u8 = null,
    switched: std.atomic.Value(bool) = .init(false),

    pub fn init(session: *AgentSession, base: Provider, notice: Notice) ChatFallback {
        return .{
            .session = session,
            .base = base,
            .notice = notice,
            .armed = .init(session.metask_ledger and session.provider.kind() == .anthropic),
        };
    }

    pub fn deinit(self: *ChatFallback) void {
        if (self.chat) |*owned| {
            if (owned.openaiClient()) |openai_client| {
                openai_client.external_abort_registry = null;
            }
            owned.deinit();
            self.chat = null;
        }
        if (self.chat_url) |url| {
            allocator.free(url);
            self.chat_url = null;
        }
        self.switched.store(false, .release);
    }

    pub fn movedTo(self: *const ChatFallback) ?[]const u8 {
        if (!self.switched.load(.acquire)) return null;
        return self.chat_url;
    }

    pub fn takeMovedUrl(self: *ChatFallback) ?[]u8 {
        if (!self.switched.load(.acquire)) return null;
        const url = self.chat_url orelse return null;
        self.chat_url = null;
        return url;
    }

    pub fn provider(self: *ChatFallback) Provider {
        return .{
            .ctx = self,
            .host_capabilities = self.base.host_capabilities,
            .modelFn = model,
            .sendStreamFn = sendStream,
            .sendStreamRetryFn = sendStreamRetry,
            .sendFn = send,
            .cancelFn = cancel,
            .maxTokensFn = maxTokens,
            .maxInputTokensFn = maxInputTokens,
            .maxTokensForFn = maxTokensFor,
            .maxInputTokensForFn = maxInputTokensFor,
            .outputReserveForFn = outputReserveFor,
            .reasoningEffortFn = reasoningEffort,
            .supportsFn = supports,
            .supportsForModelFn = supportsForModel,
            .imageInputFn = imageInput,
            .requestIdTextFn = requestIdText,
            .serverRequestIdFn = serverRequestId,
            .httpStatusFn = httpStatus,
            .retryAttemptFn = retryAttempt,
            .lastContextWindowNumbersFn = lastContextWindowNumbers,
            .endpointIdFn = endpointId,
            .waitRegistryFn = waitRegistry,
            .bodyWaitEnabledFn = bodyWaitEnabled,
        };
    }

    fn current(self: *ChatFallback) Provider {
        if (self.switched.load(.acquire)) return self.chat.?.provider();
        return self.base;
    }

    fn reroute(self: *ChatFallback, model_override: ?[]const u8, abort: ?*const AbortSignal) bool {
        if (model_override != null) return false;
        const code = core.api_model_error.failureCode() orelse return false;
        if (!std.mem.eql(u8, code, UNSUPPORTED_ENDPOINT)) return false;
        if (self.armed.cmpxchgStrong(true, false, .acq_rel, .acquire) != null) return false;
        if (abort) |signal| if (signal.isAborted()) return false;
        var failure: auth.Failure = .{ .status = 0, .message = "" };
        const root = auth.resolvedRoot(&failure) catch return false;
        if (!self.signedInCredential(root)) return false;
        const url = chatEndpoint(root, self.session.model) orelse return false;
        var chat = self.session.providerOnEndpoint(.openai, .chat_completions, url) catch {
            allocator.free(url);
            return false;
        };
        if (chat.openaiClient()) |openai_client| {
            openai_client.external_abort_registry = self.base.waitRegistry();
        }
        self.chat = chat;
        self.chat_url = url;
        self.switched.store(true, .release);
        const lost_web_search = self.base.supports(.web_search) and !self.current().supports(.web_search) and offersTool(self.session, "WebSearch");
        const web_search_note = if (lost_web_search) WEB_SEARCH_LOST else "";
        var message_buffer: [768]u8 = undefined;
        const message = std.fmt.bufPrint(&message_buffer, "Metask serves {s} on Chat Completions, not Messages: this session now sends it to Chat Completions.{s}", .{ self.session.model, web_search_note }) catch
            if (lost_web_search)
                "Metask serves this model on Chat Completions, not Messages: this session now sends it to Chat Completions." ++ WEB_SEARCH_LOST
            else
                "Metask serves this model on Chat Completions, not Messages: this session now sends it to Chat Completions.";
        self.notice.publish(self.notice.ctx, message);
        return true;
    }

    fn signedInCredential(self: *ChatFallback, root: []const u8) bool {
        var stored = provider_oauth.Session.initHome(allocator, root, Slug.lit("metask")) catch return false;
        defer stored.deinit();
        if (!(stored.load() catch false)) return false;
        const tokens = stored.tokens orelse return false;
        return self.session.credential.matches(tokens.access_token);
    }

    fn cast(raw: *anyopaque) *ChatFallback {
        return @ptrCast(@alignCast(raw));
    }

    fn model(raw: *anyopaque) []const u8 {
        return cast(raw).current().model();
    }

    fn sendStream(
        raw: *anyopaque,
        messages: []const core.types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const core.json.ToolDefinition,
        abort: ?*const AbortSignal,
        model_override: ?[]const u8,
        tool_choice: ?core.json.ToolChoice,
        user_query: []const u8,
    ) anyerror!core.api_provider.StreamHandle {
        const self = cast(raw);
        return self.current().sendStream(messages, system, tools, abort, model_override, tool_choice, user_query) catch |err| {
            if (!self.reroute(model_override, abort)) return err;
            return self.current().sendStream(messages, system, tools, abort, model_override, tool_choice, user_query);
        };
    }

    const RetryProgress = struct {
        downstream: ?RetryReporter,
        retries: u32 = 0,
        not_sent: u32 = 0,

        fn reporter(self: *RetryProgress) RetryReporter {
            const original = self.downstream;
            return .{
                .state = self,
                .failedFn = failed,
                .beforeAttemptFn = beforeAttempt,
                .failureFn = noteFailure,
                .attempts_before = if (original) |rep| rep.attempts_before else 0,
                .physical_attempts_before = if (original) |rep| @max(rep.physical_attempts_before, rep.attempts_before) else 0,
                .connect_budget_enabled = if (original) |rep| rep.connect_budget_enabled else false,
                .connect_not_sent_failures_out = &self.not_sent,
            };
        }

        fn noteFailure(raw: *anyopaque, failure: []const u8) void {
            const self: *RetryProgress = @ptrCast(@alignCast(raw));
            if (self.downstream) |rep| rep.noteFailure(failure);
        }

        fn failed(raw: *anyopaque, attempt: u32, max: u32, delay_ms: u64) bool {
            const self: *RetryProgress = @ptrCast(@alignCast(raw));
            const rep = self.downstream orelse return true;
            return rep.failed(attempt, max, delay_ms);
        }

        fn beforeAttempt(raw: *anyopaque, attempt: u32, max: u32) bool {
            const self: *RetryProgress = @ptrCast(@alignCast(raw));
            if (self.downstream) |rep| if (!rep.beforeAttempt(attempt, max)) return false;
            self.retries += 1;
            return true;
        }
    };

    fn sendStreamRetry(
        raw: *anyopaque,
        messages: []const core.types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const core.json.ToolDefinition,
        abort: ?*const AbortSignal,
        model_override: ?[]const u8,
        tool_choice: ?core.json.ToolChoice,
        max_retries: u32,
        retry_base_ms: u64,
        reporter: ?core.api_provider.RetryReporter,
        user_query: []const u8,
    ) anyerror!core.api_provider.StreamHandle {
        const self = cast(raw);
        var progress = RetryProgress{ .downstream = reporter };
        var tracked = progress.reporter();
        defer if (reporter) |rep| {
            if (rep.connect_not_sent_failures_out) |out| out.* += progress.not_sent;
        };
        return self.current().sendStreamRetry(messages, system, tools, abort, model_override, tool_choice, max_retries, retry_base_ms, tracked, user_query) catch |err| {
            if (!self.reroute(model_override, abort)) return err;
            if (abort) |signal| try signal.throwIfAborted();
            tracked.physical_attempts_before += progress.retries;
            tracked.attempts_before += if (tracked.connect_budget_enabled) progress.retries -| progress.not_sent else progress.retries;
            return self.current().sendStreamRetry(messages, system, tools, abort, model_override, tool_choice, max_retries, retry_base_ms, tracked, user_query);
        };
    }

    fn send(
        raw: *anyopaque,
        messages: []const core.types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const core.json.ToolDefinition,
        model_override: ?[]const u8,
    ) anyerror!core.api_provider.ApiResponse {
        const self = cast(raw);
        return self.current().sendWithModel(messages, system, tools, model_override) catch |err| {
            if (!self.reroute(model_override, null)) return err;
            return self.current().sendWithModel(messages, system, tools, model_override);
        };
    }

    fn cancel(raw: *anyopaque, signal: *const AbortSignal) void {
        cast(raw).current().cancel(signal);
    }

    fn maxTokens(raw: *anyopaque) u32 {
        return cast(raw).current().maxTokens();
    }

    fn maxInputTokens(raw: *anyopaque) u32 {
        return cast(raw).current().maxInputTokens();
    }

    fn maxTokensFor(raw: *anyopaque, name: []const u8) u32 {
        return cast(raw).current().maxTokensFor(name);
    }

    fn maxInputTokensFor(raw: *anyopaque, name: []const u8) u32 {
        return cast(raw).current().maxInputTokensFor(name);
    }

    fn outputReserveFor(raw: *anyopaque, name: []const u8) u32 {
        return cast(raw).current().outputReserveFor(name);
    }

    fn reasoningEffort(raw: *anyopaque) ?core.types.ReasoningEffort {
        return cast(raw).current().reasoningEffort();
    }

    fn supports(raw: *anyopaque, capability: core.api_provider.Capability) bool {
        return cast(raw).current().supports(capability);
    }

    fn supportsForModel(raw: *anyopaque, capability: core.api_provider.Capability, name: []const u8) bool {
        return cast(raw).current().supportsForModel(capability, name);
    }

    fn imageInput(raw: *anyopaque, name: []const u8) core.image_capability.Resolution {
        return cast(raw).current().imageInput(name);
    }

    fn requestIdText(raw: *anyopaque) []const u8 {
        return cast(raw).current().requestIdText();
    }

    fn serverRequestId(raw: *anyopaque) []const u8 {
        return cast(raw).current().serverRequestId();
    }

    fn httpStatus(raw: *anyopaque) u16 {
        return cast(raw).current().httpStatus();
    }

    fn retryAttempt(raw: *anyopaque) u32 {
        return cast(raw).current().retryAttempt();
    }

    fn lastContextWindowNumbers(raw: *anyopaque) core.api_error_class.ContextWindowNumbers {
        return cast(raw).current().lastContextWindowNumbers();
    }

    fn endpointId(raw: *anyopaque) []const u8 {
        return cast(raw).current().endpointId();
    }

    fn waitRegistry(raw: *anyopaque) ?*core.api_provider.RequestAbortRegistry {
        return cast(raw).base.waitRegistry();
    }

    fn bodyWaitEnabled(raw: *anyopaque) bool {
        const self = cast(raw);
        return self.base.bodyWaitEnabled() and self.current().bodyWaitEnabled();
    }
};

fn offersTool(session: *const AgentSession, name: []const u8) bool {
    for (session.tools.definitions) |definition| {
        if (std.mem.eql(u8, definition.name, name)) return true;
    }
    return false;
}

fn chatEndpoint(root: []const u8, model_id: []const u8) ?[]u8 {
    var failure: auth.Failure = .{ .status = 0, .message = "" };
    const built = offer_catalog.build(&failure, root, .{ .session = true }) catch return null;
    defer built.host.destroy();
    if (built.refresh != .listed) return null;
    var chat: ?[]const u8 = null;
    for (built.host.kernel.catalogSnapshot().items()) |*offer| {
        if (!offer.provider_id.eqlText("metask")) continue;
        if (!std.mem.eql(u8, offer.request_model_id, model_id)) continue;
        if (std.mem.eql(u8, offer.protocol, "anthropic_messages")) return null;
        if (std.mem.eql(u8, offer.protocol, "openai_chat")) chat = offer.endpoint_ref;
    }
    return allocator.dupe(u8, chat orelse return null) catch null;
}
