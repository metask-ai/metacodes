const std = @import("std");
const catalog_mod = @import("catalog.zig");
const model_context_mod = @import("model_context.zig");
const request_overrides = @import("request_overrides.zig");
const context_pressure = @import("../core/context_pressure.zig");
const image_capability = @import("image_capability.zig");
const profile_mod = @import("../provider/profile.zig");
const provider_registry = @import("../provider/registry.zig");
const vendor_mod = @import("../provider/vendor.zig");
const model_name = @import("metacodes-base").api.model_name;

pub const ModelLimitsSource = struct {
    catalog: ?*const catalog_mod.Catalog = null,
    model_context: ?*const model_context_mod.ModelContext = null,
    max_tokens_override: ?u32 = null,
};

pub const KnownLimits = struct {
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
};

fn profileFor(vendor: vendor_mod.Vendor) ?*const profile_mod.ProviderProfile {
    return switch (vendor) {
        .openai => &provider_registry.openai.PROFILE,
        .gemini => &provider_registry.gemini.PROFILE,
        .deepseek => &provider_registry.deepseek.PROFILE,
        .kimi => &provider_registry.kimi.PROFILE,
        .minimax => &provider_registry.minimax.PROFILE,
        .glm => &provider_registry.zai_coding_plan.PROFILE,
        .qwen => &provider_registry.qwen.PROFILE,
        .openrouter => &provider_registry.openrouter.PROFILE,
        .claude, .mistral, .metask => null,
    };
}

fn hostOf(url: []const u8, buffer: []u8) ?[]const u8 {
    const uri = std.Uri.parse(url) catch return null;
    const component = uri.host orelse return null;
    const host = component.toRaw(buffer) catch return null;
    if (host.len == 0) return null;
    if (host[host.len - 1] == '.') return host[0 .. host.len - 1];
    return host;
}

fn channelHostIs(base_url: []const u8, host: []const u8) bool {
    var buffer: [256]u8 = undefined;
    const channel_host = hostOf(base_url, &buffer) orelse return false;
    return std.ascii.eqlIgnoreCase(channel_host, host);
}

fn isOfficialEndpoint(vendor: vendor_mod.Vendor, endpoint: []const u8) bool {
    var buffer: [256]u8 = undefined;
    const host = hostOf(endpoint, &buffer) orelse return false;
    if (profileFor(vendor)) |profile| for (profile.channels) |channel| {
        if (channelHostIs(channel.base_url, host)) return true;
    };
    for (provider_registry.BUILTIN_PROFILES) |candidate| for (candidate.channels) |channel| for (channel.routes) |route| {
        const declared = route.dialect orelse continue;
        if (declared == vendor and channelHostIs(channel.base_url, host)) return true;
    };
    return false;
}

pub fn builtinProfileLimits(
    vendor: ?vendor_mod.Vendor,
    request_profile: ?vendor_mod.RequestProfile,
    wire: profile_mod.Protocol.Wire,
    model: []const u8,
    endpoint: []const u8,
) KnownLimits {
    if (request_profile) |route| if (!route.acceptsOutputLimit()) return .{};
    const declared_vendor = vendor orelse return .{};
    if (!isOfficialEndpoint(declared_vendor, endpoint)) return .{};
    const profile = profileFor(declared_vendor) orelse return .{};
    for (profile.models) |entry| {
        if (!model_name.eqlIgnoreCase(entry.request_model_id, model)) continue;
        if (entry.protocols.len > 0) {
            var supports_protocol = false;
            for (entry.protocols) |candidate| {
                if (candidate.wire() == wire) {
                    supports_protocol = true;
                    break;
                }
            }
            if (!supports_protocol) return .{};
        }
        const window = if ((entry.limits.context_window orelse 0) != 0) entry.limits.context_window else null;
        const listed_output = if ((entry.limits.max_output_tokens orelse 0) != 0) entry.limits.max_output_tokens else null;
        return .{
            .context_window = window,
            .max_output_tokens = if (entry.limits.provenance.freshness == .known) listed_output else null,
        };
    }
    return .{};
}

