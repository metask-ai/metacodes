//! # Metask 网关接入
//!
//! Metask 网关统一推理档位方言，覆盖 `/v1/messages`（Anthropic Messages）与
//! `/v1/chat/completions`（OpenAI Chat Completions）两条 wire。网关负责把统一的
//! 7 值推理档位翻译为各上游私有参数，客户端不再按模型名启用家族方言或裁剪词表。
//!
//! ## 接入点
//!
//! - Provider：`packages/ai/src/provider/profiles/metask.zig`（默认 `https://napi.metask-ai.com`，
//!   `/v1/messages`）与 `Host.ingestMetask`（登录态网关 `https://www.metask-ai.com`，同时注册
//!   `/v1/messages` 与 `/v1/chat/completions`）。
//! - 只能由路由声明（`.dialect = .metask`），不参与按模型名推断。
//!
//! ## 协议
//!
//! - `anthropic_messages`（`/v1/messages`）与 `openai_chat`（`/v1/chat/completions`）。
//! - 鉴权：`Authorization: Bearer <token>`。
//!
//! ## 思考与推理
//!
//! - 未选择（`null`）：两条 wire 均不写任何推理字段。
//! - 目录已知不支持/未翻译/常开推理的模型：两条 wire 均省略全部推理字段（含 `.none`）。
//! - 关闭（`.none`）：其余模型在 `/v1/messages` 写 `"thinking":{"type":"disabled"}`（不写
//!   `output_config`）；`/v1/chat/completions` 写 `"reasoning_effort":"none"`。
//! - 正向档位（`minimal` / `low` / `medium` / `high` / `xhigh` / `max`）：`/v1/messages`
//!   按原词写 `"output_config":{"effort":"<word>"},"thinking":{"type":"adaptive"}`；
//!   `/v1/chat/completions` 按原词写 `"reasoning_effort":"<word>"`。
//! - 绕开 `GlmAnthropic`、`glm53_effort_vocabulary`、`claude.effortName` 映射与全部
//!   OpenAI 家族方言（`glm`/`deepseek`/`kimi`/`qwen`/`minimax`/`mistral`）。
//!
//! ## 回传与缓存
//!
//! - `/v1/messages` 保持现有 `thinking_delta` 解析且不回传无签名 thinking 块；
//!   `cache_control` 由 `request.zig` 放置。
//! - `/v1/chat/completions` 解析 `delta.reasoning_content` 并在多轮工具历史中以
//!   `reasoning_content` 回传非空思考内容。
//!
//! ## 已知差异
//!
//! - 不注入 `STRICT_SKILL_SECTION_MARKER`，不强制改写首轮 `tool_choice`，不锁定采样参数。
//! - 图像输入按家族表并由目录/Host 声明覆盖。
//!
//! ## 来源
//!
//! - https://www.metask-ai.com（2026-12 Metask 网关统一推理档位契约）

const std = @import("std");
const types = @import("../../types.zig");
const util_json = @import("metacodes-base").util.json;
const model_adapter = @import("../model_adapter.zig");
const dialect_mod = @import("../dialect.zig");
const compat = @import("openai_compat.zig");
const claude = @import("claude.zig");
const Vendor = @import("../../provider/vendor.zig").Vendor;
const metask_reasoning = @import("../../provider/metask_reasoning.zig");

const Dialect = dialect_mod.Dialect;
const ModelProfile = model_adapter.ModelProfile;
const ProviderKind = model_adapter.ProviderKind;
const ReasoningEffort = types.ReasoningEffort;

pub const vendor: Vendor = .metask;

pub fn claims(kind: ProviderKind, model: []const u8) bool {
    _ = kind;
    _ = model;
    return false;
}

pub fn dialect(kind: ProviderKind, model: []const u8) ?Dialect {
    _ = model;
    return switch (kind) {
        .anthropic => compat.ready(Messages.dialect),
        .openai => compat.ready(Chat.dialect),
        else => null,
    };
}

pub fn messagesProfile(model: []const u8) ModelProfile {
    var p = model_adapter.profileFor(.anthropic, model);
    p.glm53_effort_vocabulary = false;
    return p;
}

pub fn openaiProfile(model: []const u8) ModelProfile {
    const family = model_adapter.familyImageInput(model);
    return .{
        .thinking_mode = .openai_effort,
        .effort_levels = .full,
        .returns_reasoning_content = true,
        .echoes_reasoning_content = true,
        .supports_image_input = family orelse false,
        .image_input_source = if (family != null) .model_family else .unknown,
    };
}

