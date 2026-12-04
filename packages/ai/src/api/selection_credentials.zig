const std = @import("std");
const ids = @import("../provider/ids.zig");
const credential = @import("../provider/credential.zig");
const profile_mod = @import("../provider/profile.zig");
const config_doc = @import("../provider/config_doc.zig");
const config_store = @import("../provider/config_store.zig");
const api_key_store = @import("../provider/api_key_store.zig");
const oauth = @import("../provider/oauth.zig");
const runtime_binding = @import("../provider/runtime_binding.zig");
const oauth_exchange = @import("oauth_exchange.zig");
const auth = @import("../core/auth.zig");
const log = @import("metacodes-base").util.log;

const Slug = ids.Slug;
const ProviderProfile = profile_mod.ProviderProfile;

pub fn loadConfigDocument(allocator: std.mem.Allocator, state_root: []const u8) ?config_doc.Document {
    var store = config_store.Store.initHome(allocator, state_root) catch return null;
    defer store.deinit();
    return store.load() catch null;
}

pub fn poolFrom(
    document: *const config_doc.Document,
    provider_id: Slug,
    buffer: []credential.PoolEntry,
    env_fallback: credential.EnvLookup,
) []const credential.PoolEntry {
    const env = credential.EnvLookup.process();
    var len: usize = 0;
    for (document.providers.items) |*entry| {
        if (!entry.enabled) continue;
        if (!entry.id.eql(provider_id)) continue;
        for (entry.credentials.items()) |*member| {
            if (len == buffer.len) break;
            const secret = env.get(member.env.slice()) orelse env_fallback.get(member.env.slice()) orelse continue;
            const kind = credential.parseCredentialKind(member.kind.slice()) orelse continue;
            buffer[len] = .{
                .provider_id = entry.id,
                .id = member.id,
                .kind = kind,
                .secret = secret,
                .priority = member.priority,
                .account_or_plan = if (member.account_or_plan) |*label| label.slice() else null,
                .cooldown_until = member.cooldown_until,
                .status = if (member.invalid) .invalid else .active,
            };
            len += 1;
        }
    }
    return buffer[0..len];
}

pub const CredentialPool = struct {
    document: ?config_doc.Document = null,
    buffer: [config_doc.MAX_POOL_CREDENTIALS]credential.PoolEntry = undefined,
    len: usize = 0,

    pub fn load(pool: *CredentialPool, allocator: std.mem.Allocator, state_root: []const u8, provider_id: ?Slug, env_fallback: credential.EnvLookup) void {
        pool.document = loadConfigDocument(allocator, state_root);
        pool.scopeTo(provider_id, env_fallback);
    }

    pub fn scopeTo(pool: *CredentialPool, provider_id: ?Slug, env_fallback: credential.EnvLookup) void {
        pool.len = 0;
        const id = provider_id orelse return;
        if (pool.document) |*document| pool.len = poolFrom(document, id, &pool.buffer, env_fallback).len;
    }

    pub fn entries(pool: *const CredentialPool) []const credential.PoolEntry {
        return pool.buffer[0..pool.len];
    }

    pub fn deinit(pool: *CredentialPool) void {
        if (pool.document) |*document| document.deinit();
    }
};

pub const StoredKey = struct {
    allocator: std.mem.Allocator,
    file: ?api_key_store.Stored = null,
    metask_login: ?[]u8 = null,

    pub const Report = enum { warn, quiet };

    pub fn load(allocator: std.mem.Allocator, state_root: []const u8, provider_id: ?Slug, metask_login: bool, report: Report) StoredKey {
        var stored: StoredKey = .{ .allocator = allocator };
        const id = provider_id orelse return stored;
        stored.file = api_key_store.load(allocator, state_root, id) catch |err| blk: {
            if (report == .warn) log.warn("provider", "the stored key for {s} cannot be used: {s}", .{ id.slice(), @errorName(err) });
            break :blk null;
        };
        if (stored.file == null and metask_login and id.eqlText("metask")) {
            stored.metask_login = metaskLoginKey(allocator, state_root);
        }
        return stored;
    }

    pub fn entry(stored: *const StoredKey) ?credential.StoredEntry {
        if (stored.file) |*file| return file.entry();
        const key = stored.metask_login orelse return null;
        return .{ .kind = .api_key, .secret = key };
    }

    pub fn deinit(stored: *StoredKey) void {
        if (stored.file) |*file| file.deinit();
        if (stored.metask_login) |key| {
            std.crypto.secureZero(u8, key);
            stored.allocator.free(key);
        }
        stored.* = undefined;
    }
};

pub fn metaskLoginKey(allocator: std.mem.Allocator, state_root: []const u8) ?[]u8 {
    const path = auth.authFilePath(allocator, state_root) catch return null;
    defer allocator.free(path);
    var stored = auth.loadFromPath(allocator, path) catch return null;
    defer stored.deinit(allocator);
    const key = stored.api_key orelse return null;
    return allocator.dupe(u8, key) catch null;
}

pub fn servesOAuth(built: *const ProviderProfile) bool {
    if (built.oauth_token_url == null) return false;
    for (built.accepted_credential_kinds) |kind| {
        if (oauth.servesKind(kind)) return true;
    }
    return false;
}

pub fn oauthKindOf(built: *const ProviderProfile) credential.CredentialKind {
    for (built.accepted_credential_kinds) |kind| {
        if (oauth.servesKind(kind)) return kind;
    }
    return .openai_oauth;
}

pub fn exchangeAccessToken(
    session: *oauth.Session,
    built: *const ProviderProfile,
    allocator: std.mem.Allocator,
    io: std.Io,
    now_seconds: i64,
    timeout_ms: u32,
) ![]u8 {
    if (built.id.eqlText("metask")) return oauth_exchange.metaskAccessToken(session, io, now_seconds, timeout_ms);
    var exchange = oauth_exchange.HttpExchange{
        .allocator = allocator,
        .io = io,
        .endpoint = .{
            .token_url = built.oauth_token_url orelse return error.NoTokens,
            .client_id = session.clientIdFor(built.oauth_client_id),
        },
        .timeout_ms = timeout_ms,
    };
    return session.accessToken(now_seconds, exchange.exchange());
}

pub const Context = struct {
    cli_api_key: ?runtime_binding.ScopedSecret = null,
    env_fallback: credential.EnvLookup = credential.EnvLookup.empty(),
    now_seconds: i64,
};

pub fn sources(
    pool: *const CredentialPool,
    stored: *const StoredKey,
    oauth_entry: ?credential.StoredEntry,
    context: Context,
) runtime_binding.CredentialSources {
    return .{
        .pool = pool.entries(),
        .stored_api_key = stored.entry(),
        .cli_api_key = context.cli_api_key,
        .stored_oauth = oauth_entry,
        .precedence = if (oauth_entry != null) .oauth_first else .api_key_first,
        .env = credential.EnvLookup.process(),
        .env_fallback = context.env_fallback,
        .now_seconds = context.now_seconds,
    };
}
