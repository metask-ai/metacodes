const std = @import("std");
const model_error = @import("metacodes-internal").api.model_error;
const auth = @import("metacodes-internal").core.auth;
const app_mod = @import("app.zig");
const profile_mod = @import("metacodes-internal").provider.profile;
const provider_host_mod = @import("metacodes-internal").provider.host;
const shared = @import("metacodes-base").next_step;
const Route = shared.Route;

/// The provider this session's requests go to: the route the kernel has in
/// force (a `--provider` start, a stored default, a `/model` pick), else the
/// one startup resolved, else the historical path, which is Metask. Null when
/// that provider is not in the registry.
pub fn routeOf(app: *app_mod.App) ?Route {
    const host = app.providerHost() catch null;
    if (host) |live| if (currentProfile(live)) |profile| return routeFor(profile);
    const name = app.config.resolved_provider_id orelse app.config.provider_profile orelse return .metask;
    if (std.ascii.eqlIgnoreCase(name, "metask")) return .metask;
    const live = host orelse return null;
    const profile = live.registry.find(name) orelse return null;
    return routeFor(profile);
}

pub fn sentOnMessages(app: *app_mod.App) bool {
    const host = app.providerHost() catch return app.config.provider_kind == .anthropic;
    const current = host.kernel.currentOfferId() orelse return app.config.provider_kind == .anthropic;
    const offer = host.kernel.catalogSnapshot().find(current) orelse
        (if (host.retired) |*previous| previous.find(current) else null) orelse
        return app.config.provider_kind == .anthropic;
    return std.mem.eql(u8, offer.protocol, "anthropic_messages");
}

/// The profile of the offer the kernel has in force. The retired catalog is
/// read too: a provider disabled since keeps the session it is running.
fn currentProfile(host: *provider_host_mod.Host) ?*const profile_mod.ProviderProfile {
    const current = host.kernel.currentOfferId() orelse return null;
    const offer = host.kernel.catalogSnapshot().find(current) orelse
        (if (host.retired) |*previous| previous.find(current) else null) orelse
        return null;
    return host.registry.findById(offer.provider_id);
}

pub fn routeFor(profile: *const profile_mod.ProviderProfile) Route {
    if (profile.id.eqlText("metask")) return .metask;
    const variable = keyVariable(profile.*);
    return .{
        .provider = .{
            .name = profile.display_name,
            .key_variable = variable,
            // Signed in to on the provider's own site: for the key it creates
            // (OpenRouter), or with no key to check instead (`chatgpt-codex`).
            .sign_in = if (profile.key_grant != null or (variable == null and profile.declaresInteractiveOAuth())) profile.id.slice() else null,
            .key_grant = profile.key_grant != null,
        },
    };
}

/// The canonical variable of the first credential kind the profile accepts
/// that has one, as its credential help names it.
fn keyVariable(profile: profile_mod.ProviderProfile) ?[]const u8 {
    for (profile.accepted_credential_kinds) |kind| {
        if (profile.canonicalEnvAlias(kind)) |name| return name;
    }
    return null;
}

// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

const Surface = shared.Surface;
const Situation = shared.Situation;

fn situation(category: model_error.Category, code: ?[]const u8) ?Situation {
    return shared.situation(category, code);
}

const Input = struct {
    category: model_error.Category,
    /// The upstream code `model_error` parsed, if any.
    code: ?[]const u8 = null,
    route: Route,
    /// This install's `<state root>/.env`; empty when it has no state root.
    env_path: []const u8 = "",
    surface: Surface,
    /// How long until the request can succeed, when the failure said
    /// (`model_error.Detail.retry_after_ms`).
    retry_after_ms: ?u64 = null,
    metask_signed_in: bool = false,
    sent_on_messages: bool = true,
};

fn render(allocator: std.mem.Allocator, input: Input) !?[]u8 {
    const advice = shared.Advice.fromFailure(input) orelse return null;
    return advice.render(allocator, .{
        .route = input.route,
        .env_path = input.env_path,
        .metask_site_url = auth.METASK_SITE_URL,
        .metask_signed_in = input.metask_signed_in,
        .sent_on_messages = input.sent_on_messages,
    }, input.surface);
}

const deepseek: Route = .{ .provider = .{ .name = "DeepSeek", .key_variable = "DEEPSEEK_API_KEY" } };
const state_env_path = "/home/u/.local/opt/metacodes/state/.env";

/// `render`'s line for `input`; "" when it keeps the caller's advice.
fn lineFor(input: Input) ![]u8 {
    return (try render(testing.allocator, input)) orelse try testing.allocator.dupe(u8, "");
}

fn expectLine(expected: []const u8, input: Input) !void {
    const line = try lineFor(input);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings(expected, line);
}

