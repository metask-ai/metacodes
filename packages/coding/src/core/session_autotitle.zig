const std = @import("std");
const ai = @import("metacodes-ai");
const base = @import("metacodes-base");
const utf8 = base.util.utf8;
const pricing = base.util.pricing;
const model_name = base.api.model_name;
const bedrock_dialect = ai.api.dialects.bedrock;
const kimi_dialect = ai.api.dialects.kimi;
const provider_registry = ai.provider.registry;

pub const MAX_USER_EXCERPT_BYTES: usize = 1_000;
pub const MAX_ASSISTANT_EXCERPT_BYTES: usize = 400;
pub const MAX_STREAM_TEXT_BYTES: usize = 256;
pub const ANTHROPIC_MAX_TOKENS_OVERRIDE: u32 = 64;
pub const TITLE_MAX_BYTES: usize = 80;
pub const MAX_CJK_DISPLAY_COLS: usize = 40;
pub const MAX_ASCII_DISPLAY_COLS: usize = 48;
pub const DEFAULT_TIMEOUT_MS: u64 = 6_000;
pub const DEFAULT_STREAM_IDLE_TIMEOUT_MS: u64 = 4_000;
pub const ESTIMATED_INPUT_TOKENS: u64 = 600;
pub const ESTIMATED_OUTPUT_TOKENS: u64 = 64;
pub const FALLBACK_ESTIMATED_COST_USD: f64 = 0.005;
pub const METASK_HAIKU_MODEL_ID: []const u8 = "claude-haiku-4-5-20251001";

pub const SYSTEM_PROMPT: []const u8 =
    "Generate a concise session title summarizing the user's task. Match the user's primary language (Chinese: 6-15 characters; English: 3-7 words). Output the title text only: no quotes, no markdown, no prefix like \"Title:\", no trailing punctuation.";

pub const Wire = enum {
    anthropic_messages,
    openai_chat,
    openai_responses,
    gemini_generate_content,
    bedrock_converse,

    pub fn fromProvider(kind: ai.types.ProviderKind, openai_protocol: ai.types.OpenAIProtocol) Wire {
        return switch (kind) {
            .anthropic => .anthropic_messages,
            .openai => switch (openai_protocol) {
                .chat_completions => .openai_chat,
                .responses => .openai_responses,
            },
            .gemini => .gemini_generate_content,
            .bedrock => .bedrock_converse,
        };
    }
};

pub const SelectionInput = struct {
    provider_id: ?[]const u8,
    wire: Wire,
    current_model: []const u8,
    base_url: ?[]const u8 = null,
    custom_base_url: bool = false,
    catalog: ?*const ai.api.catalog.Catalog = null,
    gateway_catalog: ?*const ai.api.catalog.Catalog = null,
};

pub const Transport = enum {
    session_route,
    metask_gateway_messages,
};

pub const Selection = struct {
    model: []const u8,
    reasoning_effort: ai.types.ReasoningEffort,
    max_tokens_override: ?u32,
    transport: Transport = .session_route,
};

pub const metask_title_borrows_across_vendors = false;

const METASK_CHAT_PATH = "/v1/chat/completions";
const METASK_MESSAGES_PATH = "/v1/messages";
const LIGHTWEIGHT_MARKERS = [_][]const u8{ "haiku", "flash", "lite", "mini", "nano" };

pub fn metaskGatewayMessagesReachable(wire: Wire, base_url: ?[]const u8) bool {
    return switch (wire) {
        .anthropic_messages => true,
        .openai_chat => if (base_url) |url| std.mem.endsWith(u8, std.mem.trimEnd(u8, url, "/"), METASK_CHAT_PATH) else false,
        .openai_responses, .gemini_generate_content, .bedrock_converse => false,
    };
}

pub fn metaskChatToMessagesUrl(allocator: std.mem.Allocator, base_url: ?[]const u8) error{OutOfMemory}!?[]u8 {
    const url = std.mem.trimEnd(u8, base_url orelse return null, "/");
    if (!std.mem.endsWith(u8, url, METASK_CHAT_PATH)) return null;
    return try std.fmt.allocPrint(allocator, "{s}" ++ METASK_MESSAGES_PATH, .{url[0 .. url.len - METASK_CHAT_PATH.len]});
}

fn titleCapableEntry(entry: ai.api.catalog.Catalog.Entry) bool {
    if (entry.messages != true) return false;
    return switch (entry.reasoning_off) {
        .can_disable, .no_reasoning => true,
        .unknown => false,
    };
}

fn modelVendorKey(model: []const u8) []const u8 {
    var end: usize = 0;
    while (end < model.len and std.ascii.isAlphabetic(model[end])) : (end += 1) {}
    return model[0..end];
}

fn isLightweightModel(model: []const u8) bool {
    for (LIGHTWEIGHT_MARKERS) |marker| {
        if (std.ascii.indexOfIgnoreCase(model, marker) != null) return true;
    }
    return false;
}

fn gatewayTitleSelection(model: []const u8) Selection {
    return .{
        .model = model,
        .reasoning_effort = .none,
        .max_tokens_override = ANTHROPIC_MAX_TOKENS_OVERRIDE,
        .transport = .metask_gateway_messages,
    };
}

fn selectFromGatewayCatalog(catalog: *const ai.api.catalog.Catalog, current_model: []const u8) ?Selection {
    for (catalog.entries.items) |entry| {
        if (!model_name.eqlIgnoreCase(entry.model_id, current_model)) continue;
        if (titleCapableEntry(entry)) return gatewayTitleSelection(entry.model_id);
        break;
    }
    const vendor = modelVendorKey(current_model);
    if (vendor.len > 0) {
        for (catalog.entries.items) |entry| {
            if (!titleCapableEntry(entry) or !isLightweightModel(entry.model_id)) continue;
            if (!std.ascii.eqlIgnoreCase(modelVendorKey(entry.model_id), vendor)) continue;
            return gatewayTitleSelection(entry.model_id);
        }
    }
    if (metask_title_borrows_across_vendors) {
        for (catalog.entries.items) |entry| {
            if (titleCapableEntry(entry) and isLightweightModel(entry.model_id)) return gatewayTitleSelection(entry.model_id);
        }
    }
    return null;
}

pub const EnablementInput = struct {
    persist_transcript: bool = true,
    is_headless: bool = false,
    agent_depth: u8 = 0,
    is_teammate: bool = false,
    tty_skip_model: bool = false,
    explicit_override: ?bool = null,
    env_override: ?bool = null,
    config_auto_title: ?bool = null,
};

pub fn resolveEnabled(input: EnablementInput) bool {
    if (!input.persist_transcript) return false;
    if (input.is_headless) return false;
    if (input.agent_depth > 0) return false;
    if (input.is_teammate) return false;
    if (input.tty_skip_model) return false;
    if (input.explicit_override) |v| return v;
    if (input.env_override) |v| return v;
    if (input.config_auto_title) |v| return v;
    return true;
}

pub fn adoptsTitleStop(stop: ai.api.stream.StopReason) bool {
    return switch (stop) {
        .end_turn, .stop_sequence, .unknown => true,
        .tool_use,
        .max_tokens,
        .pause_turn,
        .refusal,
        .content_filtered,
        .context_window_exceeded,
        .malformed_tool_call,
        .malformed_output,
        .cancelled,
        => false,
    };
}

pub fn parseEnvBool(raw: []const u8) ?bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(trimmed, "1") or std.ascii.eqlIgnoreCase(trimmed, "true")) return true;
    if (std.ascii.eqlIgnoreCase(trimmed, "0") or std.ascii.eqlIgnoreCase(trimmed, "false")) return false;
    return null;
}

fn trimTrailingSlash(url: []const u8) []const u8 {
    return std.mem.trimEnd(u8, url, "/");
}

