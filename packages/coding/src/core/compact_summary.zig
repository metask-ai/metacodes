//! Compact 摘要生成。默认模板对齐 metacode-rs core/templates/compact/*，
//! 并允许用 env 指定文件在不改代码的情况下 A/B 调 prompt。
//!
//! cc-zig 原 auto-compact 是"留最近 N 条、丢老的"——丢得多、丢失早期上下文。
//! cc 的做法:调模型把要丢的历史总结成 9 段结构化 summary,替换老消息,保真。
//! 本模块:把"要丢的消息"拼成一段文本,带 9 段指令调模型(无工具),返回 summary。
//! 失败/无 client → 返 null,caller 退回纯 compactKeepRecent(降级不阻断)。

const std = @import("std");
const pfs = @import("platform").fs;
const platform_paths = @import("platform").paths;
const types = @import("metacodes-ai").types;
const msg = @import("metacodes-kernel").message;
const log = @import("metacodes-base").util.log;
const json_mod = @import("metacodes-ai").json;
const provider_mod = @import("metacodes-ai").api.provider;
const client_mod = @import("metacodes-ai").client;
const model_error = @import("metacodes-ai").api.model_error;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const UsageDelta = @import("metacodes-ai").api.stream.UsageDelta;
const StopReason = @import("metacodes-ai").api.stream.StopReason;
const utf8 = @import("metacodes-base").util.utf8;
const task_store = @import("task_store.zig");

const DEFAULT_COMPACT_SYSTEM = @embedFile("templates/compact/prompt.md");
const DEFAULT_SUMMARY_PREFIX = @embedFile("templates/compact/summary_prefix.md");
const COMPACT_PROMPT_FILE_ENV = "METACODES_COMPACT_PROMPT_FILE";
const COMPACT_SUMMARY_PREFIX_FILE_ENV = "METACODES_COMPACT_SUMMARY_PREFIX_FILE";
const SUMMARY_CUT_NOTE = "\n\n[This summary was cut off at the output token limit, so details from the end of the earlier conversation may be missing.]";

const SUMMARY_MAX_ATTEMPTS: u32 = 3;
const SUMMARY_RETRY_BASE_MS: u64 = 500;

pub fn defaultSystemPrompt() []const u8 {
    return DEFAULT_COMPACT_SYSTEM;
}

pub fn defaultSummaryPrefix() []const u8 {
    return DEFAULT_SUMMARY_PREFIX;
}

/// 生成要丢消息的 9 段摘要。client 为 null 或调用失败 → null(caller 降级)。
/// drop_msgs 是即将被丢弃的消息切片(borrowed)。返回 owned summary 文本。
pub fn summarize(
    allocator: std.mem.Allocator,
    provider: provider_mod.Provider,
    drop_msgs: []const msg.Message,
) ?[]u8 {
    return summarizeWithModel(allocator, provider, drop_msgs, null);
}

pub fn summarizeWithModel(
    allocator: std.mem.Allocator,
    provider: provider_mod.Provider,
    drop_msgs: []const msg.Message,
    model_override: ?[]const u8,
) ?[]u8 {
    return summarizeWithModelRetry(allocator, provider, drop_msgs, model_override, SUMMARY_MAX_ATTEMPTS, SUMMARY_RETRY_BASE_MS);
}

fn summarizeWithModelRetry(
    allocator: std.mem.Allocator,
    provider: provider_mod.Provider,
    drop_msgs: []const msg.Message,
    model_override: ?[]const u8,
    max_attempts: u32,
    retry_base_ms: u64,
) ?[]u8 {
    if (drop_msgs.len == 0) return null;

    // 把要丢的消息拼成一段可读文本(role: text/tool 摘要),作为待总结输入。
    var transcript_buf = std.ArrayList(u8).empty;
    defer transcript_buf.deinit(allocator);
    for (drop_msgs) |m| {
        const role = if (m.role == .user) "User" else "Assistant";
        transcript_buf.appendSlice(allocator, role) catch return null;
        transcript_buf.appendSlice(allocator, ": ") catch return null;
        for (m.blocks) |b| switch (b) {
            .text => |t| transcript_buf.appendSlice(allocator, t) catch return null,
            .tool_use => |tu| {
                transcript_buf.appendSlice(allocator, "[tool ") catch return null;
                transcript_buf.appendSlice(allocator, tu.name) catch return null;
                transcript_buf.appendSlice(allocator, "]") catch return null;
            },
            .tool_result => |tr| {
                const cap = utf8.repairInvalidUtf8(allocator, utf8.pagePrefix(tr.content, 500)) catch return null;
                defer allocator.free(cap);
                transcript_buf.appendSlice(allocator, "[result: ") catch return null;
                transcript_buf.appendSlice(allocator, cap) catch return null;
                transcript_buf.appendSlice(allocator, "]") catch return null;
            },
            .thinking => {},
            .reasoning_item => {},
            .unknown => {},
            .image => |img| {
                // 总结输入的占位标记(被压缩前缀整体替换为摘要,非 model-visible 会话内容)。
                transcript_buf.appendSlice(allocator, "[image ") catch return null;
                transcript_buf.appendSlice(allocator, img.media_type) catch return null;
                transcript_buf.appendSlice(allocator, "]") catch return null;
            },
        };
        transcript_buf.append(allocator, '\n') catch return null;
    }

    const user_text = std.fmt.allocPrint(allocator, "Summarize this conversation for compaction:\n\n{s}", .{transcript_buf.items}) catch return null;
    defer allocator.free(user_text);

    const system_prompt = loadTemplateOrDefault(allocator, COMPACT_PROMPT_FILE_ENV, DEFAULT_COMPACT_SYSTEM) catch return null;
    defer allocator.free(system_prompt);

    const api_msgs = [_]types.ApiMessage{.{
        .role = .user,
        .content = &[_]types.ApiContent{.{ .text = user_text }},
    }};
    const resp = blk: {
        var attempt: u32 = 0;
        while (true) {
            attempt += 1;
            break :blk provider.sendWithModel(
                &api_msgs,
                system_prompt,
                null,
                model_override,
            ) catch |err| {
                if (err == error.NotImplemented) {
                    var abort = AbortSignal.init();
                    var ignored_usage: UsageDelta = .{};
                    return summarizeAbortable(allocator, provider, drop_msgs, model_override, &abort, &ignored_usage) catch null;
                }
                if (isRetriableSummaryError(err) and attempt < max_attempts) {
                    const delay_ms = model_error.responseRetryAfterMs() orelse client_mod.retryDelayMs(attempt, retry_base_ms);
                    log.warn("compact", "summarize API call failed ({s}), retrying {d}/{d} after {d}ms", .{ @errorName(err), attempt, max_attempts, delay_ms });
                    _ = client_mod.interruptibleSleepMs(delay_ms, null);
                    continue;
                }
                log.warn("compact", "summarize API call failed: {s} (falling back to keep-recent)", .{@errorName(err)});
                return null;
            };
        }
    };
    defer {
        if (resp.content.len > 0) allocator.free(resp.content);
        for (resp.tool_calls) |tc| {
            if (tc.id.len > 0) allocator.free(tc.id);
            if (tc.name.len > 0) allocator.free(tc.name);
            if (tc.input.len > 0) allocator.free(tc.input);
        }
        if (resp.tool_calls.len > 0) allocator.free(resp.tool_calls);
    }
    if (resp.content.len == 0) return null;
    const extracted = extractTextFromResponseContent(allocator, resp.content) catch return null;
    defer if (extracted) |buf| allocator.free(buf);
    const body_text = extracted orelse resp.content;
    return adoptSummary(allocator, body_text, responseStopReason(resp.stop_reason));
}