pub fn resolveWindow(
    host_capabilities: image_capability.Declarations,
    model_context: ?*const model_context_mod.ModelContext,
    catalog: ?*const catalog_mod.Catalog,
    builtin: KnownLimits,
    default_window: u32,
    model: []const u8,
) context_pressure.Window {
    if (host_capabilities.maxInputTokensFor(model)) |declared| return .{ .host_declared = declared };
    if (model_context) |mc| if (mc.windowFor(model)) |w| return .{ .estimated = w };
    if (catalog) |cat| if (cat.declaredMaxInputTokensFor(model)) |w| return .{ .estimated = w };
    if (builtin.context_window) |w| return .{ .estimated = w };
    return .{ .estimated = default_window };
}

pub fn resolveOutputBudget(
    field: ?request_overrides.OutputLimitField,
    requested: ?u32,
    host_capabilities: image_capability.Declarations,
    catalog: ?*const catalog_mod.Catalog,
    builtin: KnownLimits,
    window: context_pressure.Window,
    assumed: u32,
    model: []const u8,
) request_overrides.OutputBudget {
    if (field) |name| {
        if (requested != null) return .resolve(name, requested, null, assumed);
        if (host_capabilities.maxTokensFor(model)) |declared| return .{ .tokens = declared };
        const catalog_limit = if (catalog) |cat| cat.declaredMaxTokensFor(model) else null;
        if (catalog_limit orelse builtin.max_output_tokens) |listed| {
            const capped = context_pressure.requestOutputTokens(listed, window.tokens());
            return .resolve(name, capped, null, assumed);
        }
        return .{ .tokens = assumed };
    }
    return .resolve(null, requested, host_capabilities.maxTokensFor(model), assumed);
}

test "builtinProfileLimits returns verified limits only for matching vendor and protocol" {
    const gpt_resp = builtinProfileLimits(.openai, null, .openai_responses, "gpt-6-astra", "https://api.openai.com/v1");
    try std.testing.expectEqual(@as(?u32, 1_050_000), gpt_resp.context_window);
    try std.testing.expectEqual(@as(?u32, 128_000), gpt_resp.max_output_tokens);

    const gpt_chat = builtinProfileLimits(.openai, null, .openai_chat, "gpt-6-astra", "https://api.openai.com/v1");
    try std.testing.expectEqual(@as(?u32, null), gpt_chat.context_window);
    try std.testing.expectEqual(@as(?u32, null), gpt_chat.max_output_tokens);

    const codex = builtinProfileLimits(.openai, .chatgpt_codex, .openai_responses, "gpt-6-astra", "https://api.openai.com/v1");
    try std.testing.expectEqual(@as(?u32, null), codex.max_output_tokens);

    const qwen = builtinProfileLimits(.qwen, null, .openai_chat, "qwen3.8-max", "https://dashscope.aliyuncs.com/compatible-mode/v1");
    try std.testing.expectEqual(@as(?u32, 1_000_000), qwen.context_window);
    try std.testing.expectEqual(@as(?u32, null), qwen.max_output_tokens);

    const gemini = builtinProfileLimits(.gemini, null, .gemini_generate_content, "gemini-4-argon", "https://generativelanguage.googleapis.com");
    try std.testing.expectEqual(@as(?u32, 1_048_576), gemini.context_window);
    try std.testing.expectEqual(@as(?u32, 65_536), gemini.max_output_tokens);
}

test "builtinProfileLimits gives the window and the output limit only at the official endpoint" {
    const official = builtinProfileLimits(.deepseek, null, .openai_chat, "deepseek-v4-pro", "https://api.deepseek.com");
    try std.testing.expectEqual(@as(?u32, 1_048_576), official.context_window);
    try std.testing.expectEqual(@as(?u32, 393_216), official.max_output_tokens);

    const relayed = builtinProfileLimits(.deepseek, null, .openai_chat, "deepseek-v4-pro", "http://127.0.0.1:9/v1");
    try std.testing.expectEqual(@as(?u32, null), relayed.context_window);
    try std.testing.expectEqual(@as(?u32, null), relayed.max_output_tokens);

    const gemini_relayed = builtinProfileLimits(.gemini, null, .gemini_generate_content, "gemini-4-argon", "https://gateway.example");
    try std.testing.expectEqual(@as(?u32, null), gemini_relayed.context_window);
    try std.testing.expectEqual(@as(?u32, null), gemini_relayed.max_output_tokens);

    const qwen_relayed = builtinProfileLimits(.qwen, null, .openai_chat, "qwen3.8-max", "https://gateway.example/v1");
    try std.testing.expectEqual(@as(?u32, null), qwen_relayed.context_window);
}