pub fn isBuiltinDefaultBaseUrl(provider_id: []const u8, base_url: []const u8) bool {
    const needle = trimTrailingSlash(base_url);
    if (needle.len == 0) return true;
    for (provider_registry.BUILTIN_PROFILES) |profile| {
        if (!std.ascii.eqlIgnoreCase(profile.id.slice(), provider_id)) continue;
        for (profile.channels) |channel| {
            const chan = trimTrailingSlash(channel.base_url);
            if (std.ascii.eqlIgnoreCase(chan, needle)) return true;
            if (std.ascii.startsWithIgnoreCase(needle, chan) and
                needle.len > chan.len and
                std.ascii.eqlIgnoreCase(needle[chan.len..], "/v1/messages"))
            {
                return true;
            }
        }
        return false;
    }
    return false;
}

fn hasEffectiveCustomBaseUrl(provider_id: []const u8, input: SelectionInput) bool {
    if (input.custom_base_url) return true;
    const url = input.base_url orelse return false;
    if (url.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(provider_id, "bedrock")) {
        return !std.ascii.startsWithIgnoreCase(url, "https://bedrock-runtime.");
    }
    return !isBuiltinDefaultBaseUrl(provider_id, url);
}

fn catalogHasMessagesModel(catalog: *const ai.api.catalog.Catalog, target: []const u8) bool {
    for (catalog.entries.items) |entry| {
        if (!model_name.eqlIgnoreCase(entry.model_id, target)) continue;
        if (entry.messages == false) return false;
        return true;
    }
    return false;
}

const ClaudeLine = enum { opus, sonnet, haiku };

fn hasPrefixIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(haystack, prefix);
}

fn isVersionBoundary(b: u8) bool {
    return b == '-' or b == '.' or b == ':' or b == '@';
}

fn knownClaudeGeneration(model: []const u8) ?bedrock_dialect.ClaudeGeneration {
    const idx = std.ascii.indexOfIgnoreCase(model, "claude-") orelse return null;
    const rest = model[idx + "claude-".len ..];

    if (rest.len >= 2 and rest[0] == '3' and (rest[1] == '-' or rest[1] == '.')) {
        const tail = rest[2..];
        if (hasPrefixIgnoreCase(tail, "haiku") or hasPrefixIgnoreCase(tail, "sonnet") or hasPrefixIgnoreCase(tail, "opus")) {
            return .none;
        }
        if (tail.len >= 2 and tail[0] == '5' and (tail[1] == '-' or tail[1] == '.')) {
            const sub = tail[2..];
            if (hasPrefixIgnoreCase(sub, "haiku") or hasPrefixIgnoreCase(sub, "sonnet") or hasPrefixIgnoreCase(sub, "opus")) {
                return .none;
            }
        }
        if (tail.len >= 2 and tail[0] == '7' and (tail[1] == '-' or tail[1] == '.')) {
            const sub = tail[2..];
            if (hasPrefixIgnoreCase(sub, "sonnet") or hasPrefixIgnoreCase(sub, "haiku") or hasPrefixIgnoreCase(sub, "opus")) {
                return .budgeted;
            }
        }
        return null;
    }

    const lines = [_]struct { []const u8, ClaudeLine }{
        .{ "opus-", .opus },
        .{ "sonnet-", .sonnet },
        .{ "haiku-", .haiku },
    };
    for (lines) |row| {
        if (!hasPrefixIgnoreCase(rest, row[0])) continue;
        const ver = rest[row[0].len..];
        var i: usize = 0;
        var major: u32 = 0;
        while (i < ver.len and std.ascii.isDigit(ver[i])) : (i += 1) {
            major = major *| 10 +| (ver[i] - '0');
        }
        if (i == 0 or i > 2) return null;
        if (i < ver.len and !isVersionBoundary(ver[i])) return null;

        var minor: u32 = 0;
        if (i < ver.len and (ver[i] == '-' or ver[i] == '.')) {
            var j = i + 1;
            var digits: usize = 0;
            var value: u32 = 0;
            while (j < ver.len and std.ascii.isDigit(ver[j])) : (j += 1) {
                value = value *| 10 +| (ver[j] - '0');
                digits += 1;
            }
            if (digits >= 1 and digits <= 2) {
                if (j < ver.len and !isVersionBoundary(ver[j])) return null;
                minor = value;
            } else if (digits == 8) {
                if (j < ver.len and !isVersionBoundary(ver[j])) return null;
                minor = 0;
            } else if (digits == 0 and j < ver.len and (ver[j] == 'v' or ver[j] == 'V')) {
                minor = 0;
            } else {
                return null;
            }
        }

        if (major == 3) return .none;
        if (major == 4) {
            if (minor <= 5) return .budgeted;
            if (minor <= 8) return .adaptive;
            return null;
        }
        if (major == 5) {
            if (minor == 0) return .adaptive_default_on;
            if (minor == 5 and row[1] == .haiku) return .adaptive_default_on;
            return null;
        }
        return null;
    }
    return null;
}

fn isMetaskDisableableClaude(model: []const u8) bool {
    const gen = knownClaudeGeneration(model) orelse return false;
    return switch (gen) {
        .none, .budgeted, .adaptive => true,
        .adaptive_default_on, .adaptive_only => false,
    };
}

fn isBedrockControllableClaude(model: []const u8) bool {
    const gen = knownClaudeGeneration(model) orelse return false;
    return switch (gen) {
        .none, .budgeted, .adaptive, .adaptive_default_on => true,
        .adaptive_only => false,
    };
}

fn maxTokensForWire(wire: Wire) ?u32 {
    return switch (wire) {
        .anthropic_messages, .bedrock_converse => ANTHROPIC_MAX_TOKENS_OVERRIDE,
        .openai_chat, .openai_responses, .gemini_generate_content => null,
    };
}

pub fn selectProfile(input: SelectionInput) ?Selection {
    const provider_id = input.provider_id orelse return null;
    if (provider_id.len == 0 or input.current_model.len == 0) return null;
    const custom_url = hasEffectiveCustomBaseUrl(provider_id, input);

    if (std.ascii.eqlIgnoreCase(provider_id, "gemini")) {
        if (!custom_url) {
            return .{
                .model = "gemini-3.8-flash",
                .reasoning_effort = .low,
                .max_tokens_override = null,
            };
        }
        if (!model_name.containsIgnoreCase(input.current_model, "gemini")) return null;
        return .{
            .model = input.current_model,
            .reasoning_effort = .low,
            .max_tokens_override = null,
        };
    }

    if (std.ascii.eqlIgnoreCase(provider_id, "deepseek")) {
        if (!custom_url) {
            return .{
                .model = "deepseek-flash",
                .reasoning_effort = .none,
                .max_tokens_override = maxTokensForWire(input.wire),
            };
        }
        if (!model_name.containsIgnoreCase(input.current_model, "deepseek")) return null;
        return .{
            .model = input.current_model,
            .reasoning_effort = .none,
            .max_tokens_override = maxTokensForWire(input.wire),
        };
    }

    if (std.ascii.eqlIgnoreCase(provider_id, "qwen")) {
        if (!custom_url) {
            return .{
                .model = "qwen3.8-flash",
                .reasoning_effort = .none,
                .max_tokens_override = maxTokensForWire(input.wire),
            };
        }
        if (!model_name.containsIgnoreCase(input.current_model, "qwen")) return null;
        return .{
            .model = input.current_model,
            .reasoning_effort = .none,
            .max_tokens_override = maxTokensForWire(input.wire),
        };
    }

    if (std.ascii.eqlIgnoreCase(provider_id, "minimax")) {
        if (!custom_url) {
            return .{
                .model = "MiniMax-M3.1-Flash",
                .reasoning_effort = .low,
                .max_tokens_override = maxTokensForWire(input.wire),
            };
        }
        if (!model_name.containsIgnoreCase(input.current_model, "minimax")) return null;
        return .{
            .model = input.current_model,
            .reasoning_effort = .low,
            .max_tokens_override = maxTokensForWire(input.wire),
        };
    }

    if (std.ascii.eqlIgnoreCase(provider_id, "zai-coding-plan")) {
        if (!custom_url) {
            return .{
                .model = "glm-5.3-flash",
                .reasoning_effort = .low,
                .max_tokens_override = maxTokensForWire(input.wire),
            };
        }
        if (!model_name.containsIgnoreCase(input.current_model, "glm")) return null;
        return .{
            .model = input.current_model,
            .reasoning_effort = .low,
            .max_tokens_override = maxTokensForWire(input.wire),
        };
    }

    if (std.ascii.eqlIgnoreCase(provider_id, "metask")) {
        if (input.gateway_catalog) |catalog| {
            if (!metaskGatewayMessagesReachable(input.wire, input.base_url)) return null;
            return selectFromGatewayCatalog(catalog, input.current_model);
        }
        if (input.wire != .anthropic_messages) return null;
        if (!custom_url) {
            if (input.catalog) |cat| {
                if (catalogHasMessagesModel(cat, METASK_HAIKU_MODEL_ID)) {
                    return .{
                        .model = METASK_HAIKU_MODEL_ID,
                        .reasoning_effort = .none,
                        .max_tokens_override = ANTHROPIC_MAX_TOKENS_OVERRIDE,
                    };
                }
            }
        }
        if (isMetaskDisableableClaude(input.current_model)) {
            return .{
                .model = input.current_model,
                .reasoning_effort = .none,
                .max_tokens_override = ANTHROPIC_MAX_TOKENS_OVERRIDE,
            };
        }
        return null;
    }

    if (std.ascii.eqlIgnoreCase(provider_id, "bedrock")) {
        if (!isBedrockControllableClaude(input.current_model)) return null;
        return .{
            .model = input.current_model,
            .reasoning_effort = .none,
            .max_tokens_override = ANTHROPIC_MAX_TOKENS_OVERRIDE,
        };
    }

    if (std.ascii.eqlIgnoreCase(provider_id, "kimi")) {
        const profile = kimi_dialect.openaiProfile(input.current_model);
        if (profile.cannot_disable_thinking) return null;
        return .{
            .model = input.current_model,
            .reasoning_effort = .none,
            .max_tokens_override = maxTokensForWire(input.wire),
        };
    }

    return null;
}