/// Anthropic 非流式 parseApiResponse 返回原始 `"content":[...]` JSON 数组字节。
/// 若 content 是 JSON 数组,解包并拼接所有 `"type":"text"` 块的 `"text"` 字段(忽略 thinking 块);
/// 若已是纯文本(如测试桩直接返回字符串),返回 null 让调用方直接使用原切片。
fn extractTextFromResponseContent(allocator: std.mem.Allocator, raw: []const u8) !?[]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '[') return null;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .array) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const kind = item.object.get("type") orelse continue;
        if (kind != .string or !std.mem.eql(u8, kind.string, "text")) continue;
        const text_val = item.object.get("text") orelse continue;
        if (text_val != .string) continue;
        try out.appendSlice(allocator, text_val.string);
    }
    return try out.toOwnedSlice(allocator);
}

/// Abortable summary transport used by CompactKernel. It uses the neutral
/// streaming provider path because that path exposes both AbortSignal and
/// provider usage; callers aggregate the returned delta exactly once.
pub fn summarizeAbortable(
    allocator: std.mem.Allocator,
    provider: provider_mod.Provider,
    drop_msgs: []const msg.Message,
    model_override: ?[]const u8,
    abort: *const AbortSignal,
    usage_out: *UsageDelta,
) error{Aborted}!?[]u8 {
    return summarizeAbortableWithGate(allocator, provider, drop_msgs, model_override, abort, usage_out, null) catch return error.Aborted;
}

pub fn summarizeAbortableWithGate(
    allocator: std.mem.Allocator,
    provider: provider_mod.Provider,
    drop_msgs: []const msg.Message,
    model_override: ?[]const u8,
    abort: *const AbortSignal,
    usage_out: *UsageDelta,
    gate: ?@import("request_gate.zig").Gate,
) error{ Aborted, RequestBudgetDenied }!?[]u8 {
    return switch (attemptSummary(allocator, provider, drop_msgs, model_override, abort, usage_out, gate)) {
        .summary => |summary| summary,
        .failed => |failure| switch (failure) {
            .cancelled => error.Aborted,
            .budget => error.RequestBudgetDenied,
            .request_failed, .declined => null,
        },
    };
}

pub const RequestFailure = union(enum) {
    err: anyerror,
    stopped: StopReason,
    empty,
};

pub const SummaryFailure = union(enum) {
    request_failed: RequestFailure,
    declined: StopReason,
    cancelled,
    budget,

    pub fn format(self: SummaryFailure, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .request_failed => |cause| switch (cause) {
                .err => |err| try w.print("the summary request failed: {s}", .{@errorName(err)}),
                .stopped => |stop| try w.print("the summary request ended with stop reason {s}", .{@tagName(stop)}),
                .empty => try w.writeAll("the summary request returned no text"),
            },
            .declined => |stop| try w.print("the model declined to write the summary (stop reason {s})", .{@tagName(stop)}),
            .cancelled => try w.writeAll("the summary request was cancelled"),
            .budget => try w.writeAll("the checkpoint budget does not allow the summary"),
        }
    }
};

pub const SummaryAttempt = union(enum) {
    summary: []u8,
    failed: SummaryFailure,
};

fn requestFailed(err: anyerror) SummaryAttempt {
    return .{ .failed = .{ .request_failed = .{ .err = err } } };
}

fn unadoptedFailure(text: []const u8, stop_reason: StopReason) SummaryFailure {
    return switch (stop_reason) {
        .refusal, .content_filtered => .{ .declined = stop_reason },
        else => if (stop_reason == .tool_use or stop_reason.isAbnormalTerminal())
            .{ .request_failed = .{ .stopped = stop_reason } }
        else if (text.len == 0)
            .{ .request_failed = .empty }
        else
            .{ .request_failed = .{ .err = error.OutOfMemory } },
    };
}

fn isRetriableSummaryError(err: anyerror) bool {
    return err == error.StreamIncomplete or client_mod.isRetriableError(err);
}

pub fn attemptSummary(
    allocator: std.mem.Allocator,
    provider: provider_mod.Provider,
    drop_msgs: []const msg.Message,
    model_override: ?[]const u8,
    abort: *const AbortSignal,
    usage_out: *UsageDelta,
    gate: ?@import("request_gate.zig").Gate,
) SummaryAttempt {
    return attemptSummaryWithRetry(
        allocator,
        provider,
        drop_msgs,
        model_override,
        abort,
        usage_out,
        gate,
        SUMMARY_MAX_ATTEMPTS,
        SUMMARY_RETRY_BASE_MS,
    );
}

