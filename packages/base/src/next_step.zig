//! What to do next when a model request failed because the sign-in or key was
//! rejected or the balance ran out. Retrying cannot help there, so the last
//! line of the failure says what can; every other failure keeps the advice the
//! caller had (`/retry` in the TUI, nothing more under `-p`).
//!
//! - HTTP 401 or 403 (`authentication`, `permission`): the credential was
//!   rejected. Metask: sign in again. Another provider: check its key where
//!   it is read from, then restart.
//! - HTTP 402 (`payment_required`), or the upstream code `insufficient_balance`,
//!   `insufficient_quota` or `key_quota_exhausted` whatever the status (OpenAI
//!   answers a used-up quota with 429): top up, or switch provider.
//! - The upstream code `account_suspended` (Metask's gateway answers it with
//!   a 403): the account itself is suspended, which signing in again cannot
//!   cure. See to it on the provider's site, or switch provider.
//! - The upstream code `usage_limit_reached` (a subscription plan's usage
//!   window is used up, the Codex backend's 429): wait for the reset, which
//!   the failure's `retry_after_ms` says when it is known, or switch provider.
//! - The upstream code `usage_not_included` (the plan does not include the
//!   service at all): switch provider.
//!
//! A provider that is signed in to rather than given a key (`chatgpt-codex`)
//! is told to sign in again, with the command that does it.
//!

const std = @import("std");
const usage = @import("util/usage.zig");

/// Where the line is shown.
pub const Surface = union(enum) {
    /// The TUI: `/login`, `/model`.
    interactive,
    /// `-p`: the command the user ran (`app/invocation.zig`), for `<command> login`.
    print: []const u8,
};

/// The provider the failed request went to.
pub const Route = union(enum) {
    metask,
    provider: Provider,

    pub const Provider = struct {
        /// `ProviderProfile.display_name`.
        name: []const u8,
        /// The canonical variable its key is read from; null when the profile
        /// declares none.
        key_variable: ?[]const u8,
        /// The provider id `/login <id>` signs in with, for a provider one
        /// signs in to on its own site; null for every other.
        sign_in: ?[]const u8 = null,
        /// That sign-in hands back a key of the user's own account
        /// (`ProviderProfile.key_grant`: OpenRouter), refused like any key;
        /// false for an OAuth sign-in with no key (`chatgpt-codex`).
        key_grant: bool = false,
    };
};

/// Why a retry cannot help.
pub const Situation = enum {
    /// HTTP 401 or 403: the sign-in or the key was not accepted.
    credential_rejected,
    /// HTTP 402, or an upstream code that says the balance or quota is gone.
    balance_exhausted,
    /// `account_suspended`: the account behind the credential is suspended.
    account_suspended,
    /// The plan's usage window is used up until it resets.
    usage_limit,
    /// The plan does not include the service.
    plan_excludes,
    endpoint_unsupported,
};

/// The upstream codes that mean no balance or quota is left, whatever the
/// status says.
const balance_codes = [_][]const u8{ "insufficient_balance", "insufficient_quota", "key_quota_exhausted" };

/// The situation `category` and the upstream `code` describe; null for every
/// other failure. A code that names the balance outranks the status.
pub fn situation(category: anytype, code: ?[]const u8) ?Situation {
    if (code) |value| {
        // A suspended account is refused like a bad credential (403), but
        // a new sign-in or key cannot cure it: the code outranks the status.
        if (std.mem.eql(u8, value, "account_suspended")) return .account_suspended;
        for (balance_codes) |known| {
            if (std.mem.eql(u8, value, known)) return .balance_exhausted;
        }
        // A plan's usage window, used up or never included: waiting seconds
        // or a new sign-in does not change it.
        if (std.mem.eql(u8, value, "usage_limit_reached")) return .usage_limit;
        if (std.mem.eql(u8, value, "usage_not_included")) return .plan_excludes;
        if (std.mem.eql(u8, value, "unsupported_endpoint")) return .endpoint_unsupported;
    }
    return switch (category) {
        .payment_required => .balance_exhausted,
        .authentication, .permission => .credential_rejected,
        .not_found,
        .invalid_request,
        .context_window,
        .rate_limited,
        .overloaded,
        .server_error,
        .timeout,
        .connection,
        .stream_interrupted,
        .output_limit,
        .unexpected_html,
        .unknown,
        => null,
    };
}

pub const Context = struct {
    route: Route,
    env_path: []const u8,
    metask_site_url: []const u8,
    metask_signed_in: bool = false,
    metask_sent_to_messages: bool = false,
};