pub fn inferProviderId(
    explicit_provider_id: ?[]const u8,
    provider_kind: ai.types.ProviderKind,
    dialect: ai.provider.vendor.Declaration,
    base_url: ?[]const u8,
) ?[]const u8 {
    if (explicit_provider_id) |pid| {
        if (pid.len > 0) return pid;
    }
    if (dialect.route) |vendor| {
        return switch (vendor) {
            .metask => "metask",
            .deepseek => "deepseek",
            .qwen => "qwen",
            .minimax => "minimax",
            .glm => "zai-coding-plan",
            .gemini => "gemini",
            .kimi => "kimi",
            .openrouter => "openrouter",
            .openai => "openai",
            .claude => if (provider_kind == .bedrock)
                "bedrock"
            else if (base_url == null or isBuiltinDefaultBaseUrl("metask", base_url.?))
                "metask"
            else
                null,
            .mistral => null,
        };
    }
    return switch (provider_kind) {
        .bedrock => "bedrock",
        .gemini => "gemini",
        .anthropic => if (base_url == null or isBuiltinDefaultBaseUrl("metask", base_url.?)) "metask" else null,
        .openai => null,
    };
}

pub fn buildUserPrompt(
    allocator: std.mem.Allocator,
    user_excerpt: []const u8,
    assistant_excerpt: ?[]const u8,
) error{OutOfMemory}![]u8 {
    if (assistant_excerpt) |assistant| {
        if (assistant.len > 0) {
            return std.fmt.allocPrint(allocator, "User: {s}\nAssistant: {s}", .{ user_excerpt, assistant });
        }
    }
    return std.fmt.allocPrint(allocator, "User: {s}", .{user_excerpt});
}

pub fn estimateCostUsd(model: []const u8) f64 {
    const rates = pricing.effectiveRates(model);
    const est = pricing.computeCost(rates, ESTIMATED_INPUT_TOKENS, ESTIMATED_OUTPUT_TOKENS, 0, 0);
    if (est <= 0) return FALLBACK_ESTIMATED_COST_USD;
    return est;
}

pub fn computeActualCostUsd(
    model: []const u8,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_creation_tokens: u64,
) f64 {
    const rates = pricing.effectiveRates(model);
    return pricing.computeCost(rates, input_tokens, output_tokens, cache_read_tokens, cache_creation_tokens);
}

pub fn estimateFallbackUsageTokens(user_prompt_bytes: usize, output_text_bytes: usize) struct { input_tokens: u64, output_tokens: u64 } {
    const total_in = SYSTEM_PROMPT.len + user_prompt_bytes;
    return .{
        .input_tokens = @max(@as(u64, 1), @as(u64, (total_in + 3) / 4)),
        .output_tokens = @max(@as(u64, 1), @as(u64, (output_text_bytes + 3) / 4)),
    };
}

pub const StreamAccumulator = struct {
    buf: [MAX_STREAM_TEXT_BYTES]u8 = undefined,
    len: usize = 0,
    has_non_whitespace: bool = false,
    should_stop: bool = false,

    pub fn pushTextDelta(self: *StreamAccumulator, delta: []const u8) bool {
        if (self.should_stop) return true;
        for (delta) |b| {
            if (self.has_non_whitespace and (b == '\n' or b == '\r')) {
                self.should_stop = true;
                return true;
            }
            if (self.len >= self.buf.len) {
                self.should_stop = true;
                return true;
            }
            self.buf[self.len] = b;
            self.len += 1;
            if (b != ' ' and b != '\t' and b != '\n' and b != '\r') {
                self.has_non_whitespace = true;
            }
        }
        if (self.len >= self.buf.len) {
            self.should_stop = true;
            return true;
        }
        return false;
    }

    pub fn text(self: *const StreamAccumulator) []const u8 {
        return self.buf[0..self.len];
    }
};

fn isTitleWhitespace(cp: u21) bool {
    return switch (cp) {
        0x0020,
        0x0009...0x000D,
        0x0085,
        0x00A0,
        0x1680,
        0x2000...0x200A,
        0x2028,
        0x2029,
        0x202F,
        0x205F,
        0x3000,
        => true,
        else => false,
    };
}

fn isLineBreak(cp: u21) bool {
    return cp == '\r' or cp == '\n' or cp == 0x2028 or cp == 0x2029;
}

fn isDisallowedCodepoint(cp: u21) bool {
    if (cp < 0x20 or (cp >= 0x7F and cp <= 0x9F)) return true;
    return switch (cp) {
        0x00AD,
        0x034F,
        0x061C,
        0x180E,
        0x200B,
        0x200C,
        0x200E,
        0x200F,
        0x202A...0x202E,
        0x2060...0x206F,
        0xFE00...0xFE0F,
        0xFEFF,
        0xFFF9...0xFFFB,
        0xFFFD,
        0x1BCA0...0x1BCA3,
        0xE0000...0xE007F,
        0xE0100...0xE01EF,
        => true,
        else => false,
    };
}

const DecodeStep = struct {
    cp: u21,
    len: usize,
};

fn decodeNext(bytes: []const u8, i: usize) DecodeStep {
    const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (i + seq_len > bytes.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(bytes[i .. i + seq_len]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = seq_len };
}

fn consumeStString(bytes: []const u8, start: usize, allow_bel: bool) usize {
    var i = start;
    while (i < bytes.len) {
        const step = decodeNext(bytes, i);
        if (allow_bel and step.cp == 0x07) return i + step.len;
        if (step.cp == 0x009C) return i + step.len;
        if (step.cp == 0x1B) {
            const next_i = i + step.len;
            if (next_i < bytes.len and bytes[next_i] == '\\') {
                return next_i + 1;
            }
        }
        i += step.len;
    }
    return bytes.len;
}

fn consumeCsi(bytes: []const u8, start: usize) usize {
    var i = start;
    while (i < bytes.len and bytes[i] >= 0x30 and bytes[i] <= 0x3F) : (i += 1) {}
    while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] <= 0x2F) : (i += 1) {}
    if (i < bytes.len and bytes[i] >= 0x40 and bytes[i] <= 0x7E) return i + 1;
    return bytes.len;
}