test "a rejected Metask sign-in, 401 or 403, says sign in again" {
    for ([_]model_error.Category{ .authentication, .permission }) |category| {
        try expectLine("Your Metask sign-in is no longer valid. Sign in again: /login", .{
            .category = category,
            .code = "authentication_error",
            .route = .metask,
            .env_path = state_env_path,
            .surface = .interactive,
        });
    }
}

test "another provider's rejected key names its variable and this install's .env" {
    try expectLine("DeepSeek rejected the API key. Check DEEPSEEK_API_KEY in " ++ state_env_path ++ " or your shell, then restart.", .{
        .category = .authentication,
        .route = deepseek,
        .env_path = state_env_path,
        .surface = .interactive,
    });
    try expectLine("Kimi Code rejected the API key. Check KIMI_CODE_API_KEY in " ++ state_env_path ++ " or your shell, then restart.", .{
        .category = .permission,
        .route = .{ .provider = .{ .name = "Kimi Code", .key_variable = "KIMI_CODE_API_KEY" } },
        .env_path = state_env_path,
        .surface = .interactive,
    });
    // No state root: no file to name. No variable: no name to give.
    try expectLine("DeepSeek rejected the API key. Check DEEPSEEK_API_KEY in your shell, then restart.", .{
        .category = .authentication,
        .route = deepseek,
        .surface = .interactive,
    });
    try expectLine("House relay rejected the API key. Check the key configured for it, then restart.", .{
        .category = .authentication,
        .route = .{ .provider = .{ .name = "House relay", .key_variable = null } },
        .env_path = state_env_path,
        .surface = .interactive,
    });
}

test "HTTP 402 says top up or switch provider" {
    try expectLine("Your Metask balance has run out. Top up your Metask account, or switch provider: /model", .{
        .category = .payment_required,
        .code = "insufficient_balance",
        .route = .metask,
        .surface = .interactive,
    });
    // The status alone decides, with any code or none.
    try expectLine("DeepSeek reports no balance or quota left. Top up with DeepSeek, or switch provider: /model", .{
        .category = .payment_required,
        .route = deepseek,
        .env_path = state_env_path,
        .surface = .interactive,
    });
}

test "429 with insufficient_quota is a used-up quota, not a rate limit" {
    try expectLine("OpenAI reports no balance or quota left. Top up with OpenAI, or switch provider: /model", .{
        .category = .rate_limited,
        .code = "insufficient_quota",
        .route = .{ .provider = .{ .name = "OpenAI", .key_variable = "OPENAI_API_KEY" } },
        .surface = .interactive,
    });
    try testing.expectEqual(@as(?Situation, null), situation(.rate_limited, "rate_limit_exceeded"));
    try testing.expectEqual(@as(?Situation, null), situation(.rate_limited, null));
}

test "the upstream code insufficient_balance names the balance whatever the status" {
    for ([_]model_error.Category{ .invalid_request, .unknown, .authentication, .permission, .server_error }) |category| {
        try expectLine("Your Metask balance has run out. Top up your Metask account, or switch provider: /model", .{
            .category = category,
            .code = "insufficient_balance",
            .route = .metask,
            .surface = .interactive,
        });
    }
    try testing.expectEqual(@as(?Situation, .balance_exhausted), situation(.unknown, "insufficient_quota"));
    // Only those exact codes: a code that merely mentions one is not it.
    try testing.expectEqual(@as(?Situation, null), situation(.invalid_request, "Insufficient_Balance"));
    try testing.expectEqual(@as(?Situation, null), situation(.invalid_request, "insufficient_balance_warning"));
}

test "a suspended account says so, not sign in again, whatever the status" {
    try expectLine("Your Metask account is suspended. See to it at https://www.metask-ai.com, or switch provider: /model", .{
        .category = .permission,
        .code = "account_suspended",
        .route = .metask,
        .env_path = state_env_path,
        .surface = .interactive,
    });
    try expectLine("DeepSeek reports the account is suspended. See to it with DeepSeek, or switch provider: --provider", .{
        .category = .authentication,
        .code = "account_suspended",
        .route = .{ .provider = .{ .name = "DeepSeek", .key_variable = "DEEPSEEK_API_KEY" } },
        .env_path = state_env_path,
        .surface = .{ .print = "metacodes" },
    });
}

test "the gateway's key_quota_exhausted is a used-up quota" {
    try expectLine("Your Metask balance has run out. Top up your Metask account, or switch provider: /model", .{
        .category = .permission,
        .code = "key_quota_exhausted",
        .route = .metask,
        .env_path = state_env_path,
        .surface = .interactive,
    });
}