pub const Advice = struct {
    reason: Situation,
    forbidden: bool,
    retry_after_ms: ?u64,

    pub fn fromFailure(failure: anytype) ?Advice {
        return .{
            .reason = situation(failure.category, failure.code) orelse return null,
            .forbidden = failure.category == .permission,
            .retry_after_ms = failure.retry_after_ms,
        };
    }

    pub fn render(self: Advice, allocator: std.mem.Allocator, context: Context, surface: Surface) error{OutOfMemory}!?[]u8 {
        const switch_provider = switch (surface) {
            .interactive => "/model",
            .print => "--provider",
        };
        return switch (self.reason) {
            .credential_rejected => switch (context.route) {
                .metask => switch (surface) {
                    .interactive => try allocator.dupe(u8, "Your Metask sign-in is no longer valid. Sign in again: /login"),
                    .print => |command| try std.fmt.allocPrint(allocator, "Your Metask sign-in is no longer valid. Sign in again: {s} login", .{command}),
                },
                .provider => |provider| rejected: {
                    const id = provider.sign_in orelse break :rejected try keyRejected(allocator, provider, context.env_path);
                    if (provider.key_grant and self.forbidden) break :rejected null;
                    if (provider.key_grant) break :rejected switch (surface) {
                        .interactive => try std.fmt.allocPrint(allocator, "{s} no longer accepts this key. Sign in again: /login {s}", .{ provider.name, id }),
                        .print => |command| try std.fmt.allocPrint(allocator, "{s} no longer accepts this key. Sign in again: {s} login --provider {s}", .{ provider.name, command, id }),
                    };
                    break :rejected switch (surface) {
                        .interactive => try std.fmt.allocPrint(allocator, "Your {s} sign-in is no longer valid. Sign in again: /login {s}", .{ provider.name, id }),
                        .print => |command| try std.fmt.allocPrint(allocator, "Your {s} sign-in is no longer valid. Sign in again: {s} login --provider {s}", .{ provider.name, command, id }),
                    };
                },
            },
            .usage_limit => blk: {
                const name = routeName(context.route);
                const wait_ms = self.retry_after_ms orelse
                    break :blk try std.fmt.allocPrint(allocator, "{s} reports the plan's usage limit is reached. Wait for it to reset, or switch provider: {s}", .{ name, switch_provider });
                var wait_buffer: [64]u8 = undefined;
                const wait = usage.waitText(&wait_buffer, wait_ms / std.time.ms_per_s);
                break :blk try std.fmt.allocPrint(allocator, "{s} reports the plan's usage limit is reached; it resets {s}. Wait until then, or switch provider: {s}", .{ name, wait, switch_provider });
            },
            .plan_excludes => try std.fmt.allocPrint(allocator, "{s} reports that the plan does not include it. Switch provider: {s}", .{ routeName(context.route), switch_provider }),
            .balance_exhausted => switch (context.route) {
                .metask => try std.fmt.allocPrint(allocator, "Your Metask balance has run out. Top up your Metask account, or switch provider: {s}", .{switch_provider}),
                .provider => |provider| try std.fmt.allocPrint(allocator, "{s} reports no balance or quota left. Top up with {s}, or switch provider: {s}", .{ provider.name, provider.name, switch_provider }),
            },
            .endpoint_unsupported => switch (context.route) {
                .metask => switch (surface) {
                    .print => if (context.metask_sent_to_messages)
                        try allocator.dupe(u8, "Metask does not serve this model on the endpoint this route sent it to. Send it to Chat Completions: --provider metask --openai-protocol chat_completions")
                    else
                        null,
                    .interactive => if (context.metask_signed_in)
                        try allocator.dupe(u8, "Metask does not serve this model on the endpoint this route sent it to. Choose it again in /model, which reads Metask's current model list.")
                    else if (context.metask_sent_to_messages)
                        try allocator.dupe(u8, "Metask does not serve this model on the Messages endpoint an API key uses. Sign in with /login, then choose it in /model.")
                    else
                        null,
                },
                .provider => null,
            },
            .account_suspended => switch (context.route) {
                .metask => try std.fmt.allocPrint(allocator, "Your Metask account is suspended. See to it at {s}, or switch provider: {s}", .{ context.metask_site_url, switch_provider }),
                .provider => |provider| try std.fmt.allocPrint(allocator, "{s} reports the account is suspended. See to it with {s}, or switch provider: {s}", .{ provider.name, provider.name, switch_provider }),
            },
        };
    }
};

fn routeName(route: Route) []const u8 {
    return switch (route) {
        .metask => "Metask",
        .provider => |provider| provider.name,
    };
}

/// Where the rejected key is read from: the provider's variable, in this
/// install's `.env` or the shell. Without a state root there is no `.env`;
/// without a variable there is no name to give.
fn keyRejected(allocator: std.mem.Allocator, provider: Route.Provider, env_path: []const u8) error{OutOfMemory}![]u8 {
    const variable = provider.key_variable orelse
        return std.fmt.allocPrint(allocator, "{s} rejected the API key. Check the key configured for it, then restart.", .{provider.name});
    if (env_path.len == 0)
        return std.fmt.allocPrint(allocator, "{s} rejected the API key. Check {s} in your shell, then restart.", .{ provider.name, variable });
    return std.fmt.allocPrint(allocator, "{s} rejected the API key. Check {s} in {s} or your shell, then restart.", .{ provider.name, variable, env_path });
}