fn stripEscapeSequences(allocator: std.mem.Allocator, repaired: []const u8) error{OutOfMemory}![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < repaired.len) {
        const step = decodeNext(repaired, i);
        if (step.cp == 0x1B) {
            const next_i = i + step.len;
            if (next_i >= repaired.len) {
                i = next_i;
                continue;
            }
            const b = repaired[next_i];
            switch (b) {
                ']', 'P', 'X', '^', '_' => {
                    i = consumeStString(repaired, next_i + 1, true);
                    continue;
                },
                '[' => {
                    i = consumeCsi(repaired, next_i + 1);
                    continue;
                },
                else => {
                    if (b >= 0x20 and b <= 0x2F) {
                        var j = next_i;
                        while (j < repaired.len and repaired[j] >= 0x20 and repaired[j] <= 0x2F) : (j += 1) {}
                        if (j < repaired.len and repaired[j] >= 0x30 and repaired[j] <= 0x7E) {
                            i = j + 1;
                        } else {
                            i = j;
                        }
                        continue;
                    }
                    if (b >= 0x30 and b <= 0x7E) {
                        i = next_i + 1;
                        continue;
                    }
                    i = next_i;
                    continue;
                },
            }
        }
        switch (step.cp) {
            0x0090, 0x0098, 0x009D, 0x009E, 0x009F => {
                i = consumeStString(repaired, i + step.len, true);
                continue;
            },
            0x009B => {
                i = consumeCsi(repaired, i + step.len);
                continue;
            },
            else => {
                try out.appendSlice(allocator, repaired[i .. i + step.len]);
                i += step.len;
            },
        }
    }
    return out.toOwnedSlice(allocator);
}

fn filterAndCollapse(allocator: std.mem.Allocator, stripped: []const u8) error{OutOfMemory}![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var pending_space = false;
    var i: usize = 0;
    while (i < stripped.len) {
        const step = decodeNext(stripped, i);
        i += step.len;
        if (isTitleWhitespace(step.cp)) {
            if (out.items.len > 0) pending_space = true;
            continue;
        }
        if (isDisallowedCodepoint(step.cp)) continue;
        if (pending_space) {
            try out.append(allocator, ' ');
            pending_space = false;
        }
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(step.cp, &enc) catch continue;
        try out.appendSlice(allocator, enc[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

pub fn stripTerminalUnsafe(allocator: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    const repaired = if (std.unicode.utf8ValidateSlice(raw)) null else try utf8.repairInvalidUtf8(allocator, raw);
    defer if (repaired) |owned| allocator.free(owned);
    const stripped = try stripEscapeSequences(allocator, repaired orelse raw);
    defer allocator.free(stripped);
    return filterAndCollapse(allocator, stripped);
}

fn extractFirstNonEmptyLine(allocator: std.mem.Allocator, stripped_escapes: []const u8) error{OutOfMemory}!?[]u8 {
    var start: usize = 0;
    var i: usize = 0;
    while (i <= stripped_escapes.len) {
        const at_end = i == stripped_escapes.len;
        const step = if (at_end) DecodeStep{ .cp = 0, .len = 0 } else decodeNext(stripped_escapes, i);
        if (at_end or isLineBreak(step.cp)) {
            const segment = stripped_escapes[start..i];
            const cleaned = try filterAndCollapse(allocator, segment);
            if (cleaned.len > 0) return cleaned;
            allocator.free(cleaned);
            if (at_end) break;
            i += step.len;
            start = i;
            continue;
        }
        i += step.len;
    }
    return null;
}

fn stripOnePrefix(s: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, s, " \t");
    if (trimmed.len == 0) return null;

    if (trimmed[0] == '#') {
        var j: usize = 0;
        while (j < trimmed.len and trimmed[j] == '#') : (j += 1) {}
        if (j < trimmed.len and (trimmed[j] == ' ' or trimmed[j] == '\t')) {
            return std.mem.trim(u8, trimmed[j..], " \t");
        }
    }

    const bullet_prefixes = [_][]const u8{
        "- ",
        "* ",
        "\xe2\x80\xa2 ",
    };
    for (bullet_prefixes) |pfx| {
        if (std.mem.startsWith(u8, trimmed, pfx)) {
            return std.mem.trim(u8, trimmed[pfx.len..], " \t");
        }
    }

    const ascii_prefixes = [_][]const u8{
        "session title:",
        "title:",
    };
    for (ascii_prefixes) |pfx| {
        if (std.ascii.startsWithIgnoreCase(trimmed, pfx)) {
            return std.mem.trim(u8, trimmed[pfx.len..], " \t");
        }
    }

    const cjk_prefixes = [_][]const u8{
        "\xe6\xa0\x87\xe9\xa2\x98\xef\xbc\x9a",
        "\xe6\xa0\x87\xe9\xa2\x98:",
        "\xe4\xb8\xbb\xe9\xa2\x98\xef\xbc\x9a",
        "\xe4\xb8\xbb\xe9\xa2\x98:",
    };
    for (cjk_prefixes) |pfx| {
        if (std.mem.startsWith(u8, trimmed, pfx)) {
            return std.mem.trim(u8, trimmed[pfx.len..], " \t");
        }
    }
    return null;
}

const Pair = struct { open: []const u8, close: []const u8 };

const WRAPPER_PAIRS = [_]Pair{
    .{ .open = "**", .close = "**" },
    .{ .open = "\"", .close = "\"" },
    .{ .open = "'", .close = "'" },
    .{ .open = "`", .close = "`" },
    .{ .open = "*", .close = "*" },
    .{ .open = "\xe2\x80\x9c", .close = "\xe2\x80\x9d" },
    .{ .open = "\xe2\x80\x98", .close = "\xe2\x80\x99" },
    .{ .open = "\xe3\x80\x8c", .close = "\xe3\x80\x8d" },
    .{ .open = "\xe3\x80\x8e", .close = "\xe3\x80\x8f" },
    .{ .open = "\xe3\x80\x8a", .close = "\xe3\x80\x8b" },
};

fn stripOneWrapper(s: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, s, " \t");
    for (WRAPPER_PAIRS) |pair| {
        if (trimmed.len >= pair.open.len + pair.close.len and
            std.mem.startsWith(u8, trimmed, pair.open) and
            std.mem.endsWith(u8, trimmed, pair.close))
        {
            return std.mem.trim(u8, trimmed[pair.open.len .. trimmed.len - pair.close.len], " \t");
        }
    }
    return null;
}

const TRAILING_PUNCT = [_][]const u8{
    ".",
    "!",
    "?",
    ":",
    ";",
    ",",
    "\xe3\x80\x82",
    "\xef\xbc\x81",
    "\xef\xbc\x9f",
    "\xef\xbc\x9a",
    "\xef\xbc\x9b",
    "\xe3\x80\x81",
    "\xef\xbc\x8c",
};

fn stripTrailingPunctuation(input: []const u8) []const u8 {
    var s = std.mem.trim(u8, input, " \t");
    while (s.len > 0) {
        var stripped = false;
        for (TRAILING_PUNCT) |p| {
            if (std.mem.endsWith(u8, s, p)) {
                s = std.mem.trimEnd(u8, s[0 .. s.len - p.len], " \t");
                stripped = true;
                break;
            }
        }
        if (!stripped) break;
    }
    return s;
}

fn isWideCodepoint(cp: u21) bool {
    return switch (cp) {
        0x1100...0x115F,
        0x2329...0x232A,
        0x2E80...0x303E,
        0x3040...0xA4CF,
        0xAC00...0xD7A3,
        0xF900...0xFAFF,
        0xFE10...0xFE19,
        0xFE30...0xFE6F,
        0xFF00...0xFF60,
        0xFFE0...0xFFE6,
        0x1F300...0x1FAFF,
        0x20000...0x2FFFD,
        0x30000...0x3FFFD,
        => true,
        else => false,
    };
}

fn isRegionalIndicator(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

fn isClusterExtend(cp: u21) bool {
    return switch (cp) {
        0x0300...0x036F,
        0x0483...0x0489,
        0x0591...0x05BD,
        0x05BF,
        0x05C1...0x05C2,
        0x05C4...0x05C5,
        0x05C7,
        0x0610...0x061A,
        0x064B...0x065F,
        0x0670,
        0x0900...0x0903,
        0x093A...0x094F,
        0x0951...0x0957,
        0x0962...0x0963,
        0x1AB0...0x1AFF,
        0x1DC0...0x1DFF,
        0x20D0...0x20FF,
        0xFE00...0xFE0F,
        0xFE20...0xFE2F,
        0x1F3FB...0x1F3FF,
        0xE0100...0xE01EF,
        => true,
        else => false,
    };
}

const GraphemeStep = struct {
    end: usize,
    width: usize,
    is_space: bool,
    is_wide: bool,
};

fn nextGraphemeCluster(s: []const u8, start: usize) GraphemeStep {
    const first = decodeNext(s, start);
    var i = start + first.len;
    var wide = isWideCodepoint(first.cp) or isRegionalIndicator(first.cp);

    if (isRegionalIndicator(first.cp) and i < s.len) {
        const second = decodeNext(s, i);
        if (isRegionalIndicator(second.cp)) {
            i += second.len;
        }
    }

    while (i < s.len) {
        const next = decodeNext(s, i);
        if (next.cp == 0x200D) {
            i += next.len;
            if (i < s.len) {
                const joined = decodeNext(s, i);
                if (isWideCodepoint(joined.cp) or isRegionalIndicator(joined.cp)) wide = true;
                i += joined.len;
            }
            continue;
        }
        if (isClusterExtend(next.cp)) {
            if (next.cp >= 0x1F3FB and next.cp <= 0x1F3FF) wide = true;
            i += next.len;
            continue;
        }
        break;
    }

    const width: usize = if (wide) 2 else if (first.cp == 0x200D or isClusterExtend(first.cp)) 0 else 1;
    return .{
        .end = i,
        .width = width,
        .is_space = first.cp == ' ' and i == start + first.len,
        .is_wide = wide,
    };
}

fn hasWideChar(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const cluster = nextGraphemeCluster(s, i);
        if (cluster.is_wide) return true;
        i = cluster.end;
    }
    return false;
}

fn truncateToDisplayAndByteBudget(s: []const u8) []const u8 {
    const has_wide = hasWideChar(s);
    const max_cols: usize = if (has_wide) MAX_CJK_DISPLAY_COLS else MAX_ASCII_DISPLAY_COLS;
    var cols: usize = 0;
    var i: usize = 0;
    var last_space_end: usize = 0;
    var exceeded = false;
    while (i < s.len) {
        const cluster = nextGraphemeCluster(s, i);
        if (cols + cluster.width > max_cols or cluster.end > TITLE_MAX_BYTES) {
            exceeded = true;
            break;
        }
        if (cluster.is_space) {
            last_space_end = i;
        }
        cols += cluster.width;
        i = cluster.end;
    }
    if (!exceeded) return s;
    if (!has_wide and last_space_end > 0) {
        return std.mem.trimEnd(u8, s[0..last_space_end], " \t");
    }
    return std.mem.trimEnd(u8, s[0..i], " \t");
}

fn isMeaningfulChar(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp));
    if (isWideCodepoint(cp)) {
        return switch (cp) {
            0x3000...0x303F, 0xFF01...0xFF0F, 0xFF1A...0xFF20, 0xFF3B...0xFF40, 0xFF5B...0xFF65 => false,
            else => true,
        };
    }
    return switch (cp) {
        0x00A1...0x00BF, 0x2000...0x206F, 0x2E00...0x2E7F => false,
        else => true,
    };
}