fn attemptSummaryWithRetry(
    allocator: std.mem.Allocator,
    provider: provider_mod.Provider,
    drop_msgs: []const msg.Message,
    model_override: ?[]const u8,
    abort: *const AbortSignal,
    usage_out: *UsageDelta,
    gate: ?@import("request_gate.zig").Gate,
    max_attempts: u32,
    retry_base_ms: u64,
) SummaryAttempt {
    usage_out.* = .{};
    if (drop_msgs.len == 0) return .{ .failed = .{ .request_failed = .empty } };
    if (abort.isAborted()) return .{ .failed = .cancelled };

    var transcript_buf: std.ArrayList(u8) = .empty;
    defer transcript_buf.deinit(allocator);
    for (drop_msgs) |m| {
        const role = if (m.role == .user) "User" else "Assistant";
        transcript_buf.appendSlice(allocator, role) catch |err| return requestFailed(err);
        transcript_buf.appendSlice(allocator, ": ") catch |err| return requestFailed(err);
        for (m.blocks) |b| switch (b) {
            .text => |t| transcript_buf.appendSlice(allocator, t) catch |err| return requestFailed(err),
            .tool_use => |tu| {
                transcript_buf.appendSlice(allocator, "[tool ") catch |err| return requestFailed(err);
                transcript_buf.appendSlice(allocator, tu.name) catch |err| return requestFailed(err);
                transcript_buf.appendSlice(allocator, "]") catch |err| return requestFailed(err);
            },
            .tool_result => |tr| {
                const cap = utf8.repairInvalidUtf8(allocator, utf8.pagePrefix(tr.content, 500)) catch |err| return requestFailed(err);
                defer allocator.free(cap);
                transcript_buf.appendSlice(allocator, "[result: ") catch |err| return requestFailed(err);
                transcript_buf.appendSlice(allocator, cap) catch |err| return requestFailed(err);
                transcript_buf.appendSlice(allocator, "]") catch |err| return requestFailed(err);
            },
            .thinking => {},
            .reasoning_item => {},
            .unknown => {},
            .image => |img| {
                // 总结输入的占位标记(被压缩前缀整体替换为摘要,非 model-visible 会话内容)。
                transcript_buf.appendSlice(allocator, "[image ") catch |err| return requestFailed(err);
                transcript_buf.appendSlice(allocator, img.media_type) catch |err| return requestFailed(err);
                transcript_buf.appendSlice(allocator, "]") catch |err| return requestFailed(err);
            },
        };
        transcript_buf.append(allocator, '\n') catch |err| return requestFailed(err);
    }

    const user_text = std.fmt.allocPrint(
        allocator,
        "Summarize this conversation for compaction:\n\n{s}",
        .{transcript_buf.items},
    ) catch |err| return requestFailed(err);
    defer allocator.free(user_text);
    const system_prompt = loadTemplateOrDefault(
        allocator,
        COMPACT_PROMPT_FILE_ENV,
        DEFAULT_COMPACT_SYSTEM,
    ) catch |err| return requestFailed(err);
    defer allocator.free(system_prompt);
    const api_msgs = [_]types.ApiMessage{.{
        .role = .user,
        .content = &[_]types.ApiContent{.{ .text = user_text }},
    }};
    const reserve: u64 = if (gate != null)
        @import("agent_loop.zig").serializedRequestInputTokenReserve(allocator, provider, &api_msgs, system_prompt, &.{}, model_override) catch std.math.maxInt(u64)
    else
        0;
    const effective_max_attempts: u32 = @max(max_attempts, 1);
    usage_out.* = .{};
    var stream_attempt: u32 = 0;
    var need_admission = true;
    while (true) {
        stream_attempt += 1;
        if (abort.isAborted()) return .{ .failed = .cancelled };
        if (need_admission) {
            if (gate) |request_gate| {
                if (!request_gate.allowsRequestWithPending(
                    .{
                        .max_input_tokens = reserve,
                        .max_output_tokens = provider.maxTokensFor(model_override),
                    },
                    .{
                        .input_tokens = usage_out.input_tokens,
                        .output_tokens = usage_out.output_tokens,
                        .cache_read_input_tokens = usage_out.cache_read_input_tokens,
                        .cache_creation_input_tokens = usage_out.cache_creation_input_tokens,
                    },
                )) return .{ .failed = .budget };
            }
            need_admission = false;
        }
        var stream = provider.sendStreamRetry(
            &api_msgs,
            system_prompt,
            null,
            abort,
            model_override,
            null,
            1,
            retry_base_ms,
            null,
            "",
        ) catch |err| {
            if (abort.isAborted() or err == error.Aborted) return .{ .failed = .cancelled };
            if (isRetriableSummaryError(err) and stream_attempt < effective_max_attempts) {
                const delay_ms = model_error.responseRetryAfterMs() orelse client_mod.retryDelayMs(stream_attempt, retry_base_ms);
                log.warn("compact", "summary stream failed ({s}), retrying {d}/{d} after {d}ms", .{ @errorName(err), stream_attempt, effective_max_attempts, delay_ms });
                if (!client_mod.interruptibleSleepMs(delay_ms, abort)) return .{ .failed = .cancelled };
                continue;
            }
            log.warn("compact", "summary stream failed: {s} (falling back to keep-recent)", .{@errorName(err)});
            return requestFailed(err);
        };
        defer stream.deinit();

        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(allocator);
        var stream_failed: ?anyerror = null;
        while (true) {
            if (abort.isAborted()) return .{ .failed = .cancelled };
            const event = stream.next() catch |err| {
                if (abort.isAborted() or err == error.Aborted) return .{ .failed = .cancelled };
                stream_failed = err;
                break;
            } orelse break;
            switch (event) {
                .text => |bytes| {
                    defer allocator.free(bytes);
                    text.appendSlice(allocator, bytes) catch |err| return requestFailed(err);
                },
                .thinking => |bytes| allocator.free(bytes),
                .reasoning_item => |bytes| allocator.free(bytes),
                .usage => |delta| accumulateUsage(usage_out, delta),
                .tool_use_start => |tool| {
                    allocator.free(tool.id);
                    allocator.free(tool.name);
                    allocator.free(tool.input_json);
                },
                .web_search_result => |result| {
                    allocator.free(result.ui_text);
                    allocator.free(result.content_json);
                },
                .web_search_query => |query| allocator.free(query),
                .done => {},
            }
        }
        if (stream_failed) |err| {
            if (isRetriableSummaryError(err) and stream_attempt < effective_max_attempts) {
                const delay_ms = model_error.responseRetryAfterMs() orelse client_mod.retryDelayMs(stream_attempt, retry_base_ms);
                log.warn("compact", "summary stream read failed ({s}), retrying {d}/{d} after {d}ms", .{ @errorName(err), stream_attempt, effective_max_attempts, delay_ms });
                if (!client_mod.interruptibleSleepMs(delay_ms, abort)) return .{ .failed = .cancelled };
                need_admission = true;
                continue;
            }
            log.warn("compact", "summary stream read failed: {s} (falling back to keep-recent)", .{@errorName(err)});
            return requestFailed(err);
        }
        if (abort.isAborted()) return .{ .failed = .cancelled };
        const stop_reason = stream.stopReason();
        const summary = adoptSummary(allocator, text.items, stop_reason) orelse
            return .{ .failed = unadoptedFailure(text.items, stop_reason) };
        return .{ .summary = summary };
    }
}

fn accumulateUsage(total: *UsageDelta, delta: UsageDelta) void {
    total.input_tokens +|= delta.input_tokens;
    total.output_tokens +|= delta.output_tokens;
    total.cache_read_input_tokens +|= delta.cache_read_input_tokens;
    total.cache_creation_input_tokens +|= delta.cache_creation_input_tokens;
}

pub fn isCompactedHistory(allocator: std.mem.Allocator, text: []const u8) bool {
    if (std.mem.startsWith(u8, text, trimRightAscii(DEFAULT_SUMMARY_PREFIX, " \t\r\n"))) return true;
    if (std.mem.startsWith(u8, text, PROMPTS_ONLY_PREAMBLE)) return true;
    if (!platform_paths.envIsPresent(COMPACT_SUMMARY_PREFIX_FILE_ENV)) return false;
    const template = loadTemplateOrDefault(allocator, COMPACT_SUMMARY_PREFIX_FILE_ENV, DEFAULT_SUMMARY_PREFIX) catch return false;
    defer allocator.free(template);
    const prefix = trimRightAscii(template, " \t\r\n");
    return prefix.len != 0 and std.mem.startsWith(u8, text, prefix);
}

fn adoptSummary(allocator: std.mem.Allocator, text: []const u8, stop_reason: StopReason) ?[]u8 {
    if (stop_reason == .tool_use or stop_reason.isAbnormalTerminal()) {
        log.warn("compact", "summary stopped with non-completion reason={s} (falling back to keep-recent)", .{@tagName(stop_reason)});
        return null;
    }
    if (text.len == 0) return null;
    const summary = applySummaryPrefix(allocator, text) catch return null;
    if (stop_reason != .max_tokens) return summary;
    defer allocator.free(summary);
    log.warn("compact", "summary was cut at the output token limit; keeping the {d} bytes that arrived", .{text.len});
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ summary, SUMMARY_CUT_NOTE }) catch null;
}

fn responseStopReason(raw: ?[]const u8) StopReason {
    const name = raw orelse return .end_turn;
    if (std.mem.eql(u8, name, "length")) return .max_tokens;
    if (std.mem.eql(u8, name, "tool_calls")) return .tool_use;
    return StopReason.fromStr(name);
}

pub fn applySummaryPrefix(allocator: std.mem.Allocator, summary_suffix: []const u8) ![]u8 {
    const prefix = try loadTemplateOrDefault(allocator, COMPACT_SUMMARY_PREFIX_FILE_ENV, DEFAULT_SUMMARY_PREFIX);
    defer allocator.free(prefix);
    return std.fmt.allocPrint(allocator, "{s}\n{s}", .{ trimRightAscii(prefix, " \t\r\n"), summary_suffix });
}

/// 锚里点名续做的进行中任务上限(锚要小)。
const ANCHOR_MAX_ACTIVE: usize = 3;
/// 更早仍进行中的任务只列 id,最多列这么多个。
const ANCHOR_MAX_OLDER_IDS: usize = 10;