test "a sign-in provider whose sign-in is refused is told to sign in again, with the command" {
    const codex: Route = .{ .provider = .{ .name = "ChatGPT (Codex)", .key_variable = null, .sign_in = "chatgpt-codex" } };
    try expectLine("Your ChatGPT (Codex) sign-in is no longer valid. Sign in again: /login chatgpt-codex", .{
        .category = .authentication,
        .route = codex,
        .surface = .interactive,
    });
    try expectLine("Your ChatGPT (Codex) sign-in is no longer valid. Sign in again: metacodes-dev login --provider chatgpt-codex", .{
        .category = .permission,
        .route = codex,
        .surface = .{ .print = "metacodes-dev" },
    });
}

test "a used-up plan says when it resets; a plan without the service says to switch" {
    const codex: Route = .{ .provider = .{ .name = "ChatGPT (Codex)", .key_variable = null, .sign_in = "chatgpt-codex" } };
    try expectLine("ChatGPT (Codex) reports the plan's usage limit is reached; it resets in about 2 h 5 min. Wait until then, or switch provider: /model", .{
        .category = .rate_limited,
        .code = "usage_limit_reached",
        .route = codex,
        .surface = .interactive,
        .retry_after_ms = (2 * 3600 + 5 * 60) * 1000,
    });
    try expectLine("ChatGPT (Codex) reports the plan's usage limit is reached. Wait for it to reset, or switch provider: --provider", .{
        .category = .rate_limited,
        .code = "usage_limit_reached",
        .route = codex,
        .surface = .{ .print = "metacodes" },
    });
    try expectLine("ChatGPT (Codex) reports that the plan does not include it. Switch provider: /model", .{
        .category = .rate_limited,
        .code = "usage_not_included",
        .route = codex,
        .surface = .interactive,
    });
}

test "#1559: Metask's unsupported_endpoint names the Chat Completions flags under -p, and in the TUI what the route can do" {
    const flags = "Metask does not serve this model on the endpoint this route sent it to. Send it to Chat Completions: --provider metask --openai-protocol chat_completions";
    for ([_]bool{ false, true }) |signed_in| {
        try expectLine(flags, .{ .category = .invalid_request, .code = "unsupported_endpoint", .route = .metask, .surface = .{ .print = "metacodes" }, .metask_signed_in = signed_in });
    }
    try expectLine("Metask does not serve this model on the Messages endpoint an API key uses. Sign in with /login, then choose it in /model.", .{
        .category = .invalid_request,
        .code = "unsupported_endpoint",
        .route = .metask,
        .surface = .interactive,
    });
    try expectLine("Metask does not serve this model on the endpoint this route sent it to. Choose it again in /model, which reads Metask's current model list.", .{
        .category = .invalid_request,
        .code = "unsupported_endpoint",
        .route = .metask,
        .surface = .interactive,
        .metask_signed_in = true,
    });
    try expectLine("", .{ .category = .invalid_request, .code = "unsupported_endpoint", .route = deepseek, .surface = .interactive });
}

test "#1559: Metask's unsupported_endpoint on a request already sent to Chat Completions names no Chat Completions flags" {
    try expectLine("", .{ .category = .invalid_request, .code = "unsupported_endpoint", .route = .metask, .surface = .{ .print = "metacodes" }, .sent_on_messages = false });
    try expectLine("", .{ .category = .invalid_request, .code = "unsupported_endpoint", .route = .metask, .surface = .interactive, .sent_on_messages = false });
    try expectLine("Metask does not serve this model on the endpoint this route sent it to. Choose it again in /model, which reads Metask's current model list.", .{
        .category = .invalid_request,
        .code = "unsupported_endpoint",
        .route = .metask,
        .surface = .interactive,
        .metask_signed_in = true,
        .sent_on_messages = false,
    });
}

test "every other failure keeps the caller's advice" {
    for (std.enums.values(model_error.Category)) |category| {
        const expected: ?Situation = switch (category) {
            .authentication, .permission => .credential_rejected,
            .payment_required => .balance_exhausted,
            else => null,
        };
        try testing.expectEqual(expected, situation(category, null));
        // An upstream code that names something else changes nothing.
        try testing.expectEqual(expected, situation(category, "billing_error"));
        if (expected != null) continue;
        for ([_]Route{ .metask, deepseek }) |route| {
            for ([_]Surface{ .interactive, .{ .print = "metacodes" } }) |surface| {
                try testing.expectEqual(@as(?[]u8, null), try render(testing.allocator, .{
                    .category = category,
                    .code = "server_error",
                    .route = route,
                    .env_path = state_env_path,
                    .surface = surface,
                }));
            }
        }
    }
}