fn hasMeaningfulContent(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const step = decodeNext(s, i);
        if (isMeaningfulChar(step.cp)) return true;
        i += step.len;
    }
    return false;
}

const PLACEHOLDERS = [_][]const u8{
    "untitled",
    "new session",
    "n/a",
    "none",
    "null",
    "\xe6\x96\xb0\xe4\xbc\x9a\xe8\xaf\x9d",
    "\xe6\x9c\xaa\xe5\x91\xbd\xe5\x90\x8d",
    "\xe6\x97\xa0\xe6\xa0\x87\xe9\xa2\x98",
};

fn isPlaceholder(s: []const u8) bool {
    for (PLACEHOLDERS) |p| {
        if (std.ascii.eqlIgnoreCase(s, p)) return true;
    }
    return false;
}

pub fn sanitizeAutoTitle(allocator: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!?[]u8 {
    const repaired = if (std.unicode.utf8ValidateSlice(raw)) null else try utf8.repairInvalidUtf8(allocator, raw);
    defer if (repaired) |owned| allocator.free(owned);
    const stripped_escapes = try stripEscapeSequences(allocator, repaired orelse raw);
    defer allocator.free(stripped_escapes);

    const first_line = try extractFirstNonEmptyLine(allocator, stripped_escapes) orelse return null;
    defer allocator.free(first_line);

    var s: []const u8 = first_line;
    var rounds: usize = 0;
    while (rounds < 16) : (rounds += 1) {
        if (stripOnePrefix(s)) |next| {
            s = next;
            continue;
        }
        if (stripOneWrapper(s)) |next| {
            s = next;
            continue;
        }
        const trimmed_punct = stripTrailingPunctuation(s);
        if (trimmed_punct.len < s.len) {
            s = trimmed_punct;
            continue;
        }
        break;
    }
    s = truncateToDisplayAndByteBudget(s);
    s = stripTrailingPunctuation(s);
    if (s.len == 0 or !hasMeaningfulContent(s) or isPlaceholder(s)) return null;
    return try allocator.dupe(u8, s);
}

const testing = std.testing;

test "T1: sanitizeAutoTitle strips prefixes, wrappers, punctuation, multiline and rejects placeholders" {
    const a = testing.allocator;

    const c1 = (try sanitizeAutoTitle(a, "\n\n  Title: \"Fix Windows Zig test timeout.\" \nSecond line ignored")).?;
    defer a.free(c1);
    try testing.expectEqualStrings("Fix Windows Zig test timeout", c1);

    const c2 = (try sanitizeAutoTitle(a, "## **标题：《排查 Windows Zig 测试超时》！**")).?;
    defer a.free(c2);
    try testing.expectEqualStrings("排查 Windows Zig 测试超时", c2);

    const c3 = (try sanitizeAutoTitle(a, "Session Title: `Debug OAuth token refresh`:")).?;
    defer a.free(c3);
    try testing.expectEqualStrings("Debug OAuth token refresh", c3);

    const c4 = (try sanitizeAutoTitle(a, "- 主题：「优化会话索引查询性能」；")).?;
    defer a.free(c4);
    try testing.expectEqualStrings("优化会话索引查询性能", c4);

    try testing.expect((try sanitizeAutoTitle(a, "")) == null);
    try testing.expect((try sanitizeAutoTitle(a, "   \n\t  ")) == null);
    try testing.expect((try sanitizeAutoTitle(a, "...!!!???")) == null);
    try testing.expect((try sanitizeAutoTitle(a, "Untitled")) == null);
    try testing.expect((try sanitizeAutoTitle(a, "New Session")) == null);
    try testing.expect((try sanitizeAutoTitle(a, "新会话")) == null);
    try testing.expect((try sanitizeAutoTitle(a, "N/A")) == null);
}

test "T1: sanitizeAutoTitle enforces CJK 40-col and ASCII 48-col word-boundary and 80-byte caps" {
    const a = testing.allocator;

    const long_en = (try sanitizeAutoTitle(a, "Refactor authentication middleware pipeline for enterprise token validation service")).?;
    defer a.free(long_en);
    try testing.expect(long_en.len <= MAX_ASCII_DISPLAY_COLS);
    try testing.expect(long_en.len <= TITLE_MAX_BYTES);
    try testing.expectEqualStrings("Refactor authentication middleware pipeline for", long_en);

    const long_zh = (try sanitizeAutoTitle(a, "排查一二三四五六七八九十一二三四五六七八九十多余文字")).?;
    defer a.free(long_zh);
    try testing.expect(long_zh.len <= TITLE_MAX_BYTES);
    try testing.expect(std.unicode.utf8ValidateSlice(long_zh));
    try testing.expectEqualStrings("排查一二三四五六七八九十一二三四五六七八", long_zh);
}

test "T1: StreamAccumulator caps visible text deltas at 256B and stops on newline after non-empty text" {
    var acc: StreamAccumulator = .{};
    try testing.expect(!acc.pushTextDelta("  \n"));
    try testing.expect(!acc.pushTextDelta("Fix login"));
    try testing.expect(acc.pushTextDelta(" bug\nExtra prose ignored"));
    try testing.expectEqualStrings("  \nFix login bug", acc.text());

    var acc2: StreamAccumulator = .{};
    var chunk: [128]u8 = undefined;
    @memset(&chunk, 'a');
    try testing.expect(!acc2.pushTextDelta(&chunk));
    try testing.expect(acc2.pushTextDelta(&chunk));
    try testing.expectEqual(@as(usize, MAX_STREAM_TEXT_BYTES), acc2.text().len);
}

test "T2: stripTerminalUnsafe matches shared terminal_title_sanitize_vectors.json" {
    const a = testing.allocator;
    const pfs = @import("platform").fs;

    const candidates = [_][:0]const u8{
        "tests/fixtures/terminal_title_sanitize_vectors.json",
        "../../../tests/fixtures/terminal_title_sanitize_vectors.json",
    };
    var fd: pfs.Fd = -1;
    for (candidates) |path| {
        fd = pfs.open(path.ptr, .{ .ACCMODE = .RDONLY }, 0);
        if (fd >= 0) break;
    }
    try testing.expect(fd >= 0);
    defer pfs.close(fd);

    var raw = std.ArrayList(u8).empty;
    defer raw.deinit(a);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &buf);
        if (n <= 0) break;
        try raw.appendSlice(a, buf[0..@intCast(n)]);
    }

    var parsed = try std.json.parseFromSlice(std.json.Value, a, raw.items, .{});
    defer parsed.deinit();
    const cases = parsed.value.array.items;
    try testing.expect(cases.len >= 24);

    for (cases) |item| {
        const obj = item.object;
        const input = obj.get("input").?.string;
        const expected = obj.get("expected").?.string;
        const actual = try stripTerminalUnsafe(a, input);
        defer a.free(actual);
        try testing.expectEqualStrings(expected, actual);
    }

    const fffd = try stripTerminalUnsafe(a, "ok\u{FFFD}title\u{FFFD}");
    defer a.free(fffd);
    try testing.expectEqualStrings("oktitle", fffd);

    const malformed = [_]u8{ 'o', 'k', 0xff, 0xfe, 't', 'e', 's', 't' };
    const cleaned_malformed = try stripTerminalUnsafe(a, &malformed);
    defer a.free(cleaned_malformed);
    try testing.expectEqualStrings("oktest", cleaned_malformed);
}