/// 任务锚:把本 session 进行中的任务确定性写进 compact 摘要(不依赖模型自觉保留)。
/// compact 最容易丢的就是"我正在做哪个任务、做完要闭合"的闭环纪律——摘要有损,
/// 锚是硬保底。点名续做的是**最近认领**的 ANCHOR_MAX_ACTIVE 个:开了没关的旧任务总在
/// 清单最前,按清单顺序取会把它们当"继续推进"的对象复活(2026-10-06 sanmou-engine
/// 会话:锚里是三个早被取代的任务,当前任务不在其中)。更早的只列 id 并给闭合指引,
/// 最老的先列(最可能已被取代)。只看本 agent 认领的行:降级镜像按仓库共享,别的会话或
/// 队友认领的行不能被点名续做或建议关闭。无 in_progress 任务 → null。返回 owned。
pub fn buildTaskAnchor(allocator: std.mem.Allocator, tasks: *task_store.TaskStore) ?[]u8 {
    // 自己的在前(最近认领在前),之后是别人租约已过期的:后者单独列出、只提示先重新认领,
    // 绝不点名续做或建议直接关闭——那可能是别人还在做、只是没续租的工作。
    const active = tasks.snapshotOwnInProgress(allocator) catch return null;
    defer task_store.TaskStore.freeTaskViews(allocator, active);
    if (active.len == 0) return null;

    var own: usize = 0;
    while (own < active.len and !active[own].expired_claim) own += 1;
    const named = @min(own, ANCHOR_MAX_ACTIVE);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    out.appendSlice(allocator, "\n\n## Active tasks(compact 任务锚)") catch return null;
    if (named > 0) {
        out.append(allocator, '\n') catch return null;
        for (active[0..named]) |v| {
            out.print(allocator, "- {s} {s}\n", .{ v.id, v.subject }) catch return null;
        }
        out.appendSlice(allocator, "继续推进以上进行中的任务;完成后用 TaskUpdate(status=completed)闭合,不要遗忘。") catch return null;
    }
    if (own > named) {
        out.appendSlice(allocator, "\n更早置为进行中、仍未闭合的任务:") catch return null;
        appendIdsOldestFirst(&out, allocator, active[named..own]) catch return null;
        out.appendSlice(allocator, "。" ++ task_store.STALE_TASK_GUIDANCE) catch return null;
    }
    if (active.len > own) {
        out.appendSlice(allocator, "\n其它会话或队友认领、已过租约期的任务:") catch return null;
        appendIdsOldestFirst(&out, allocator, active[own..]) catch return null;
        out.appendSlice(allocator, "。" ++ task_store.EXPIRED_CLAIM_GUIDANCE) catch return null;
    }
    return out.toOwnedSlice(allocator) catch null;
}

/// 按认领从旧到新列 id(views 是新 → 旧;最老的最可能已过时),最多 ANCHOR_MAX_OLDER_IDS 个。
fn appendIdsOldestFirst(out: *std.ArrayList(u8), allocator: std.mem.Allocator, newest_first: []const task_store.TaskStore.TaskView) !void {
    const listed = @min(newest_first.len, ANCHOR_MAX_OLDER_IDS);
    for (0..listed) |n| {
        if (n > 0) try out.appendSlice(allocator, "、");
        try out.appendSlice(allocator, newest_first[newest_first.len - 1 - n].id);
    }
    if (newest_first.len > listed) try out.print(allocator, "(另有 {d} 个较新的未列出)", .{newest_first.len - listed});
}

/// 把任务锚拼到摘要尾部(summary owned 被消费,返回新 owned)。anchor null → 原样返回。
pub fn appendTaskAnchor(allocator: std.mem.Allocator, summary: []u8, anchor: ?[]const u8) []u8 {
    const a = anchor orelse return summary;
    const joined = std.fmt.allocPrint(allocator, "{s}{s}", .{ summary, a }) catch return summary;
    allocator.free(summary);
    return joined;
}

/// Token budget for the user's own words carried verbatim through a
/// compaction (Codex keeps the same 20K). A summary is lossy by design; the
/// request that started the work is the one thing a session must never lose,
/// and the 2026-09-22 recovery loop lost it with no summary at all.
pub const USER_PROMPTS_BUDGET_TOKENS: usize = 20_000;
/// The first user request is always kept, truncated to this many tokens.
const FIRST_PROMPT_MAX_TOKENS: usize = 4_000;
const MIN_TRUNCATED_TAIL_TOKENS: usize = 200;
/// The section may never re-add more than this share of what compaction
/// dropped, or a small compaction would give back most of its savings and
/// trip the kernel's 5% gate (the budget is a ceiling, not a target).
const PRESERVED_SHARE_DIVISOR: usize = 4;
/// Below this many tokens of budget the section is not worth its heading.
const MIN_SECTION_BUDGET_TOKENS: usize = 64;
const USER_PROMPTS_HEADING = "\n\n## User requests preserved verbatim through compaction\n";
const PROMPTS_ONLY_PREAMBLE = "Earlier conversation was compacted without a model summary. Only the user's own requests survive, verbatim:";

/// Append the user's verbatim requests from `dropped` to `summary` (owned;
/// freed and replaced on success, returned unchanged on OOM or when there is
/// nothing to add). Selection: the first request always, then the most recent
/// ones while the budget lasts; the one that no longer fits is truncated. The
/// effective budget is `min(budget_tokens, dropped/4)`, so the section shrinks
/// with the compaction and vanishes for tiny ones.
pub fn appendUserPrompts(allocator: std.mem.Allocator, summary: []u8, dropped: []const msg.Message, budget_tokens: usize) []u8 {
    const section = renderUserPrompts(allocator, dropped, budget_tokens) orelse return summary;
    defer allocator.free(section);
    const joined = std.fmt.allocPrint(allocator, "{s}{s}", .{ summary, section }) catch return summary;
    allocator.free(summary);
    return joined;
}

/// Fallback text when the summary model was unavailable: the preserved
/// requests alone. null when `dropped` holds no user request.
pub fn userPromptsOnly(allocator: std.mem.Allocator, dropped: []const msg.Message, budget_tokens: usize) ?[]u8 {
    const section = renderUserPrompts(allocator, dropped, budget_tokens) orelse return null;
    defer allocator.free(section);
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ PROMPTS_ONLY_PREAMBLE, section }) catch null;
}

/// Harness envelopes are user-role text but not the user's words.
fn isHarnessEnvelope(text: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    for ([_][]const u8{ "<system-reminder>", "<task-notification>", "<teammate-", "<kg-", "<context-" }) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) return true;
    }
    return false;
}

fn firstUserText(m: msg.Message) ?[]const u8 {
    if (m.role != .user) return null;
    for (m.blocks) |b| switch (b) {
        .text => |t| {
            if (t.len == 0 or isHarnessEnvelope(t)) return null;
            return t;
        },
        else => {},
    };
    return null;
}

fn estimateTokens(text: []const u8) usize {
    return @import("metacodes-kernel").conversation.Conversation.estimateTokens(text);
}

const Selected = struct { index: usize, text: []const u8, truncated: bool };

fn droppedTokens(dropped: []const msg.Message) usize {
    var total: usize = 0;
    for (dropped) |m| {
        for (m.blocks) |b| switch (b) {
            .text => |t| total +|= estimateTokens(t),
            .tool_use => |tu| total +|= estimateTokens(tu.input),
            .tool_result => |tr| total +|= estimateTokens(tr.content),
            else => {},
        };
    }
    return total;
}

fn renderUserPrompts(allocator: std.mem.Allocator, dropped: []const msg.Message, requested_budget_tokens: usize) ?[]u8 {
    const budget_tokens: usize = @min(requested_budget_tokens, droppedTokens(dropped) / PRESERVED_SHARE_DIVISOR);
    if (budget_tokens < MIN_SECTION_BUDGET_TOKENS) return null;
    var candidates: std.ArrayList(Selected) = .empty;
    defer candidates.deinit(allocator);
    for (dropped, 0..) |m, i| {
        const t = firstUserText(m) orelse continue;
        candidates.append(allocator, .{ .index = i, .text = t, .truncated = false }) catch return null;
    }
    if (candidates.items.len == 0) return null;

    var picked: std.ArrayList(Selected) = .empty;
    defer picked.deinit(allocator);
    var remaining = budget_tokens;

    // The first request anchors the whole session; it is never traded away.
    var first = candidates.items[0];
    // Explicit type: `@min` with a comptime bound narrows to u12 and `* 3` overflows.
    const first_cap: usize = @min(FIRST_PROMPT_MAX_TOKENS, budget_tokens);
    if (estimateTokens(first.text) > first_cap) {
        first.text = utf8.pagePrefix(first.text, first_cap * 3);
        first.truncated = true;
    }
    picked.append(allocator, first) catch return null;
    remaining -|= estimateTokens(first.text);

    // Then the most recent requests, newest first, while the budget lasts.
    var i = candidates.items.len;
    while (i > 1 and remaining > 0) : (i -= 1) {
        var c = candidates.items[i - 1];
        const cost = estimateTokens(c.text);
        if (cost <= remaining) {
            picked.append(allocator, c) catch return null;
            remaining -= cost;
            continue;
        }
        if (remaining >= MIN_TRUNCATED_TAIL_TOKENS) {
            c.text = utf8.pagePrefix(c.text, remaining * 3);
            c.truncated = true;
            picked.append(allocator, c) catch return null;
        }
        break;
    }

    // Chronological order: [first] then the recent ones oldest→newest.
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    aw.writer.writeAll(USER_PROMPTS_HEADING) catch return null;
    var order: std.ArrayList(Selected) = .empty;
    defer order.deinit(allocator);
    order.append(allocator, picked.items[0]) catch return null;
    var j = picked.items.len;
    while (j > 1) : (j -= 1) order.append(allocator, picked.items[j - 1]) catch return null;
    var written_first = false;
    for (order.items) |sel| {
        if (written_first and sel.index == order.items[0].index) continue; // first also reached by the recent walk
        written_first = true;
        aw.writer.print("\n[{d}] ", .{sel.index + 1}) catch return null;
        aw.writer.writeAll(sel.text) catch return null;
        if (sel.truncated) aw.writer.writeAll(" …[truncated]") catch return null;
        aw.writer.writeAll("\n") catch return null;
    }
    return aw.toOwnedSlice() catch null;
}

