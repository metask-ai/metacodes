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

/// Materialize `provider_id`'s configured credential pool.
///
/// Takes the document by pointer and **does not own it**: the returned
/// entries borrow the account label out of it, so a version of this that
/// loaded and freed the document internally would hand back dangling
/// slices. The caller keeps the document alive for as long as it uses the
/// pool.
///
/// Only that provider's `providers.<id>.credentials[]`: a key is one
/// vendor's, and another provider's members would otherwise be offered
/// to this one's routes whenever its profile accepts their kind.
///
/// Secrets come from the named environment variables, never from the
/// document: that document is read by several tools and is not mode 0600.
/// A variable the process environment leaves unset is read from
/// `env_fallback`, the host's layer below it (`<state root>/.env`, #486).
pub fn poolFrom(
    document: *const config_doc.Document,
    provider_id: Slug,
    buffer: []credential.PoolEntry,
    env_fallback: credential.EnvLookup,
) []const credential.PoolEntry {
    const env = credential.EnvLookup.process();
    var len: usize = 0;
    // Iterated by pointer, so `slice()` reads the stored entry rather than
    // a loop-local copy that dies at the end of the iteration.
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
                // Learned state from previous runs: a cooldown recorded
                // here is why the next process skips the credential instead
                // of rediscovering the same rate limit by hitting it.
                .cooldown_until = member.cooldown_until,
                .status = if (member.invalid) .invalid else .active,
            };
            len += 1;
        }
    }
    return buffer[0..len];
}

/// The configured credential pool as a binding reads it: one provider's
/// members (`poolFrom`). The document outlives the pool: its entries
/// borrow their account labels from it.
pub const CredentialPool = struct {
    document: ?config_doc.Document = null,
    buffer: [config_doc.MAX_POOL_CREDENTIALS]credential.PoolEntry = undefined,
    len: usize = 0,

    pub fn load(pool: *CredentialPool, allocator: std.mem.Allocator, state_root: []const u8, provider_id: ?Slug, env_fallback: credential.EnvLookup) void {
        pool.document = loadConfigDocument(allocator, state_root);
        pool.scopeTo(provider_id, env_fallback);
    }

    /// `provider_id`'s members of the loaded document; none for null.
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

/// The key stored for one provider: the one `login --provider` stored in
/// its own file, else, for Metask, the key `metacodes login` stored in
/// `auth.json` (#488) when `metask_login` allows it. The caller passes
/// `metask_login` true when the session runs neither on Metask's API-key
/// route (whose key the caller supplies itself) nor on its device login. A
/// session started on another provider then still has the sign-in it
/// would have started on, as the startup order reads it: behind
/// `METASK_API_KEY`, which outranks `auth.json` there too.
pub const StoredKey = struct {
    allocator: std.mem.Allocator,
    file: ?api_key_store.Stored = null,
    /// Owned; wiped by `deinit`.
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

/// The API key `metacodes login` stored in `auth.json` (owned), or null.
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

/// The kind an OAuth token for `built` is presented as: the profile's
/// own, not a constant. A profile that accepts only `openai_codex_oauth`
/// would reject a token labelled `openai_oauth`, and the failure would
/// look like a missing credential rather than a mislabelled one.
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
    // Metask's control plane is JSON-only and intentionally rejects the
    // generic form-encoded RFC 6749 request, so every caller that may refresh
    // a Metask session goes through this branch.
    if (built.id.eqlText("metask")) return oauth_exchange.metaskAccessToken(session, io, now_seconds, timeout_ms);
    var exchange = oauth_exchange.HttpExchange{
        .allocator = allocator,
        .io = io,
        .endpoint = .{
            .token_url = built.oauth_token_url orelse return error.NoTokens,
            // The refresh grant must present the same OAuth client the
            // authorization grant was issued to. The login records it; the
            // profile supplies it when it declares one; the provider id is the
            // historical last resort for a login persisted before either existed.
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