test "T11: adoptsTitleStop keeps only a normally finished title response" {
    const StopReason = ai.api.stream.StopReason;
    for (std.enums.values(StopReason)) |stop| {
        const expected = switch (stop) {
            .end_turn, .stop_sequence, .unknown => true,
            else => false,
        };
        try std.testing.expectEqual(expected, adoptsTitleStop(stop));
    }
    try std.testing.expect(!adoptsTitleStop(.cancelled));
    try std.testing.expect(!adoptsTitleStop(.refusal));
    try std.testing.expect(!adoptsTitleStop(.content_filtered));
    try std.testing.expect(!adoptsTitleStop(.malformed_tool_call));
    try std.testing.expect(!adoptsTitleStop(.malformed_output));
    try std.testing.expect(!adoptsTitleStop(.max_tokens));
}

test "T10: selectProfile enforces per-provider low-cost matrix and never enables unsafe providers" {
    const a = testing.allocator;

    const gem = selectProfile(.{ .provider_id = "gemini", .wire = .gemini_generate_content, .current_model = "gemini-3.1-pro" }).?;
    try testing.expectEqualStrings("gemini-3.8-flash", gem.model);
    try testing.expectEqual(ai.types.ReasoningEffort.low, gem.reasoning_effort);
    try testing.expectEqual(@as(?u32, null), gem.max_tokens_override);

    const ds_oai = selectProfile(.{ .provider_id = "deepseek", .wire = .openai_chat, .current_model = "deepseek-v4-pro" }).?;
    try testing.expectEqualStrings("deepseek-flash", ds_oai.model);
    try testing.expectEqual(ai.types.ReasoningEffort.none, ds_oai.reasoning_effort);
    try testing.expectEqual(@as(?u32, null), ds_oai.max_tokens_override);

    const ds_anth = selectProfile(.{ .provider_id = "deepseek", .wire = .anthropic_messages, .current_model = "deepseek-v4-pro" }).?;
    try testing.expectEqualStrings("deepseek-flash", ds_anth.model);
    try testing.expectEqual(@as(?u32, 64), ds_anth.max_tokens_override);

    const qw = selectProfile(.{ .provider_id = "qwen", .wire = .openai_chat, .current_model = "qwen3.8-max" }).?;
    try testing.expectEqualStrings("qwen3.8-flash", qw.model);
    try testing.expectEqual(ai.types.ReasoningEffort.none, qw.reasoning_effort);

    const mm = selectProfile(.{ .provider_id = "minimax", .wire = .openai_chat, .current_model = "MiniMax-M3" }).?;
    try testing.expectEqualStrings("MiniMax-M3.1-Flash", mm.model);
    try testing.expectEqual(ai.types.ReasoningEffort.low, mm.reasoning_effort);

    const zai = selectProfile(.{ .provider_id = "zai-coding-plan", .wire = .anthropic_messages, .current_model = "glm-5.3" }).?;
    try testing.expectEqualStrings("glm-5.3-flash", zai.model);
    try testing.expectEqual(ai.types.ReasoningEffort.low, zai.reasoning_effort);
    try testing.expectEqual(@as(?u32, 64), zai.max_tokens_override);

    var cat = ai.api.catalog.Catalog.init(a);
    defer cat.deinit();
    try cat.entries.append(a, .{
        .model_id = try a.dupe(u8, METASK_HAIKU_MODEL_ID),
        .max_tokens = 8192,
        .max_input_tokens = 200_000,
        .messages = true,
    });
    const metask_haiku = selectProfile(.{ .provider_id = "metask", .wire = .anthropic_messages, .current_model = "claude-sonnet-4-6", .catalog = &cat }).?;
    try testing.expectEqualStrings(METASK_HAIKU_MODEL_ID, metask_haiku.model);
    try testing.expectEqual(ai.types.ReasoningEffort.none, metask_haiku.reasoning_effort);
    try testing.expectEqual(@as(?u32, 64), metask_haiku.max_tokens_override);

    const metask_fallback = selectProfile(.{ .provider_id = "metask", .wire = .anthropic_messages, .current_model = "claude-sonnet-4-6" }).?;
    try testing.expectEqualStrings("claude-sonnet-4-6", metask_fallback.model);
    try testing.expectEqual(ai.types.ReasoningEffort.none, metask_fallback.reasoning_effort);
    try testing.expectEqual(@as(?u32, 64), metask_fallback.max_tokens_override);

    try testing.expect(selectProfile(.{ .provider_id = "metask", .wire = .anthropic_messages, .current_model = "kimi-k3.1-pro" }) == null);
    try testing.expect(selectProfile(.{ .provider_id = "metask", .wire = .openai_chat, .current_model = "claude-sonnet-4-6" }) == null);

    const br_ok = selectProfile(.{ .provider_id = "bedrock", .wire = .bedrock_converse, .current_model = "us.anthropic.claude-sonnet-4-6" }).?;
    try testing.expectEqualStrings("us.anthropic.claude-sonnet-4-6", br_ok.model);
    try testing.expectEqual(ai.types.ReasoningEffort.none, br_ok.reasoning_effort);
    try testing.expectEqual(@as(?u32, 64), br_ok.max_tokens_override);
    try testing.expect(selectProfile(.{ .provider_id = "bedrock", .wire = .bedrock_converse, .current_model = "us.anthropic.claude-opus-5-5" }) == null);
    try testing.expect(selectProfile(.{ .provider_id = "bedrock", .wire = .bedrock_converse, .current_model = "amazon.nova-pro-v1:0" }) == null);

    const kimi_k2 = selectProfile(.{ .provider_id = "kimi", .wire = .openai_chat, .current_model = "kimi-k2-0905-preview" }).?;
    try testing.expectEqualStrings("kimi-k2-0905-preview", kimi_k2.model);
    try testing.expectEqual(ai.types.ReasoningEffort.none, kimi_k2.reasoning_effort);
    try testing.expect(selectProfile(.{ .provider_id = "kimi", .wire = .openai_chat, .current_model = "kimi-k3" }) == null);
    try testing.expect(selectProfile(.{ .provider_id = "kimi", .wire = .openai_chat, .current_model = "kimi-k3.1-pro" }) == null);
    try testing.expect(selectProfile(.{ .provider_id = "kimi", .wire = .openai_chat, .current_model = "kimi-k2.7-code" }) == null);

    try testing.expect(selectProfile(.{ .provider_id = "kimi-code", .wire = .openai_chat, .current_model = "kimi-for-coding" }) == null);
    try testing.expect(selectProfile(.{ .provider_id = "openai", .wire = .openai_responses, .current_model = "gpt-5.4" }) == null);
    try testing.expect(selectProfile(.{ .provider_id = "chatgpt-codex", .wire = .openai_responses, .current_model = "gpt-5.4" }) == null);
    try testing.expect(selectProfile(.{ .provider_id = "openrouter", .wire = .openai_chat, .current_model = "openrouter/auto" }) == null);
    try testing.expect(selectProfile(.{ .provider_id = "house-relay", .wire = .openai_chat, .current_model = "relay-model" }) == null);

    const ds_custom = selectProfile(.{
        .provider_id = "deepseek",
        .wire = .openai_chat,
        .current_model = "deepseek-v4-pro",
        .base_url = "http://127.0.0.1:9999",
    }).?;
    try testing.expectEqualStrings("deepseek-v4-pro", ds_custom.model);
    try testing.expect(selectProfile(.{
        .provider_id = "deepseek",
        .wire = .openai_chat,
        .current_model = "unknown-proxy-model",
        .base_url = "http://127.0.0.1:9999",
    }) == null);
}