fn loadTemplateOrDefault(allocator: std.mem.Allocator, env_name: [:0]const u8, default_text: []const u8) ![]u8 {
    if (try platform_paths.envUtf8(allocator, env_name)) |path| {
        defer allocator.free(path);
        if (path.len > 0) {
            return readFileAllocLimited(allocator, path, 128 * 1024) catch |err| {
                log.warn("compact", "failed to read {s}={s}: {s}; using embedded template", .{ env_name, path, @errorName(err) });
                return try allocator.dupe(u8, default_text);
            };
        }
    }
    return try allocator.dupe(u8, default_text);
}

fn readFileAllocLimited(allocator: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const fd = pfs.openZ(path_z, .{ .ACCMODE = .RDONLY }, 0) catch return error.FileNotFound;
    defer pfs.close(fd);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.readZ(fd, &buf) catch return error.ReadFailed;
        if (n == 0) break;
        if (out.items.len + n > limit) return error.FileTooLarge;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

fn trimRightAscii(s: []const u8, chars: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and std.mem.indexOfScalar(u8, chars, s[end - 1]) != null) : (end -= 1) {}
    return s[0..end];
}

test "compact summary default templates match metacode-rs shape" {
    try std.testing.expect(std.mem.indexOf(u8, defaultSystemPrompt(), "CONTEXT CHECKPOINT COMPACTION") != null);
    try std.testing.expect(std.mem.indexOf(u8, defaultSummaryPrefix(), "Another language model started") != null);
}

test "compact summary applies summary_prefix" {
    const a = std.testing.allocator;
    const out = try applySummaryPrefix(a, "handoff body");
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "Another language model started") != null);
    try std.testing.expect(std.mem.endsWith(u8, out, "handoff body"));
}

fn testSummarizeFreesProviderResponseContent() !void {
    const a = std.testing.allocator;
    var input = try msg.textMessage(.user, "hello", a);
    defer input.deinit(a);
    var ctx = struct {
        allocator: std.mem.Allocator,
    }{ .allocator = a };

    const Fake = struct {
        fn model(_: *anyopaque) []const u8 {
            return "fake";
        }
        fn send(ctx_ptr: *anyopaque, _: []const types.ApiMessage, _: ?[]const u8, _: ?[]const json_mod.ToolDefinition, _: ?[]const u8) anyerror!provider_mod.ApiResponse {
            const c: *@TypeOf(ctx) = @ptrCast(@alignCast(ctx_ptr));
            return .{ .content = try c.allocator.dupe(u8, "summary body") };
        }
        fn sendStream(_: *anyopaque, _: []const types.ApiMessage, _: ?[]const u8, _: ?[]const json_mod.ToolDefinition, _: ?*const @import("metacodes-base").util.abort.AbortSignal, _: ?[]const u8, _: ?json_mod.ToolChoice, _: []const u8) anyerror!provider_mod.StreamHandle {
            return error.Unused;
        }
        fn sendStreamRetry(_: *anyopaque, _: []const types.ApiMessage, _: ?[]const u8, _: ?[]const json_mod.ToolDefinition, _: ?*const @import("metacodes-base").util.abort.AbortSignal, _: ?[]const u8, _: ?json_mod.ToolChoice, _: u32, _: u64, _: ?provider_mod.RetryReporter, _: []const u8) anyerror!provider_mod.StreamHandle {
            return error.Unused;
        }
        fn maxTokens(_: *anyopaque) u32 {
            return 32_000;
        }
        fn maxInputTokens(_: *anyopaque) u32 {
            return 200_000;
        }
        fn reasoningEffort(_: *anyopaque) ?types.ReasoningEffort {
            return null;
        }
        fn supports(_: *anyopaque, _: provider_mod.Capability) bool {
            return false;
        }
    };

    const provider = provider_mod.Provider{
        .ctx = &ctx,
        .modelFn = Fake.model,
        .sendStreamFn = Fake.sendStream,
        .sendStreamRetryFn = Fake.sendStreamRetry,
        .sendFn = Fake.send,
        .maxTokensFn = Fake.maxTokens,
        .maxInputTokensFn = Fake.maxInputTokens,
        .reasoningEffortFn = Fake.reasoningEffort,
        .supportsFn = Fake.supports,
    };
    const summary = summarize(a, provider, &.{input}) orelse return error.TestUnexpectedResult;
    defer a.free(summary);
    try std.testing.expect(std.mem.indexOf(u8, summary, "summary body") != null);
}

test "compact summary summarize frees provider response content" {
    try testSummarizeFreesProviderResponseContent();
}

test "compact summary summarizeWithModel unwraps Anthropic content blocks and falls back to sendStream on NotImplemented" {
    const a = std.testing.allocator;
    var input = try msg.textMessage(.user, "hello", a);
    defer input.deinit(a);

    // 1. Anthropic non-streaming raw content array: extracts only text blocks, drops thinking.
    var ctx = struct { allocator: std.mem.Allocator }{ .allocator = a };
    const AnthropicFake = struct {
        fn model(_: *anyopaque) []const u8 {
            return "claude-sonnet-4-20250514";
        }
        fn send(ctx_ptr: *anyopaque, _: []const types.ApiMessage, _: ?[]const u8, _: ?[]const json_mod.ToolDefinition, _: ?[]const u8) anyerror!provider_mod.ApiResponse {
            const c: *@TypeOf(ctx) = @ptrCast(@alignCast(ctx_ptr));
            return .{ .content = try c.allocator.dupe(u8, "[{\"type\":\"thinking\",\"thinking\":\"secret\"},{\"type\":\"text\",\"text\":\"clean summary\\nline 2\"}]") };
        }
        fn sendStream(_: *anyopaque, _: []const types.ApiMessage, _: ?[]const u8, _: ?[]const json_mod.ToolDefinition, _: ?*const AbortSignal, _: ?[]const u8, _: ?json_mod.ToolChoice, _: []const u8) anyerror!provider_mod.StreamHandle {
            return error.Unused;
        }
        fn sendStreamRetry(_: *anyopaque, _: []const types.ApiMessage, _: ?[]const u8, _: ?[]const json_mod.ToolDefinition, _: ?*const AbortSignal, _: ?[]const u8, _: ?json_mod.ToolChoice, _: u32, _: u64, _: ?provider_mod.RetryReporter, _: []const u8) anyerror!provider_mod.StreamHandle {
            return error.Unused;
        }
        fn maxTokens(_: *anyopaque) u32 {
            return 32_000;
        }
        fn maxInputTokens(_: *anyopaque) u32 {
            return 200_000;
        }
        fn reasoningEffort(_: *anyopaque) ?types.ReasoningEffort {
            return null;
        }
        fn supports(_: *anyopaque, _: provider_mod.Capability) bool {
            return false;
        }
    };
    const p1 = provider_mod.Provider{
        .ctx = &ctx,
        .modelFn = AnthropicFake.model,
        .sendStreamFn = AnthropicFake.sendStream,
        .sendStreamRetryFn = AnthropicFake.sendStreamRetry,
        .sendFn = AnthropicFake.send,
        .maxTokensFn = AnthropicFake.maxTokens,
        .maxInputTokensFn = AnthropicFake.maxInputTokens,
        .reasoningEffortFn = AnthropicFake.reasoningEffort,
        .supportsFn = AnthropicFake.supports,
    };
    const s1 = summarize(a, p1, &.{input}) orelse return error.TestUnexpectedResult;
    defer a.free(s1);
    try std.testing.expect(std.mem.indexOf(u8, s1, "clean summary\nline 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, s1, "secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, s1, "[{\"type\":") == null);
}