test "-p names the command that was run and --provider instead of the slash commands" {
    const print: Surface = .{ .print = "metacodes-dev" };
    try expectLine("Your Metask sign-in is no longer valid. Sign in again: metacodes-dev login", .{
        .category = .authentication,
        .route = .metask,
        .surface = print,
    });
    try expectLine("Your Metask balance has run out. Top up your Metask account, or switch provider: --provider", .{
        .category = .payment_required,
        .route = .metask,
        .surface = print,
    });
    try expectLine("DeepSeek reports no balance or quota left. Top up with DeepSeek, or switch provider: --provider", .{
        .category = .rate_limited,
        .code = "insufficient_quota",
        .route = deepseek,
        .surface = print,
    });
    // A rejected key names no command: the line is the TUI's.
    try expectLine("DeepSeek rejected the API key. Check DEEPSEEK_API_KEY in " ++ state_env_path ++ " or your shell, then restart.", .{
        .category = .authentication,
        .route = deepseek,
        .env_path = state_env_path,
        .surface = print,
    });
    for ([_]Situation{ .credential_rejected, .balance_exhausted }) |which| {
        const category: model_error.Category = if (which == .credential_rejected) .authentication else .payment_required;
        for ([_]Route{ .metask, deepseek }) |route| {
            const line = try lineFor(.{ .category = category, .route = route, .env_path = state_env_path, .surface = print });
            defer testing.allocator.free(line);
            try testing.expect(std.mem.indexOf(u8, line, "/login") == null);
            try testing.expect(std.mem.indexOf(u8, line, "/model") == null);
            try testing.expect(std.mem.indexOf(u8, line, "/retry") == null);
        }
    }
}

test "every built-in provider names its key's variable or its sign-in; Metask is the Metask route" {
    const registry = @import("metacodes-internal").provider.registry;
    for (&registry.BUILTIN_PROFILES) |*profile| {
        switch (routeFor(profile)) {
            .metask => try testing.expect(profile.id.eqlText("metask")),
            .provider => |provider| {
                try testing.expectEqualStrings(profile.display_name, provider.name);
                if (provider.key_variable == null and provider.sign_in == null) {
                    std.debug.print("{s} declares no key variable and no sign-in\n", .{profile.id.slice()});
                    return error.TestUnexpectedResult;
                }
            },
        }
    }
    try testing.expectEqualStrings("chatgpt-codex", routeFor(&registry.chatgpt_codex.PROFILE).provider.sign_in.?);
    try testing.expect(!routeFor(&registry.chatgpt_codex.PROFILE).provider.key_grant);
    try testing.expect(routeFor(&registry.openai.PROFILE).provider.sign_in == null);
    // The kind decides, not `.api_key`: Kimi Code's and the GLM plan's keys
    // are kinds of their own. OpenAI also takes OAuth kinds, which have none.
    try testing.expectEqualStrings("DEEPSEEK_API_KEY", routeFor(&registry.deepseek.PROFILE).provider.key_variable.?);
    try testing.expectEqualStrings("KIMI_CODE_API_KEY", routeFor(&registry.kimi_code.PROFILE).provider.key_variable.?);
    try testing.expectEqualStrings("ZAI_API_KEY", routeFor(&registry.zai_coding_plan.PROFILE).provider.key_variable.?);
    try testing.expectEqualStrings("OPENAI_API_KEY", routeFor(&registry.openai.PROFILE).provider.key_variable.?);
}

test "OpenRouter, whose site creates the key: a refused key signs in again; its 403 keeps the provider's own words" {
    const registry = @import("metacodes-internal").provider.registry;
    const openrouter = routeFor(&registry.openrouter.PROFILE);
    try testing.expectEqualStrings("openrouter", openrouter.provider.sign_in.?);
    try testing.expect(openrouter.provider.key_grant);
    try expectLine("OpenRouter no longer accepts this key. Sign in again: /login openrouter", .{
        .category = .authentication,
        .route = openrouter,
        .env_path = state_env_path,
        .surface = .interactive,
    });
    try expectLine("OpenRouter no longer accepts this key. Sign in again: metacodes-dev login --provider openrouter", .{
        .category = .authentication,
        .route = openrouter,
        .env_path = state_env_path,
        .surface = .{ .print = "metacodes-dev" },
    });
    // A spent key limit, a guardrail: not a key to replace.
    try expectLine("", .{ .category = .permission, .route = openrouter, .env_path = state_env_path, .surface = .interactive });
    try expectLine("OpenRouter reports no balance or quota left. Top up with OpenRouter, or switch provider: /model", .{
        .category = .payment_required,
        .route = openrouter,
        .surface = .interactive,
    });
    // A provider without a sign-in of its own keeps pointing at its variable.
    try testing.expect(routeFor(&registry.deepseek.PROFILE).provider.sign_in == null);
}