pub fn serializeRequestFields(
    fields: metask_reasoning.RequestFields,
    out: *std.ArrayList(u8),
    a: std.mem.Allocator,
) anyerror!void {
    switch (fields) {
        .omit => {},
        .anthropic_messages => |msg| switch (msg) {
            .disable => try out.appendSlice(a, ",\"thinking\":{\"type\":\"disabled\"}"),
            .effort => |e| {
                try out.appendSlice(a, ",\"output_config\":{\"effort\":");
                try util_json.serializeString(e.name(), out, a);
                try out.appendSlice(a, "},\"thinking\":{\"type\":\"adaptive\"}");
            },
        },
        .openai_chat_completions => |chat| {
            try compat.appendStringField(out, a, "reasoning_effort", chat.reasoning_effort.name());
        },
        .openai_responses => |resp| {
            try out.appendSlice(a, ",\"reasoning\":{\"effort\":");
            try util_json.serializeString(resp.effort.name(), out, a);
            try out.append(a, '}');
        },
    }
}

const Messages = struct {
    fn serializeThinking(ctx: *anyopaque, p: ModelProfile, effort: ?ReasoningEffort, out: *std.ArrayList(u8), a: std.mem.Allocator) anyerror!void {
        _ = ctx;
        if (p.thinking_switch == .unsupported) return;
        try serializeRequestFields(metask_reasoning.requestFieldsFor(effort, .anthropic_messages), out, a);
    }

    fn profile(ctx: *anyopaque, kind: ProviderKind, model: []const u8) ModelProfile {
        _ = ctx;
        _ = kind;
        return messagesProfile(model);
    }

    const dialect = blk: {
        var d = claude.wire;
        d.serializeThinkingFn = serializeThinking;
        d.profileFn = profile;
        break :blk d;
    };
};

const Chat = struct {
    fn serializeThinking(ctx: *anyopaque, p: ModelProfile, effort: ?ReasoningEffort, out: *std.ArrayList(u8), a: std.mem.Allocator) anyerror!void {
        _ = ctx;
        if (p.thinking_switch == .unsupported) return;
        try serializeRequestFields(metask_reasoning.requestFieldsFor(effort, .openai_chat_completions), out, a);
    }

    fn profile(ctx: *anyopaque, kind: ProviderKind, model: []const u8) ModelProfile {
        _ = ctx;
        return if (kind == .openai) openaiProfile(model) else messagesProfile(model);
    }

    const dialect = blk: {
        var d = compat.base;
        d.serializeThinkingFn = serializeThinking;
        d.profileFn = profile;
        break :blk d;
    };
};

const capability_activation = @import("../capability_activation.zig");

test "metask dialect does not claim any model by name" {
    inline for (.{ ProviderKind.anthropic, ProviderKind.openai, ProviderKind.gemini, ProviderKind.bedrock, ProviderKind.other }) |kind| {
        try std.testing.expect(!claims(kind, "claude-sonnet-4-6"));
        try std.testing.expect(!claims(kind, "glm-5.3-flash"));
        try std.testing.expect(!claims(kind, "DeepSeek-V4.1-Flash-1017"));
        try std.testing.expect(!claims(kind, "hy4-flash"));
        try std.testing.expect(!claims(kind, "mimo-v2.6-pro"));
        try std.testing.expect(!claims(kind, "gemini-3.8-flash"));
    }
    try std.testing.expect(dialect(.gemini, "gemini-3.8-flash") == null);
}

test "metask /v1/messages serializes unchosen, none unconditionally, and all six positive efforts verbatim" {
    const a = std.testing.allocator;
    const d = dialect(.anthropic, "glm-5.3-flash").?;
    const p = d.profileFor(.anthropic, "glm-5.3-flash");
    try std.testing.expect(!p.glm53_effort_vocabulary);
    try std.testing.expectEqual(model_adapter.ThinkingSwitch.family, p.thinking_switch);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);

    try d.serializeThinking(p, null, &out, a);
    try std.testing.expectEqualStrings("", out.items);

    out.clearRetainingCapacity();
    try d.serializeThinking(p, .none, &out, a);
    try std.testing.expectEqualStrings(",\"thinking\":{\"type\":\"disabled\"}", out.items);

    inline for (.{
        .{ ReasoningEffort.minimal, "minimal" },
        .{ ReasoningEffort.low, "low" },
        .{ ReasoningEffort.medium, "medium" },
        .{ ReasoningEffort.high, "high" },
        .{ ReasoningEffort.xhigh, "xhigh" },
        .{ ReasoningEffort.max, "max" },
    }) |case| {
        out.clearRetainingCapacity();
        try d.serializeThinking(p, case[0], &out, a);
        try std.testing.expectEqualStrings(
            ",\"output_config\":{\"effort\":\"" ++ case[1] ++ "\"},\"thinking\":{\"type\":\"adaptive\"}",
            out.items,
        );
    }
}