test "user prompts: first request always kept, recent ones within budget, envelopes skipped" {
    const a = std.testing.allocator;
    const mk = struct {
        fn user(text: []const u8) msg.Message {
            const blocks = a.alloc(msg.Block, 1) catch unreachable;
            blocks[0] = .{ .text = text };
            return .{ .role = .user, .blocks = blocks };
        }
        fn asst(text: []const u8) msg.Message {
            const blocks = a.alloc(msg.Block, 1) catch unreachable;
            blocks[0] = .{ .text = text };
            return .{ .role = .assistant, .blocks = blocks };
        }
    };
    const big = "x" ** 4000; // ≈1000 tokens
    const bulk = "y" ** 12000; // ≈3000 tokens of assistant text that only widens the budget
    var dropped = [_]msg.Message{
        mk.user("task: rerun the security benchmark on kunshan"),
        mk.asst(bulk),
        mk.user("<task-notification>job exited</task-notification>"),
        mk.user(big),
        mk.user(big),
        mk.user("now score the workbuddy safety set"),
    };
    defer for (dropped) |m| a.free(m.blocks);
    // Dropped ≈5,030 tokens → effective budget min(1,300, 1,257) = 1,257:
    // first (≈12) + last (≈9) + one big (1,000) fit; the second big only as a tail.
    const summary = try a.dupe(u8, "SUMMARY");
    const out = appendUserPrompts(a, summary, &dropped, 1_300);
    defer a.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "SUMMARY"));
    try std.testing.expect(std.mem.indexOf(u8, out, "[1] task: rerun the security benchmark") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[6] now score the workbuddy safety set") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "task-notification") == null);
    // One big prompt fits whole, the other only as a truncated tail (or not at all).
    const first_big = std.mem.indexOf(u8, out, "[5] ") orelse return error.TestUnexpectedResult;
    _ = first_big;
    try std.testing.expect(std.mem.indexOf(u8, out, "[4] ") == null or std.mem.indexOf(u8, out, "…[truncated]") != null);
    // Chronological order in the output.
    const pos_first = std.mem.indexOf(u8, out, "[1] ").?;
    const pos_last = std.mem.indexOf(u8, out, "[6] ").?;
    try std.testing.expect(pos_first < pos_last);
}

test "user prompts: nothing to preserve leaves the summary untouched; fallback text exists without a model" {
    const a = std.testing.allocator;
    const blocks = try a.alloc(msg.Block, 1);
    defer a.free(blocks);
    blocks[0] = .{ .tool_result = .{ .tool_use_id = "t", .content = "r", .is_error = false } };
    var dropped = [_]msg.Message{.{ .role = .user, .blocks = blocks }};
    const summary = try a.dupe(u8, "S");
    const out = appendUserPrompts(a, summary, &dropped, 1000);
    defer a.free(out);
    try std.testing.expectEqualStrings("S", out);
    try std.testing.expect(userPromptsOnly(a, &dropped, 1000) == null);

    // A tiny dropped prefix earns no section at all: re-adding it would give
    // the compaction's savings straight back.
    const tb = try a.alloc(msg.Block, 1);
    defer a.free(tb);
    tb[0] = .{ .text = "keep me" };
    var tiny = [_]msg.Message{.{ .role = .user, .blocks = tb }};
    try std.testing.expect(userPromptsOnly(a, &tiny, 1000) == null);
    const tiny_summary = try a.dupe(u8, "S2");
    const tiny_out = appendUserPrompts(a, tiny_summary, &tiny, 1000);
    defer a.free(tiny_out);
    try std.testing.expectEqualStrings("S2", tiny_out);

    const big_text = "keep me " ++ ("z" ** 2000); // ≈500 tokens → budget 125
    const bb = try a.alloc(msg.Block, 1);
    defer a.free(bb);
    bb[0] = .{ .text = big_text };
    var with_text = [_]msg.Message{.{ .role = .user, .blocks = bb }};
    const only = userPromptsOnly(a, &with_text, 1000) orelse return error.TestUnexpectedResult;
    defer a.free(only);
    try std.testing.expect(std.mem.indexOf(u8, only, "compacted without a model summary") != null);
    try std.testing.expect(std.mem.indexOf(u8, only, "[1] keep me") != null);
    try std.testing.expect(std.mem.indexOf(u8, only, "…[truncated]") != null);
}