test "isOfficialEndpoint matches the profile endpoints by host name only" {
    try std.testing.expect(isOfficialEndpoint(.deepseek, "https://api.deepseek.com"));
    try std.testing.expect(isOfficialEndpoint(.deepseek, "https://api.deepseek.com/anthropic/v1/messages"));
    try std.testing.expect(isOfficialEndpoint(.deepseek, "https://API.DeepSeek.COM./v1"));
    try std.testing.expect(isOfficialEndpoint(.deepseek, "https://api.deepseek.com:443/v1"));
    try std.testing.expect(isOfficialEndpoint(.gemini, "https://generativelanguage.googleapis.com/"));
    try std.testing.expect(isOfficialEndpoint(.glm, "https://api.z.ai/api/coding/paas/v4"));
    try std.testing.expect(isOfficialEndpoint(.glm, "https://open.bigmodel.cn/api/anthropic"));
    try std.testing.expect(isOfficialEndpoint(.kimi, "https://api.kimi.com/coding/v1"));
    try std.testing.expect(isOfficialEndpoint(.kimi, "https://api.moonshot.cn/v1"));

    try std.testing.expect(!isOfficialEndpoint(.deepseek, "https://api.deepseek.com.evil.com"));
    try std.testing.expect(!isOfficialEndpoint(.deepseek, "https://api.deepseek.com.evil.com./v1"));
    try std.testing.expect(!isOfficialEndpoint(.deepseek, "https://evil.example/api.deepseek.com"));
    try std.testing.expect(!isOfficialEndpoint(.deepseek, "https://api.deepseek.com@evil.example"));
    try std.testing.expect(!isOfficialEndpoint(.deepseek, "http://127.0.0.1:9"));
    try std.testing.expect(!isOfficialEndpoint(.deepseek, "https://api.moonshot.cn/v1"));
    try std.testing.expect(!isOfficialEndpoint(.gemini, "https://api.deepseek.com"));
    try std.testing.expect(!isOfficialEndpoint(.claude, "https://api.deepseek.com"));
    try std.testing.expect(!isOfficialEndpoint(.deepseek, "not a url"));
}

test "resolveOutputBudget caps catalog and builtin limits at half the window and leaves unknown models unsent" {
    const a = std.testing.allocator;
    var catalog = catalog_mod.Catalog.init(a);
    defer catalog.deinit();
    try catalog.loadFromModelsListJson("{\"data\":[{\"id\":\"tight\",\"max_tokens\":128000,\"max_input_tokens\":128000},{\"id\":\"window-only\",\"max_input_tokens\":500000}]}");

    const tight_window = resolveWindow(.{}, null, &catalog, .{}, 128_000, "tight");
    try std.testing.expectEqual(@as(u32, 128_000), tight_window.tokens());
    const tight = resolveOutputBudget(.max_completion_tokens, null, .{}, &catalog, .{}, tight_window, 4096, "tight");
    try std.testing.expectEqual(@as(u32, 64_000), tight.tokens);
    try std.testing.expectEqual(@as(u32, 64_000), tight.sent.?.tokens);

    const window_only = resolveWindow(.{}, null, &catalog, .{}, 128_000, "window-only");
    try std.testing.expectEqual(@as(u32, 500_000), window_only.tokens());
    const omitted = resolveOutputBudget(.max_completion_tokens, null, .{}, &catalog, .{}, window_only, 4096, "window-only");
    try std.testing.expectEqual(@as(u32, 4096), omitted.tokens);
    try std.testing.expect(omitted.sent == null);

    const undeclared = resolveOutputBudget(null, null, .{}, &catalog, .{}, tight_window, 4096, "tight");
    try std.testing.expectEqual(@as(u32, 4096), undeclared.tokens);
    try std.testing.expect(undeclared.sent == null);

    var decls = try image_capability.Declarations.init(a, &.{.{ .model = "tight", .max_tokens = 52_000 }});
    defer decls.deinit();
    const host_only = resolveOutputBudget(.max_completion_tokens, null, decls, &catalog, .{}, tight_window, 4096, "tight");
    try std.testing.expectEqual(@as(u32, 52_000), host_only.tokens);
    try std.testing.expect(host_only.sent == null);
}