test "metask /v1/messages bypasses GlmAnthropic system rewrite and required-first tool_choice" {
    const a = std.testing.allocator;
    const d = dialect(.anthropic, "glm-5.3-flash").?;
    const p = d.profileFor(.anthropic, "glm-5.3-flash");
    var system: std.ArrayList(u8) = .empty;
    defer system.deinit(a);
    try system.appendSlice(a, "base\n\n# Available skills\n- verify: bounded review");
    try d.activateCapabilities(p, .{ .skill_tool = true }, &system, a);
    try std.testing.expect(std.mem.indexOf(u8, system.items, capability_activation.STRICT_SKILL_SECTION_MARKER) == null);
    const required = dialect_mod.VisibleCapabilities{
        .skill_tool = true,
        .required_first = .{
            .tool_name = "Skill",
            .argument_name = "name",
            .argument_value = "verify-change",
        },
    };
    try std.testing.expect(d.routeToolChoice(p, required, false, null) == null);
}

test "metask /v1/chat/completions serializes unified reasoning_effort and preserves reasoning_content" {
    const a = std.testing.allocator;
    const d = dialect(.openai, "glm-5.3-flash").?;
    const p = d.profileFor(.openai, "glm-5.3-flash");
    try std.testing.expect(!p.fixed_sampling);
    try std.testing.expect(!p.cannot_disable_thinking);
    try std.testing.expect(!p.glm53_effort_vocabulary);
    try std.testing.expectEqual(model_adapter.ToolChoiceSupport.full, p.tool_choice_support);
    try std.testing.expectEqual(model_adapter.ResponseFormatSupport.json_schema, p.response_format_support);
    try std.testing.expect(p.returns_reasoning_content);
    try std.testing.expect(p.echoes_reasoning_content);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);

    try d.serializeThinking(p, null, &out, a);
    try std.testing.expectEqualStrings("", out.items);

    inline for (.{
        .{ ReasoningEffort.none, "none" },
        .{ ReasoningEffort.minimal, "minimal" },
        .{ ReasoningEffort.low, "low" },
        .{ ReasoningEffort.medium, "medium" },
        .{ ReasoningEffort.high, "high" },
        .{ ReasoningEffort.xhigh, "xhigh" },
        .{ ReasoningEffort.max, "max" },
    }) |case| {
        out.clearRetainingCapacity();
        try d.serializeThinking(p, case[0], &out, a);
        try std.testing.expectEqualStrings(",\"reasoning_effort\":\"" ++ case[1] ++ "\"", out.items);
    }

    const delta = (try d.extractThinkingDelta("{\"delta\":{\"reasoning_content\":\"step\\n1\"}}", a)).?;
    defer a.free(delta);
    try std.testing.expectEqualStrings("step\n1", delta);
}

test "metask serializeRequestFields supports openai_responses wire alignment" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);

    try serializeRequestFields(metask_reasoning.requestFieldsFor(null, .openai_responses), &out, a);
    try std.testing.expectEqualStrings("", out.items);

    out.clearRetainingCapacity();
    try serializeRequestFields(metask_reasoning.requestFieldsFor(.none, .openai_responses), &out, a);
    try std.testing.expectEqualStrings(",\"reasoning\":{\"effort\":\"none\"}", out.items);

    out.clearRetainingCapacity();
    try serializeRequestFields(metask_reasoning.requestFieldsFor(.xhigh, .openai_responses), &out, a);
    try std.testing.expectEqualStrings(",\"reasoning\":{\"effort\":\"xhigh\"}", out.items);
}

test "metask dialect suppresses all reasoning fields on both wires when catalog marks thinking_switch unsupported" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);

    inline for (.{ ProviderKind.anthropic, ProviderKind.openai }) |kind| {
        var d = dialect(kind, "gemini-3.8-flash").?;
        d.declareThinkingSwitch(.unsupported);
        const p = d.profileFor(kind, "gemini-3.8-flash");
        try std.testing.expectEqual(model_adapter.ThinkingSwitch.unsupported, p.thinking_switch);
        inline for (.{ @as(?ReasoningEffort, null), ReasoningEffort.none, ReasoningEffort.minimal, ReasoningEffort.medium, ReasoningEffort.high, ReasoningEffort.max }) |effort| {
            out.clearRetainingCapacity();
            try d.serializeThinking(p, effort, &out, a);
            try std.testing.expectEqualStrings("", out.items);
        }
    }
}