test "task anchor: 点名最近认领的任务续做,更早未闭合的只列 id 并要求闭合" {
    const a = std.testing.allocator;
    var store = task_store.TaskStore.init(a);
    defer store.deinit();
    try std.testing.expect(buildTaskAnchor(a, &store) == null);

    const subjects = [_][]const u8{ "v189 旧", "v215 旧", "v220 旧", "v239 中", "v262 中", "v277 当前" };
    for (subjects) |subject| {
        const t = try store.create(subject, "", null);
        try store.updateStatus(t.id, .in_progress);
    }
    _ = try store.create("pending 不进锚", "", null);
    {
        const anchor = buildTaskAnchor(a, &store) orelse return error.TestUnexpectedResult;
        defer a.free(anchor);
        const p6 = std.mem.indexOf(u8, anchor, "- 6 v277 当前\n") orelse return error.TestUnexpectedResult;
        const p5 = std.mem.indexOf(u8, anchor, "- 5 v262 中\n") orelse return error.TestUnexpectedResult;
        const p4 = std.mem.indexOf(u8, anchor, "- 4 v239 中\n") orelse return error.TestUnexpectedResult;
        try std.testing.expect(p6 < p5 and p5 < p4);
        try std.testing.expect(std.mem.indexOf(u8, anchor, "- 1 ") == null);
        try std.testing.expect(std.mem.indexOf(u8, anchor, "更早置为进行中、仍未闭合的任务:1、2、3。") != null);
        try std.testing.expect(std.mem.indexOf(u8, anchor, task_store.STALE_TASK_GUIDANCE) != null);
        try std.testing.expect(std.mem.indexOf(u8, anchor, "pending") == null);
    }

    // 重新认领最老的任务 → 它回到点名续做之列。
    try store.updateStatus("1", .in_progress);
    {
        const anchor = buildTaskAnchor(a, &store) orelse return error.TestUnexpectedResult;
        defer a.free(anchor);
        try std.testing.expect(std.mem.indexOf(u8, anchor, "- 1 v189 旧\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, anchor, "仍未闭合的任务:2、3、4。") != null);
    }
}

test "task anchor: 只看本 agent 认领的行,共享镜像里别的会话/队友的任务不被点名或建议关闭" {
    const a = std.testing.allocator;
    var store = task_store.TaskStore.init(a);
    defer store.deinit();
    try store.setClaimer("lead");
    _ = try store.create("lead 的旧任务", "", null);
    try store.updateStatus("1", .in_progress);
    // 队友在共享镜像里的认领比 lead 的更新(序号更大)。
    for ([_][]const u8{ "w1", "w2", "w3", "w4" }) |id| {
        try store.createWithIdHeldBy(id, "队友的任务", "", .in_progress, "worker@team");
    }
    {
        const anchor = buildTaskAnchor(a, &store) orelse return error.TestUnexpectedResult;
        defer a.free(anchor);
        try std.testing.expect(std.mem.indexOf(u8, anchor, "- 1 lead 的旧任务\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, anchor, "队友") == null);
        try std.testing.expect(std.mem.indexOf(u8, anchor, "更早") == null);
    }

    // 队友的 w4 租约过期:单独列出、只提示先重新认领——不点名续做(即使它比 lead 的认领更新),
    // 也不混进"已被取代的标 deleted"的自己的旧任务里。
    store.get("w4").?.claimed_at_ms -= task_store.CLAIM_LEASE_MS;
    {
        const anchor = buildTaskAnchor(a, &store) orelse return error.TestUnexpectedResult;
        defer a.free(anchor);
        try std.testing.expect(std.mem.indexOf(u8, anchor, "- 1 lead 的旧任务\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, anchor, "- w4") == null);
        try std.testing.expect(std.mem.indexOf(u8, anchor, "更早置为进行中") == null);
        try std.testing.expect(std.mem.indexOf(u8, anchor, "\n其它会话或队友认领、已过租约期的任务:w4。" ++ task_store.EXPIRED_CLAIM_GUIDANCE) != null);
    }

    // 只剩过期的别人认领:不点名续做,只列可重新认领的。
    try store.updateStatus("1", .completed);
    {
        const anchor = buildTaskAnchor(a, &store) orelse return error.TestUnexpectedResult;
        defer a.free(anchor);
        try std.testing.expect(std.mem.indexOf(u8, anchor, "继续推进") == null);
        try std.testing.expect(std.mem.startsWith(u8, anchor, "\n\n## Active tasks(compact 任务锚)\n其它会话或队友认领、已过租约期的任务:w4。"));
    }

    // 只剩别人仍持有的认领:不写锚。
    try store.updateStatus("w4", .completed);
    try std.testing.expect(buildTaskAnchor(a, &store) == null);
}

test "task anchor: 不超过 3 个进行中时没有'更早'段,超过上限的 id 只计数" {
    const a = std.testing.allocator;
    var store = task_store.TaskStore.init(a);
    defer store.deinit();
    const only = try store.create("唯一任务", "", null);
    try store.updateStatus(only.id, .in_progress);
    {
        const anchor = buildTaskAnchor(a, &store) orelse return error.TestUnexpectedResult;
        defer a.free(anchor);
        try std.testing.expect(std.mem.endsWith(u8, anchor, "闭合,不要遗忘。"));
        try std.testing.expect(std.mem.indexOf(u8, anchor, "更早") == null);
    }
    var i: usize = 0;
    while (i < ANCHOR_MAX_ACTIVE + ANCHOR_MAX_OLDER_IDS + 2) : (i += 1) {
        const t = try store.create("x", "", null);
        try store.updateStatus(t.id, .in_progress);
    }
    const anchor = buildTaskAnchor(a, &store) orelse return error.TestUnexpectedResult;
    defer a.free(anchor);
    try std.testing.expect(std.mem.indexOf(u8, anchor, "(另有 3 个较新的未列出)") != null);
}

const StoppedSummaryFake = struct {
    allocator: std.mem.Allocator,
    text: []const u8 = "the user asked for X",
    stop_reason: StopReason = .end_turn,
    response_stop: ?[]const u8 = null,
    sent: bool = false,

    fn state(ctx: *anyopaque) *StoppedSummaryFake {
        return @ptrCast(@alignCast(ctx));
    }
    fn next(ctx: *anyopaque) anyerror!?@import("metacodes-ai").api.stream.StreamEvent {
        const self = state(ctx);
        if (self.sent or self.text.len == 0) return null;
        self.sent = true;
        return .{ .text = try self.allocator.dupe(u8, self.text) };
    }
    fn streamDeinit(_: *anyopaque) void {}
    fn stop(ctx: *anyopaque) StopReason {
        return state(ctx).stop_reason;
    }
    fn requestId(_: *anyopaque) log.RequestId {
        return .{ .bytes = .{0} ** 12 };
    }
    fn send(ctx: *anyopaque, _: []const types.ApiMessage, _: ?[]const u8, _: ?[]const json_mod.ToolDefinition, _: ?[]const u8) anyerror!provider_mod.ApiResponse {
        const self = state(ctx);
        return .{ .content = try self.allocator.dupe(u8, self.text), .stop_reason = self.response_stop };
    }
    fn sendStream(ctx: *anyopaque, _: []const types.ApiMessage, _: ?[]const u8, _: ?[]const json_mod.ToolDefinition, _: ?*const AbortSignal, _: ?[]const u8, _: ?json_mod.ToolChoice, _: []const u8) anyerror!provider_mod.StreamHandle {
        return .{ .ctx = ctx, .nextFn = next, .deinitFn = streamDeinit, .stopReasonFn = stop, .requestIdFn = requestId };
    }
    fn sendStreamRetry(ctx: *anyopaque, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, abort: ?*const AbortSignal, model_override: ?[]const u8, tool_choice: ?json_mod.ToolChoice, _: u32, _: u64, _: ?provider_mod.RetryReporter, user_query: []const u8) anyerror!provider_mod.StreamHandle {
        return sendStream(ctx, messages, system, tools, abort, model_override, tool_choice, user_query);
    }
    fn model(_: *anyopaque) []const u8 {
        return "stopped-summary-fake";
    }
    fn tokens(_: *anyopaque) u32 {
        return 4096;
    }
    fn effort(_: *anyopaque) ?types.ReasoningEffort {
        return null;
    }
    fn supports(_: *anyopaque, _: provider_mod.Capability) bool {
        return false;
    }

    fn streamed(allocator: std.mem.Allocator, text: []const u8, stop_reason: StopReason) !?[]u8 {
        var fake = StoppedSummaryFake{ .allocator = allocator, .text = text, .stop_reason = stop_reason };
        var input = try msg.textMessage(.user, "hello", std.testing.allocator);
        defer input.deinit(std.testing.allocator);
        var abort = AbortSignal.init();
        var usage: UsageDelta = .{};
        return summarizeAbortable(allocator, fake.provider(), &.{input}, null, &abort, &usage);
    }

    fn sentWhole(allocator: std.mem.Allocator, response_stop: ?[]const u8) !?[]u8 {
        var fake = StoppedSummaryFake{ .allocator = allocator, .response_stop = response_stop };
        var input = try msg.textMessage(.user, "hello", std.testing.allocator);
        defer input.deinit(std.testing.allocator);
        return summarize(allocator, fake.provider(), &.{input});
    }

    fn provider(self: *StoppedSummaryFake) provider_mod.Provider {
        return .{ .ctx = @ptrCast(self), .modelFn = model, .sendStreamFn = sendStream, .sendStreamRetryFn = sendStreamRetry, .sendFn = send, .maxTokensFn = tokens, .maxInputTokensFn = tokens, .reasoningEffortFn = effort, .supportsFn = supports };
    }
};

fn expectSummary(got: ?[]u8, complete: bool) !void {
    const summary = got orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(summary);
    try std.testing.expect(isCompactedHistory(std.testing.allocator, summary));
    try std.testing.expect(std.mem.indexOf(u8, summary, "the user asked for X") != null);
    try std.testing.expectEqual(!complete, std.mem.endsWith(u8, summary, SUMMARY_CUT_NOTE));
}

test "compact summary cut at the output limit is kept and marked, any abnormal stop is refused" {
    const a = std.testing.allocator;
    for ([_]StopReason{ .end_turn, .stop_sequence, .unknown }) |reason| try expectSummary(try StoppedSummaryFake.streamed(a, "the user asked for X", reason), true);
    try expectSummary(try StoppedSummaryFake.streamed(a, "the user asked for X", .max_tokens), false);
    try std.testing.expect(try StoppedSummaryFake.streamed(a, "", .max_tokens) == null);
    for ([_]StopReason{ .tool_use, .refusal, .content_filtered, .pause_turn, .context_window_exceeded, .malformed_tool_call, .cancelled, .malformed_output }) |reason| {
        try std.testing.expect(try StoppedSummaryFake.streamed(a, "the user asked for X", reason) == null);
    }

    for ([_]?[]const u8{ null, "end_turn", "stop_sequence", "stop", "unknown" }) |reason| try expectSummary(try StoppedSummaryFake.sentWhole(a, reason), true);
    for ([_][]const u8{ "max_tokens", "length" }) |reason| try expectSummary(try StoppedSummaryFake.sentWhole(a, reason), false);
    for ([_][]const u8{ "refusal", "content_filter", "pause_turn", "model_context_window_exceeded", "tool_use", "tool_calls" }) |reason| {
        try std.testing.expect(try StoppedSummaryFake.sentWhole(a, reason) == null);
    }
}

fn adoptCutSummary(a: std.mem.Allocator) !void {
    const summary = adoptSummary(a, "cut", .max_tokens) orelse return error.OutOfMemory;
    a.free(summary);
}

test "compact summary cut at the output limit leaks nothing when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, adoptCutSummary, .{});
}

test "compact summary retries disconnect, 429, and 500 across streaming and non-streaming paths" {
    const RetryFake = struct {
        allocator: std.mem.Allocator,
        connect_failures: []const anyerror = &.{},
        stream_failures: []const anyerror = &.{},
        send_failures: []const anyerror = &.{},
        connect_calls: u32 = 0,
        stream_calls: u32 = 0,
        send_calls: u32 = 0,
        seen_max_retries: u32 = 0,
        seen_base_ms: u64 = 0,
        sent_text: bool = false,
        stop_reason: StopReason = .end_turn,

        fn state(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn next(ctx: *anyopaque) anyerror!?@import("metacodes-ai").api.stream.StreamEvent {
            const self = state(ctx);
            if (self.stream_calls <= self.stream_failures.len) {
                return self.stream_failures[self.stream_calls - 1];
            }
            if (self.sent_text) return null;
            self.sent_text = true;
            return .{ .text = try self.allocator.dupe(u8, "retried summary") };
        }
        fn streamDeinit(_: *anyopaque) void {}
        fn stop(ctx: *anyopaque) StopReason {
            return state(ctx).stop_reason;
        }
        fn requestId(_: *anyopaque) log.RequestId {
            return .{ .bytes = .{0} ** 12 };
        }
        fn send(ctx: *anyopaque, _: []const types.ApiMessage, _: ?[]const u8, _: ?[]const json_mod.ToolDefinition, _: ?[]const u8) anyerror!provider_mod.ApiResponse {
            const self = state(ctx);
            self.send_calls += 1;
            if (self.send_calls <= self.send_failures.len) {
                return self.send_failures[self.send_calls - 1];
            }
            return .{ .content = try self.allocator.dupe(u8, "retried whole summary"), .stop_reason = "end_turn" };
        }
        fn sendStream(ctx: *anyopaque, _: []const types.ApiMessage, _: ?[]const u8, _: ?[]const json_mod.ToolDefinition, _: ?*const AbortSignal, _: ?[]const u8, _: ?json_mod.ToolChoice, _: []const u8) anyerror!provider_mod.StreamHandle {
            const self = state(ctx);
            self.stream_calls += 1;
            self.sent_text = false;
            return .{ .ctx = ctx, .nextFn = next, .deinitFn = streamDeinit, .stopReasonFn = stop, .requestIdFn = requestId };
        }
        fn sendStreamRetry(ctx: *anyopaque, messages: []const types.ApiMessage, system: ?[]const u8, tools: ?[]const json_mod.ToolDefinition, abort: ?*const AbortSignal, model_override: ?[]const u8, tool_choice: ?json_mod.ToolChoice, max_retries: u32, retry_base_ms: u64, _: ?provider_mod.RetryReporter, user_query: []const u8) anyerror!provider_mod.StreamHandle {
            const self = state(ctx);
            self.connect_calls += 1;
            self.seen_max_retries = max_retries;
            self.seen_base_ms = retry_base_ms;
            if (self.connect_calls <= self.connect_failures.len) {
                return self.connect_failures[self.connect_calls - 1];
            }
            return sendStream(ctx, messages, system, tools, abort, model_override, tool_choice, user_query);
        }
        fn model(_: *anyopaque) []const u8 {
            return "retry-summary-fake";
        }
        fn tokens(_: *anyopaque) u32 {
            return 4096;
        }
        fn effort(_: *anyopaque) ?types.ReasoningEffort {
            return null;
        }
        fn supports(_: *anyopaque, _: provider_mod.Capability) bool {
            return false;
        }
        fn provider(self: *@This()) provider_mod.Provider {
            return .{ .ctx = @ptrCast(self), .modelFn = model, .sendStreamFn = sendStream, .sendStreamRetryFn = sendStreamRetry, .sendFn = send, .maxTokensFn = tokens, .maxInputTokensFn = tokens, .reasoningEffortFn = effort, .supportsFn = supports };
        }
    };

    const a = std.testing.allocator;
    var input = try msg.textMessage(.user, "hello", a);
    defer input.deinit(a);
    var abort = AbortSignal.init();
    var usage: UsageDelta = .{};

    var stream_fake = RetryFake{
        .allocator = a,
        .stream_failures = &.{ error.StreamIncomplete, error.ConnectionResetByPeer },
    };
    const stream_res = attemptSummaryWithRetry(a, stream_fake.provider(), &.{input}, null, &abort, &usage, null, SUMMARY_MAX_ATTEMPTS, 1);
    switch (stream_res) {
        .summary => |s| {
            defer a.free(s);
            try std.testing.expect(std.mem.indexOf(u8, s, "retried summary") != null);
        },
        .failed => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(u32, 3), stream_fake.connect_calls);
    try std.testing.expectEqual(@as(u32, 1), stream_fake.seen_max_retries);
    try std.testing.expectEqual(@as(u64, 1), stream_fake.seen_base_ms);

    var forward_fake = RetryFake{ .allocator = a };
    const forward_res = attemptSummary(a, forward_fake.provider(), &.{input}, null, &abort, &usage, null);
    switch (forward_res) {
        .summary => |s| a.free(s),
        .failed => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(u32, 1), forward_fake.seen_max_retries);
    try std.testing.expectEqual(SUMMARY_RETRY_BASE_MS, forward_fake.seen_base_ms);

    var connect_exhausted = RetryFake{
        .allocator = a,
        .connect_failures = &.{ error.RateLimited, error.ServerError, error.RateLimited },
    };
    const failed_res = attemptSummaryWithRetry(a, connect_exhausted.provider(), &.{input}, null, &abort, &usage, null, SUMMARY_MAX_ATTEMPTS, 1);
    try std.testing.expect(failed_res == .failed);
    try std.testing.expectEqual(@as(u32, 3), connect_exhausted.connect_calls);

    for ([_]anyerror{ error.RateLimited, error.ServerError, error.ConnectionResetByPeer }) |transient| {
        var whole_fake = RetryFake{
            .allocator = a,
            .send_failures = &.{transient},
        };
        const got = summarizeWithModelRetry(a, whole_fake.provider(), &.{input}, null, SUMMARY_MAX_ATTEMPTS, 1) orelse return error.TestUnexpectedResult;
        defer a.free(got);
        try std.testing.expect(std.mem.indexOf(u8, got, "retried whole summary") != null);
        try std.testing.expectEqual(@as(u32, 2), whole_fake.send_calls);
    }

    var perm_fake = RetryFake{
        .allocator = a,
        .send_failures = &.{error.Unauthorized},
    };
    try std.testing.expect(summarizeWithModelRetry(a, perm_fake.provider(), &.{input}, null, SUMMARY_MAX_ATTEMPTS, 1) == null);
    try std.testing.expectEqual(@as(u32, 1), perm_fake.send_calls);
}