test "S4: inferProviderId rejects custom Anthropic endpoints and metask custom URL never guesses Haiku" {
    const a = testing.allocator;

    try testing.expectEqualStrings("metask", inferProviderId(null, .anthropic, .{}, null).?);
    try testing.expectEqualStrings("metask", inferProviderId(null, .anthropic, .{}, "https://napi.metask-ai.com/v1/messages").?);
    try testing.expect(inferProviderId(null, .anthropic, .{}, "https://custom-anthropic.example.com/v1/messages") == null);
    try testing.expect(inferProviderId(null, .anthropic, .{}, "http://127.0.0.1:9999") == null);
    try testing.expect(inferProviderId(null, .anthropic, .{ .route = .claude }, "https://custom-anthropic.example.com/v1/messages") == null);
    try testing.expectEqualStrings("metask", inferProviderId(null, .anthropic, .{ .route = .claude }, null).?);
    try testing.expectEqualStrings("bedrock", inferProviderId(null, .bedrock, .{ .route = .claude }, "https://custom-bedrock.example.com").?);

    var cat = ai.api.catalog.Catalog.init(a);
    defer cat.deinit();
    try cat.entries.append(a, .{
        .model_id = try a.dupe(u8, METASK_HAIKU_MODEL_ID),
        .max_tokens = 8192,
        .max_input_tokens = 200_000,
        .messages = true,
    });

    const metask_default = selectProfile(.{
        .provider_id = "metask",
        .wire = .anthropic_messages,
        .current_model = "claude-sonnet-4-6",
        .base_url = "https://napi.metask-ai.com/v1/messages",
        .catalog = &cat,
    }).?;
    try testing.expectEqualStrings(METASK_HAIKU_MODEL_ID, metask_default.model);

    const metask_custom_claude = selectProfile(.{
        .provider_id = "metask",
        .wire = .anthropic_messages,
        .current_model = "claude-sonnet-4-6",
        .base_url = "http://127.0.0.1:9999",
        .catalog = &cat,
    }).?;
    try testing.expectEqualStrings("claude-sonnet-4-6", metask_custom_claude.model);

    try testing.expect(selectProfile(.{
        .provider_id = "metask",
        .wire = .anthropic_messages,
        .current_model = "kimi-k3.1-pro",
        .custom_base_url = true,
        .catalog = &cat,
    }) == null);
}

test "T13: a Metask session's own gateway catalog picks a title model by its capabilities, never by a fixed name" {
    const a = testing.allocator;
    var cat = ai.api.catalog.Catalog.init(a);
    defer cat.deinit();
    const Row = struct { id: []const u8, messages: ?bool, reasoning_off: ai.api.catalog.ReasoningOff };
    const rows = [_]Row{
        .{ .id = "deepseek-v4-pro", .messages = true, .reasoning_off = .unknown },
        .{ .id = "DeepSeek-V4.1-Flash-1214", .messages = true, .reasoning_off = .can_disable },
        .{ .id = "hy4-flash", .messages = false, .reasoning_off = .can_disable },
        .{ .id = "glm-5.4", .messages = true, .reasoning_off = .unknown },
        .{ .id = "glm-5.3-flash", .messages = true, .reasoning_off = .unknown },
        .{ .id = "claude-sonnet-5", .messages = false, .reasoning_off = .no_reasoning },
        .{ .id = "plain-no-reasoning", .messages = true, .reasoning_off = .no_reasoning },
        .{ .id = "unsaid-model", .messages = null, .reasoning_off = .unknown },
    };
    for (rows) |row| {
        try cat.entries.append(a, .{
            .model_id = try a.dupe(u8, row.id),
            .max_tokens = null,
            .max_input_tokens = null,
            .messages = row.messages,
            .reasoning_off = row.reasoning_off,
        });
    }
    const messages_url = "https://www.metask-ai.com/v1/messages";
    const chat_url = "https://www.metask-ai.com/v1/chat/completions";

    const own = selectProfile(.{ .provider_id = "metask", .wire = .anthropic_messages, .current_model = "DeepSeek-V4.1-Flash-1214", .base_url = messages_url, .catalog = &cat, .gateway_catalog = &cat }).?;
    try testing.expectEqualStrings("DeepSeek-V4.1-Flash-1214", own.model);
    try testing.expectEqual(ai.types.ReasoningEffort.none, own.reasoning_effort);
    try testing.expectEqual(@as(?u32, 64), own.max_tokens_override);
    try testing.expectEqual(Transport.metask_gateway_messages, own.transport);

    const on_chat = selectProfile(.{ .provider_id = "metask", .wire = .openai_chat, .current_model = "DeepSeek-V4.1-Flash-1214", .base_url = chat_url, .catalog = &cat, .gateway_catalog = &cat }).?;
    try testing.expectEqualStrings("DeepSeek-V4.1-Flash-1214", on_chat.model);
    try testing.expectEqual(Transport.metask_gateway_messages, on_chat.transport);
    try testing.expect(selectProfile(.{ .provider_id = "metask", .wire = .openai_chat, .current_model = "DeepSeek-V4.1-Flash-1214", .base_url = "https://www.metask-ai.com/relay", .catalog = &cat, .gateway_catalog = &cat }) == null);
    try testing.expect(selectProfile(.{ .provider_id = "metask", .wire = .openai_responses, .current_model = "DeepSeek-V4.1-Flash-1214", .base_url = chat_url, .catalog = &cat, .gateway_catalog = &cat }) == null);

    const same_vendor = selectProfile(.{ .provider_id = "metask", .wire = .anthropic_messages, .current_model = "deepseek-v4-pro", .base_url = messages_url, .catalog = &cat, .gateway_catalog = &cat }).?;
    try testing.expectEqualStrings("DeepSeek-V4.1-Flash-1214", same_vendor.model);
    try testing.expectEqual(Transport.metask_gateway_messages, same_vendor.transport);

    const no_reasoning = selectProfile(.{ .provider_id = "metask", .wire = .anthropic_messages, .current_model = "plain-no-reasoning", .base_url = messages_url, .catalog = &cat, .gateway_catalog = &cat }).?;
    try testing.expectEqualStrings("plain-no-reasoning", no_reasoning.model);

    for ([_][]const u8{ "glm-5.4", "hy4-flash", "claude-sonnet-5", "unsaid-model", "gemini-4-neon" }) |model| {
        try testing.expect(selectProfile(.{ .provider_id = "metask", .wire = .anthropic_messages, .current_model = model, .base_url = messages_url, .catalog = &cat, .gateway_catalog = &cat }) == null);
    }
    try testing.expect(!metask_title_borrows_across_vendors);

    try testing.expect(selectProfile(.{ .provider_id = "metask", .wire = .anthropic_messages, .current_model = "DeepSeek-V4.1-Flash-1214", .base_url = messages_url, .catalog = &cat }) == null);
    try testing.expect(selectProfile(.{ .provider_id = "metask", .wire = .anthropic_messages, .current_model = "DeepSeek-V4.1-Flash-1214", .base_url = messages_url }) == null);
}

test "T13: metaskChatToMessagesUrl moves a gateway chat endpoint to the same origin's messages endpoint" {
    const a = testing.allocator;
    const moved = (try metaskChatToMessagesUrl(a, "http://127.0.0.1:4100/v1/chat/completions/")).?;
    defer a.free(moved);
    try testing.expectEqualStrings("http://127.0.0.1:4100/v1/messages", moved);
    try testing.expect((try metaskChatToMessagesUrl(a, "http://127.0.0.1:4100/v1/messages")) == null);
    try testing.expect((try metaskChatToMessagesUrl(a, null)) == null);
}

test "S5: Claude whitelist rejects unknown future Claude names and allows only known controllable generations" {
    const unknown_models = [_][]const u8{
        "claude-phoenix-1",
        "claude-quantum",
        "claude-next",
        "claude-7",
        "claude-sonnet-4-9",
        "claude-opus-5-1",
        "claude-opus-5-5",
        "claude-sonnet-5-5",
        "claude-opus-6",
        "claude-fable-5-1",
        "claude-mythos-5",
        "claude-instant-v1",
        "us.anthropic.claude-future-2027",
        "claude-sonnet-4-next",
    };
    for (unknown_models) |m| {
        try testing.expect(selectProfile(.{
            .provider_id = "metask",
            .wire = .anthropic_messages,
            .current_model = m,
        }) == null);
        try testing.expect(selectProfile(.{
            .provider_id = "bedrock",
            .wire = .bedrock_converse,
            .current_model = m,
        }) == null);
    }

    const both_ok = [_][]const u8{
        "claude-3-haiku-20240307",
        "claude-3-5-sonnet-20241022",
        "claude-3-7-sonnet-20250219",
        "claude-sonnet-4-20250514",
        "claude-haiku-4-5-20251001",
        "claude-sonnet-4-6",
        "us.anthropic.claude-opus-4-6-v1",
        "anthropic.claude-opus-4-8",
    };
    for (both_ok) |m| {
        try testing.expect(selectProfile(.{
            .provider_id = "metask",
            .wire = .anthropic_messages,
            .current_model = m,
        }) != null);
        try testing.expect(selectProfile(.{
            .provider_id = "bedrock",
            .wire = .bedrock_converse,
            .current_model = m,
        }) != null);
    }

    const bedrock_only = [_][]const u8{
        "anthropic.claude-sonnet-5",
        "anthropic.claude-opus-5",
        "us.anthropic.claude-haiku-5-5",
    };
    for (bedrock_only) |m| {
        try testing.expect(selectProfile(.{
            .provider_id = "metask",
            .wire = .anthropic_messages,
            .current_model = m,
        }) == null);
        try testing.expect(selectProfile(.{
            .provider_id = "bedrock",
            .wire = .bedrock_converse,
            .current_model = m,
        }) != null);
    }
}

test "S5: a Claude name with a run of 10 or 20 digits is an unknown generation, not an overflow" {
    const long_digit_models = [_][]const u8{
        "claude-opus-4-20261224001",
        "claude-sonnet-4-12345678901234567890",
        "claude-opus-4294967296",
        "claude-haiku-12345678901234567890",
        "us.anthropic.claude-sonnet-4-99999999999-v1",
    };
    for (long_digit_models) |m| {
        try testing.expect(knownClaudeGeneration(m) == null);
        try testing.expect(selectProfile(.{
            .provider_id = "metask",
            .wire = .anthropic_messages,
            .current_model = m,
        }) == null);
        try testing.expect(selectProfile(.{
            .provider_id = "bedrock",
            .wire = .bedrock_converse,
            .current_model = m,
        }) == null);
    }
}

test "S8: truncateToDisplayAndByteBudget preserves grapheme clusters for ZWJ emoji, flags, and combining marks" {
    const a = testing.allocator;
    const zwj_tech = "\xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x92\xbb";
    const zwj_family = "\xf0\x9f\x91\xa8\xe2\x80\x8d\xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x91\xa7\xe2\x80\x8d\xf0\x9f\x91\xa6";
    const flag_us = "\xf0\x9f\x87\xba\xf0\x9f\x87\xb8";

    const prefix_39 = "一二三四五六七八九十一二三四五六七八九a";
    const boundary_zwj = try std.fmt.allocPrint(a, "{s}{s}尾巴", .{ prefix_39, zwj_tech });
    defer a.free(boundary_zwj);
    const t_zwj = (try sanitizeAutoTitle(a, boundary_zwj)).?;
    defer a.free(t_zwj);
    try testing.expectEqualStrings(prefix_39, t_zwj);
    try testing.expect(!std.mem.endsWith(u8, t_zwj, "\xe2\x80\x8d"));

    const prefix_38 = "一二三四五六七八九十一二三四五六七八九";
    const exact_zwj = try std.fmt.allocPrint(a, "{s}{s}多余", .{ prefix_38, zwj_tech });
    defer a.free(exact_zwj);
    const t_exact = (try sanitizeAutoTitle(a, exact_zwj)).?;
    defer a.free(t_exact);
    const expected_exact = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix_38, zwj_tech });
    defer a.free(expected_exact);
    try testing.expectEqualStrings(expected_exact, t_exact);

    const four_families = try std.fmt.allocPrint(a, "{s}{s}{s}{s}", .{ zwj_family, zwj_family, zwj_family, zwj_family });
    defer a.free(four_families);
    const t_bytes = (try sanitizeAutoTitle(a, four_families)).?;
    defer a.free(t_bytes);
    const three_families = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ zwj_family, zwj_family, zwj_family });
    defer a.free(three_families);
    try testing.expectEqualStrings(three_families, t_bytes);
    try testing.expect(t_bytes.len <= TITLE_MAX_BYTES);

    const boundary_flag = try std.fmt.allocPrint(a, "{s}{s}end", .{ prefix_39, flag_us });
    defer a.free(boundary_flag);
    const t_flag = (try sanitizeAutoTitle(a, boundary_flag)).?;
    defer a.free(t_flag);
    try testing.expectEqualStrings(prefix_39, t_flag);

    var ascii_combining = std.ArrayList(u8).empty;
    defer ascii_combining.deinit(a);
    for (0..47) |_| try ascii_combining.append(a, 'a');
    try ascii_combining.appendSlice(a, "e\xcc\x81z");
    const t_comb = (try sanitizeAutoTitle(a, ascii_combining.items)).?;
    defer a.free(t_comb);
    try testing.expectEqualStrings(ascii_combining.items[0 .. ascii_combining.items.len - 1], t_comb);
    try testing.expect(std.mem.endsWith(u8, t_comb, "e\xcc\x81"));
}
