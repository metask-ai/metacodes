//! Provider-scoped OAuth lifecycle (issue #16, delivery slice P1).
//!
//! This is the lifecycle for *any* provider that declares an OAuth credential
//! kind — Metask, OpenAI, and Codex — kept in the provider subsystem so it is
//! reachable from provider-scoped credential resolution and so a token for one
//! vendor can never satisfy another.
//!
//! Three properties are the whole point:
//!
//! - **Single flight.** N turns discovering an expired access token at once
//!   perform *one* refresh. Without this, a rotated refresh token makes the
//!   losers of the race present a token the server has already invalidated, and
//!   the session dies with an authentication error that looks random.
//! - **Rotated-refresh persistence is atomic.** A provider that returns a new
//!   refresh token has invalidated the old one; a crash between "used" and
//!   "saved" would lock the user out permanently. The write goes through the
//!   same temp-file + fsync + rename path the config store uses.
//! - **Nothing here performs I/O.** The token exchange is a caller-supplied
//!   function, so this module has no transport dependency and every test drives
//!   a fake exchange rather than a network.

const std = @import("std");
const util_fs = @import("metacodes-base").util.fs;
const util_time = @import("metacodes-base").util.time;
const log = @import("metacodes-base").util.log;
const sync = @import("platform").sync;
const pfs = @import("platform").fs;
const platform_paths = @import("platform").paths;
const platform_thread = @import("platform").thread;
const ids = @import("ids.zig");
const profile_mod = @import("profile.zig");
const json_util = @import("metacodes-base").util.json;
const chatgpt_claims = @import("chatgpt_claims.zig");

pub const Slug = ids.Slug;

/// Refresh this many seconds before the server's expiry. A token that expires
/// mid-flight fails the request it was attached to, so the margin has to cover
/// a slow request rather than just clock skew.
pub const REFRESH_MARGIN_SECONDS: i64 = 120;

pub const DEFAULT_SHUTDOWN_GRACE_MS: u32 = 2_000;

pub const SUPERSEDED_ACCESS_TOKENS: usize = 32;

const Sha256 = std.crypto.hash.sha2.Sha256;
const AccessDigest = [Sha256.digest_length]u8;

fn accessDigest(access_token: []const u8) AccessDigest {
    var digest: AccessDigest = undefined;
    Sha256.hash(access_token, &digest, .{});
    return digest;
}

pub const OAuthError = error{
    OutOfMemory,
    NoTokens,
    GatewayChanged,
    /// The provider refused the refresh token. Retrying cannot help — the user
    /// has to log in again — so this is deliberately not a transport error.
    RefreshRejected,
    RefreshFailed,
    MalformedTokenResponse,
    PersistFailed,
    NoHome,
    PathTooLong,
    Aborted,
};

pub const TokenSet = struct {
    access_token: []u8,
    refresh_token: []u8,
    /// Unix seconds. The value the provider reported, not a local guess.
    expires_at: i64,
    token_type: []u8,
    scope: ?[]u8 = null,
    /// The account the tokens are for, when they name one: for an OpenAI
    /// sign-in, the ChatGPT workspace (`chatgpt_claims.zig`). Not a secret;
    /// kept across a refresh whose answer names none.
    account_id: ?[]u8 = null,
    /// Metask session metadata. Optional for backward-compatible stores.
    gateway_url: ?[]u8 = null,
    models_url: ?[]u8 = null,
    client_name: ?[]u8 = null,

    pub fn deinit(self: *TokenSet, allocator: std.mem.Allocator) void {
        secureFree(allocator, self.access_token);
        secureFree(allocator, self.refresh_token);
        allocator.free(self.token_type);
        if (self.scope) |value| allocator.free(value);
        if (self.account_id) |value| allocator.free(value);
        if (self.gateway_url) |value| allocator.free(value);
        if (self.models_url) |value| allocator.free(value);
        if (self.client_name) |value| allocator.free(value);
        self.* = undefined;
    }

    pub fn isExpiredAt(self: TokenSet, now_seconds: i64) bool {
        return now_seconds + REFRESH_MARGIN_SECONDS >= self.expires_at;
    }
};

/// What a token endpoint returned. The caller fills this in; parsing the wire
/// format is `parseTokenResponse`.
pub const RefreshOutcome = struct {
    access_token: []const u8,
    /// Absent means the provider kept the existing refresh token. Present means
    /// it rotated, and the old one is already dead.
    refresh_token: ?[]const u8 = null,
    expires_in_seconds: i64,
    token_type: []const u8 = "Bearer",
    scope: ?[]const u8 = null,
    /// The account the tokens are for (`TokenSet.account_id`). Absent keeps
    /// the one already stored.
    account_id: ?[]const u8 = null,
    gateway_url: ?[]const u8 = null,
    models_url: ?[]const u8 = null,
    client_name: ?[]const u8 = null,
};

pub const RefreshControl = struct {
    pre_send_canceled: std.atomic.Value(bool) = .init(false),
    shutdown_canceled: std.atomic.Value(bool) = .init(false),
    phase: std.atomic.Value(u8) = .init(@intFromEnum(Phase.pre_send)),

    pub const Phase = enum(u8) {
        pre_send = 0,
        canceled_pre_send = 1,
        sent = 2,
    };

    pub fn isPreSendCanceled(self: *const RefreshControl) bool {
        return self.pre_send_canceled.load(.acquire) or self.shutdown_canceled.load(.acquire);
    }

    pub fn isShutdownCanceled(self: *const RefreshControl) bool {
        return self.shutdown_canceled.load(.acquire);
    }

    pub fn cancelPreSendIfUnsent(self: *RefreshControl) bool {
        if (self.phase.cmpxchgStrong(
            @intFromEnum(Phase.pre_send),
            @intFromEnum(Phase.canceled_pre_send),
            .acq_rel,
            .acquire,
        ) == null) {
            self.pre_send_canceled.store(true, .release);
            return true;
        }
        return false;
    }

    pub fn markRequestSending(self: *RefreshControl) bool {
        if (self.shutdown_canceled.load(.acquire) or self.pre_send_canceled.load(.acquire)) return false;
        return self.phase.cmpxchgStrong(
            @intFromEnum(Phase.pre_send),
            @intFromEnum(Phase.sent),
            .acq_rel,
            .acquire,
        ) == null;
    }

    pub fn hasSentRequest(self: *const RefreshControl) bool {
        return self.phase.load(.acquire) == @intFromEnum(Phase.sent);
    }

    pub fn triggerShutdown(self: *RefreshControl) void {
        self.shutdown_canceled.store(true, .release);
        self.pre_send_canceled.store(true, .release);
    }

    pub fn preSendCancelCheck(self: *const RefreshControl) CancelCheck {
        return .{ .ctx = @ptrCast(self), .isCanceledFn = preSendCanceledFn };
    }

    pub fn shutdownCancelCheck(self: *const RefreshControl) CancelCheck {
        return .{ .ctx = @ptrCast(self), .isCanceledFn = shutdownCanceledFn };
    }

    fn preSendCanceledFn(ctx: *const anyopaque) bool {
        const self: *const RefreshControl = @ptrCast(@alignCast(ctx));
        return self.isPreSendCanceled();
    }

    fn shutdownCanceledFn(ctx: *const anyopaque) bool {
        const self: *const RefreshControl = @ptrCast(@alignCast(ctx));
        return self.isShutdownCanceled();
    }
};

/// Caller-supplied token exchange. Returning an error must not leave partial
/// state: this module writes nothing until the exchange succeeds.
pub const ExchangeFn = *const fn (
    ctx: *anyopaque,
    provider_id: Slug,
    refresh_token: []const u8,
    arena: std.mem.Allocator,
) OAuthError!RefreshOutcome;

pub const ControlledExchangeFn = *const fn (
    ctx: *anyopaque,
    provider_id: Slug,
    refresh_token: []const u8,
    arena: std.mem.Allocator,
    control: *RefreshControl,
) OAuthError!RefreshOutcome;

pub const CloneCtxFn = *const fn (
    ctx: *anyopaque,
    allocator: std.mem.Allocator,
) OAuthError!*anyopaque;

pub const DestroyCtxFn = *const fn (
    ctx: *anyopaque,
    allocator: std.mem.Allocator,
) void;

pub const Exchange = struct {
    ctx: *anyopaque,
    run: ExchangeFn,
    run_controlled: ?ControlledExchangeFn = null,
    clone_ctx: ?CloneCtxFn = null,
    destroy_ctx: ?DestroyCtxFn = null,
};

pub const CancelCheck = struct {
    ctx: *const anyopaque,
    isCanceledFn: *const fn (ctx: *const anyopaque) bool,

    pub fn isCanceled(self: CancelCheck) bool {
        return self.isCanceledFn(self.ctx);
    }
};

/// One provider's OAuth state.
///
/// Borrowed by every thread that needs a token, so all mutation happens under
/// `mutex` and every waiter is woken through `settled`.
pub const Session = struct {
    allocator: std.mem.Allocator,
    provider_id: Slug,
    /// Where rotated tokens are persisted. Owned.
    path: []u8,
    /// The OAuth client that obtained this login (issue #33). Owned.
    ///
    /// It travels with the tokens because the refresh grant must present the
    /// same client the authorization grant was issued to; re-deriving it from
    /// configuration would break a login the moment that configuration moved,
    /// and a profile need not declare one at all. Written at login and at
    /// load, never during a refresh, so a borrow is stable for the exchange.
    client_id: ?[]u8 = null,

    mutex: sync.Mutex = .{},
    settled: sync.Condition = .{},
    tokens: ?TokenSet = null,
    refreshing: bool = false,
    /// Bumped on every successful refresh. A thread that waited compares
    /// generations to know a *different* thread's refresh already covered it.
    generation: u64 = 0,
    last_error: ?OAuthError = null,
    /// Refreshes actually performed. A single-flight test that cannot count
    /// exchanges cannot prove single flight.
    exchange_count: usize = 0,
    /// Callers that found a refresh already in flight and waited for it.
    ///
    /// Also for the test, and load-bearing there: with one exchange counted and
    /// zero waiters, the callers simply ran one after another and each found a
    /// fresh token — an outcome a *broken* implementation produces just as
    /// happily. Only a non-zero wait count proves the race actually happened.
    waited_count: usize = 0,
    superseded_access_tokens: [SUPERSEDED_ACCESS_TOKENS]AccessDigest = undefined,
    superseded_len: usize = 0,
    superseded_next: usize = 0,
    invalidated_refresh_tokens: [SUPERSEDED_ACCESS_TOKENS]AccessDigest = undefined,
    invalidated_refresh_len: usize = 0,
    invalidated_refresh_next: usize = 0,
    persist_dirty: bool = false,
    dirty_source_refresh_digest: ?AccessDigest = null,
    pending_persist_tokens: ?TokenSet = null,
    had_credentials: bool = false,
    logged_out_cleared: bool = false,
    bg_thread: ?std.Thread = null,
    bg_control: ?*RefreshControl = null,
    active_waiters: usize = 0,
    shutting_down: bool = false,
    shutdown_deadline_ns: i128 = 0,
    shutdown_grace_ms: u32 = DEFAULT_SHUTDOWN_GRACE_MS,

    pub const Standing = enum { foreign, live, expiring, superseded };

    pub const StatusSnapshot = struct {
        generation: u64,
        expires_at: ?i64,
    };

    pub fn statusSnapshot(self: *Session) StatusSnapshot {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{
            .generation = self.generation,
            .expires_at = if (self.tokens) |current| current.expires_at else null,
        };
    }

    pub fn init(
        allocator: std.mem.Allocator,
        provider_id: Slug,
        path: []const u8,
    ) OAuthError!Session {
        return .{
            .allocator = allocator,
            .provider_id = provider_id,
            .path = allocator.dupe(u8, path) catch return error.OutOfMemory,
        };
    }

    /// `METACODES_OAUTH_DIR/<provider>.json`, else
    /// `<state_root>/oauth/<provider>.json`; an empty root is `error.NoHome`.
    pub fn initHome(
        allocator: std.mem.Allocator,
        state_root: []const u8,
        provider_id: Slug,
    ) OAuthError!Session {
        const dir = if (try platform_paths.envOwned(allocator, "METACODES_OAUTH_DIR")) |override| override else blk: {
            if (state_root.len == 0) return error.NoHome;
            break :blk std.fs.path.join(allocator, &.{ state_root, "oauth" }) catch return error.OutOfMemory;
        };
        defer allocator.free(dir);

        const path = std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ dir, provider_id.slice() }) catch
            return error.OutOfMemory;
        defer allocator.free(path);
        return init(allocator, provider_id, path);
    }

    /// Delete this provider's stored login (`metacodes logout`, `/logout`,
    /// #499). True when there was one; a file already gone is not an error.
    /// The in-memory tokens of any open `Session` are untouched: a caller
    /// that holds one drops it too.
    pub fn removeStored(allocator: std.mem.Allocator, state_root: []const u8, provider_id: Slug) error{ OutOfMemory, RemoveFailed }!bool {
        var session = initHome(allocator, state_root, provider_id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        defer session.deinit();
        const path_z = try allocator.dupeZ(u8, session.path);
        defer allocator.free(path_z);
        if (!pfs.exists(path_z)) return false;
        const lock = session.lockStore() catch return error.RemoveFailed;
        defer pfs.close(lock);
        pfs.unlinkPath(path_z) catch |err| switch (err) {
            error.NotFound => return false,
            else => return error.RemoveFailed,
        };
        return true;
    }

    pub fn beginShutdown(self: *Session) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const grace_ms: i64 = @intCast(self.shutdown_grace_ms);
        if (!self.shutting_down or self.shutdown_deadline_ns == 0) {
            self.shutdown_deadline_ns = util_time.awakeNowNs() + @as(i128, grace_ms) * std.time.ns_per_ms;
        }
        self.shutting_down = true;
        if (self.refreshing) {
            if (self.bg_control) |ctrl| {
                if (ctrl.cancelPreSendIfUnsent()) {
                    ctrl.triggerShutdown();
                } else if (grace_ms <= 0) {
                    ctrl.triggerShutdown();
                }
            }
        }
        self.settled.broadcast();
    }

    pub fn drainBackground(self: *Session) void {
        self.mutex.lock();
        const grace_ms: i64 = @intCast(self.shutdown_grace_ms);
        if (!self.shutting_down or self.shutdown_deadline_ns == 0) {
            self.shutdown_deadline_ns = util_time.awakeNowNs() + @as(i128, grace_ms) * std.time.ns_per_ms;
        }
        self.shutting_down = true;
        if (self.refreshing) {
            const unsent_canceled = if (self.bg_control) |ctrl| ctrl.cancelPreSendIfUnsent() else false;
            if (unsent_canceled) {
                if (self.bg_control) |ctrl| ctrl.triggerShutdown();
            } else {
                const deadline_ns = self.shutdown_deadline_ns;
                while (self.refreshing) {
                    const remaining_ns = deadline_ns - util_time.awakeNowNs();
                    if (remaining_ns <= 0) break;
                    const wait_ns: u64 = @intCast(@min(remaining_ns, 50 * std.time.ns_per_ms));
                    _ = self.settled.timedWait(&self.mutex, wait_ns);
                }
                if (self.refreshing) {
                    if (self.bg_control) |ctrl| ctrl.triggerShutdown();
                }
            }
        }
        const thread = self.bg_thread;
        self.bg_thread = null;
        self.mutex.unlock();

        if (thread) |t| t.join();

        self.mutex.lock();
        self.shutting_down = false;
        self.shutdown_deadline_ns = 0;
        self.mutex.unlock();
    }

    pub fn deinit(self: *Session) void {
        self.drainBackground();
        if (self.pending_persist_tokens) |*pending| pending.deinit(self.allocator);
        if (self.tokens) |*set| set.deinit(self.allocator);
        if (self.client_id) |value| self.allocator.free(value);
        self.allocator.free(self.path);
        self.* = undefined;
    }

    /// Which OAuth client the refresh grant must present.
    ///
    /// The login's own record wins: the refresh grant has to present the same
    /// client the authorization grant was issued to, and configuration may
    /// well have moved since. `declared` is what the profile says, for a login
    /// persisted before the client was recorded. The provider id is the last
    /// resort — it is what this code sent before any of this existed, and it
    /// is wrong for every real provider, so it survives only to avoid changing
    /// the behavior of a login that predates the field.
    pub fn clientIdFor(self: *const Session, declared: ?[]const u8) []const u8 {
        if (self.client_id) |recorded| return recorded;
        return declared orelse self.provider_id.slice();
    }

    /// Record which OAuth client obtained this login, before importing it.
    /// Copies; passing null clears a previously recorded client.
    pub fn setClientId(self: *Session, client_id: ?[]const u8) OAuthError!void {
        const owned = if (client_id) |value|
            (self.allocator.dupe(u8, value) catch return error.OutOfMemory)
        else
            null;
        self.adoptClientId(owned);
    }

    /// Same, taking ownership. Infallible, which is what lets `load` install a
    /// parsed record without an allocation that could fail between parsing and
    /// adopting — and therefore leak the rest of what was parsed.
    pub fn adoptClientId(self: *Session, owned: ?[]u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.client_id) |old| self.allocator.free(old);
        self.client_id = owned;
    }

    /// Install tokens obtained by an initial login. Takes ownership.
    pub fn adopt(self: *Session, tokens: TokenSet) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.tokens) |*old| old.deinit(self.allocator);
        self.clearDirtyPersistLocked();
        self.tokens = tokens;
        self.had_credentials = true;
        self.logged_out_cleared = false;
        self.superseded_len = 0;
        self.superseded_next = 0;
        self.generation +%= 1;
    }

    fn clearDirtyPersistLocked(self: *Session) void {
        self.persist_dirty = false;
        self.dirty_source_refresh_digest = null;
        if (self.pending_persist_tokens) |*pending| pending.deinit(self.allocator);
        self.pending_persist_tokens = null;
    }

    fn continueWith(self: *Session, tokens: TokenSet) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.installSuccessorLocked(tokens);
        self.generation +%= 1;
    }

    fn installSuccessorLocked(self: *Session, tokens: TokenSet) void {
        if (self.tokens) |*old| {
            if (!std.mem.eql(u8, old.access_token, tokens.access_token)) self.supersedeLocked(old.access_token);
            old.deinit(self.allocator);
        }
        self.tokens = tokens;
        self.had_credentials = true;
        self.logged_out_cleared = false;
    }

    fn supersedeLocked(self: *Session, access_token: []const u8) void {
        self.superseded_access_tokens[self.superseded_next] = accessDigest(access_token);
        self.superseded_next = (self.superseded_next + 1) % SUPERSEDED_ACCESS_TOKENS;
        self.superseded_len = @min(self.superseded_len + 1, SUPERSEDED_ACCESS_TOKENS);
    }

    fn supersededLocked(self: *const Session, access_token: []const u8) bool {
        const digest = accessDigest(access_token);
        for (self.superseded_access_tokens[0..self.superseded_len]) |known| {
            if (std.crypto.timing_safe.eql(AccessDigest, known, digest)) return true;
        }
        return false;
    }

    fn recordInvalidatedRefreshLocked(self: *Session, refresh_token: []const u8) void {
        const digest = accessDigest(refresh_token);
        for (self.invalidated_refresh_tokens[0..self.invalidated_refresh_len]) |known| {
            if (std.crypto.timing_safe.eql(AccessDigest, known, digest)) return;
        }
        self.invalidated_refresh_tokens[self.invalidated_refresh_next] = digest;
        self.invalidated_refresh_next = (self.invalidated_refresh_next + 1) % SUPERSEDED_ACCESS_TOKENS;
        self.invalidated_refresh_len = @min(self.invalidated_refresh_len + 1, SUPERSEDED_ACCESS_TOKENS);
    }

    fn isRefreshInvalidatedLocked(self: *const Session, refresh_token: []const u8) bool {
        const digest = accessDigest(refresh_token);
        for (self.invalidated_refresh_tokens[0..self.invalidated_refresh_len]) |known| {
            if (std.crypto.timing_safe.eql(AccessDigest, known, digest)) return true;
        }
        return false;
    }

    fn isRefreshInvalidated(self: *Session, refresh_token: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.isRefreshInvalidatedLocked(refresh_token);
    }

    pub fn hasPendingPersist(self: *Session) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.persist_dirty;
    }

    pub fn wasLoggedOut(self: *Session) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.logged_out_cleared;
    }

    fn hasPendingGatewayPersist(self: *Session) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.pending_persist_tokens != null;
    }

    pub fn standing(self: *Session, now_seconds: i64, access_token: []const u8) Standing {
        self.mutex.lock();
        defer self.mutex.unlock();
        const current = self.tokens orelse return .foreign;
        if (std.mem.eql(u8, current.access_token, access_token)) {
            return if (current.isExpiredAt(now_seconds)) .expiring else .live;
        }
        return if (self.supersededLocked(access_token)) .superseded else .foreign;
    }

    /// Install a token response obtained by an initial login, and persist it.
    ///
    /// Persisting here rather than on first use matters: the login already
    /// consumed whatever one-shot grant produced these tokens, so a crash
    /// before saving would lose the login entirely.
    pub fn importOutcome(self: *Session, outcome: RefreshOutcome, now_seconds: i64) OAuthError!void {
        const refresh = outcome.refresh_token orelse return error.MalformedTokenResponse;
        var tokens = try own(self.allocator, outcome, refresh, now_seconds, null);
        errdefer tokens.deinit(self.allocator);
        const lock = try self.lockStore();
        defer pfs.close(lock);
        try self.persist(tokens);
        self.adopt(tokens);
    }

    /// Load persisted tokens. A missing file is "not logged in", not an error.
    pub fn load(self: *Session) OAuthError!bool {
        const text = readFile(self.allocator, self.path) catch |err| switch (err) {
            error.OpenFailed => if (pfs.lastErrnoIs(.NOENT)) return false else return error.PersistFailed,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.PersistFailed,
        };
        defer secureFree(self.allocator, text);
        if (text.len == 0) return false;
        const parsed = try parseStored(self.allocator, text);
        // Both halves are adopted, not copied: nothing between the parse and
        // the adoption can fail, so neither half can be stranded. A login
        // persisted before the client existed simply has none recorded, and
        // the caller falls back to what the profile declares.
        self.adoptClientId(parsed.client_id);
        self.adopt(parsed.tokens);
        return true;
    }

    pub fn reload(self: *Session) OAuthError!bool {
        const text_opt: ?[]u8 = readFile(self.allocator, self.path) catch |err| switch (err) {
            error.OpenFailed => if (pfs.lastErrnoIs(.NOENT)) null else return error.PersistFailed,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.PersistFailed,
        };
        const text = text_opt orelse {
            return self.forgetOrKeepActive();
        };
        defer secureFree(self.allocator, text);
        if (text.len == 0) {
            return error.PersistFailed;
        }
        const parsed = parseStored(self.allocator, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.PersistFailed,
        };
        var tokens = parsed.tokens;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.refreshing or self.persist_dirty) {
            if (parsed.client_id) |id| self.allocator.free(id);
            tokens.deinit(self.allocator);
            return true;
        }
        if (self.client_id) |old_id| self.allocator.free(old_id);
        self.client_id = parsed.client_id;
        self.clearDirtyPersistLocked();
        const continues = if (self.tokens) |current| std.mem.eql(u8, current.gateway_url orelse "", tokens.gateway_url orelse "") else false;
        if (continues) {
            self.installSuccessorLocked(tokens);
        } else {
            if (self.tokens) |*old| old.deinit(self.allocator);
            self.tokens = tokens;
            self.had_credentials = true;
            self.logged_out_cleared = false;
            self.superseded_len = 0;
            self.superseded_next = 0;
        }
        self.generation +%= 1;
        return true;
    }

    fn forgetOrKeepActive(self: *Session) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.refreshing or self.persist_dirty) return true;
        if (self.tokens != null or self.had_credentials) {
            self.logged_out_cleared = true;
        }
        if (self.tokens) |*old| old.deinit(self.allocator);
        self.tokens = null;
        self.superseded_len = 0;
        self.superseded_next = 0;
        return false;
    }

    /// A usable access token, refreshing first when it is at or past expiry.
    ///
    /// The returned slice is owned by the caller: handing out a borrow of state
    /// another thread may refresh underneath it is a use-after-free waiting for
    /// a slow request.
    pub fn accessToken(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
    ) OAuthError![]u8 {
        return self.accessTokenInternal(now_seconds, exchange, false, null, null);
    }

    pub fn accessTokenAbortable(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
        cancel: ?CancelCheck,
    ) OAuthError![]u8 {
        return self.accessTokenInternal(now_seconds, exchange, false, null, cancel);
    }

    /// Force one refresh even when the locally recorded expiry is still in the
    /// future. Gateway `token_expired` responses are authoritative and may
    /// arrive before a client clock notices expiry; this preserves the same
    /// single-flight and atomic rotation guarantees as accessToken().
    pub fn refreshNow(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
    ) OAuthError![]u8 {
        return self.accessTokenInternal(now_seconds, exchange, true, null, null);
    }

    /// Refresh only if the token that failed is still the live token. A
    /// concurrent request may already have rotated it; in that case return a
    /// copy of the newer token and avoid a second gateway exchange.
    pub fn refreshIfStale(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
        stale_access_token: []const u8,
    ) OAuthError![]u8 {
        return self.accessTokenInternal(now_seconds, exchange, true, stale_access_token, null);
    }

    pub fn refreshIfStaleAbortable(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
        stale_access_token: []const u8,
        cancel: ?CancelCheck,
    ) OAuthError![]u8 {
        return self.accessTokenInternal(now_seconds, exchange, true, stale_access_token, cancel);
    }

    pub fn replacementAccessToken(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
        current_access_token: []const u8,
    ) OAuthError!?[]u8 {
        return self.replacementAccessTokenAbortable(now_seconds, exchange, current_access_token, null);
    }

    pub fn replacementAccessTokenAbortable(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
        current_access_token: []const u8,
        cancel: ?CancelCheck,
    ) OAuthError!?[]u8 {
        if (cancel) |check| if (check.isCanceled()) return error.Aborted;
        if (self.hasPendingPersist()) {
            const had_pending_gateway = self.hasPendingGatewayPersist();
            self.flushDirtyPersist(cancel) catch |err| switch (err) {
                error.Aborted => return error.Aborted,
                error.NoTokens => return error.NoTokens,
                error.GatewayChanged => return error.GatewayChanged,
                else => {
                    if (had_pending_gateway or self.hasPendingGatewayPersist() or self.standingForReplacement(now_seconds, current_access_token) == .foreign) {
                        return if (err == error.OutOfMemory) error.OutOfMemory else error.PersistFailed;
                    }
                },
            };
        }
        const token = switch (self.standingForReplacement(now_seconds, current_access_token)) {
            .foreign, .live => return null,
            .expiring => try self.accessTokenInternal(now_seconds, exchange, false, current_access_token, cancel),
            .superseded => try self.accessTokenInternal(now_seconds, exchange, false, null, cancel),
        };
        if (std.mem.eql(u8, token, current_access_token)) {
            secureFree(self.allocator, token);
            return null;
        }
        return token;
    }

    fn standingForReplacement(self: *Session, now_seconds: i64, access_token: []const u8) Standing {
        self.mutex.lock();
        defer self.mutex.unlock();
        const current = self.tokens orelse return .foreign;
        if (std.mem.eql(u8, current.access_token, access_token)) {
            if (self.refreshing or current.isExpiredAt(now_seconds)) return .expiring;
            return .live;
        }
        return if (self.supersededLocked(access_token)) .superseded else .foreign;
    }

    pub fn refreshIssued(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
        stale_access_token: []const u8,
    ) OAuthError![]u8 {
        return self.refreshIssuedAbortable(now_seconds, exchange, stale_access_token, null);
    }

    pub fn refreshIssuedAbortable(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
        stale_access_token: []const u8,
        cancel: ?CancelCheck,
    ) OAuthError![]u8 {
        if (cancel) |check| if (check.isCanceled()) return error.Aborted;
        if (self.standing(now_seconds, stale_access_token) == .foreign) {
            if (self.hasPendingPersist()) {
                try self.flushDirtyPersist(cancel);
                if (self.standing(now_seconds, stale_access_token) == .foreign) return error.GatewayChanged;
            } else {
                return error.NoTokens;
            }
        }
        return self.refreshIfStaleAbortable(now_seconds, exchange, stale_access_token, cancel);
    }

    const BackgroundJob = struct {
        session: *Session,
        refresh_token: []u8,
        exchange_ctx: *anyopaque,
        run_fn: ExchangeFn,
        run_controlled_fn: ?ControlledExchangeFn,
        destroy_ctx_fn: ?DestroyCtxFn,
        now_seconds: i64,
        control: RefreshControl = .{},

        fn deinit(job: *BackgroundJob, allocator: std.mem.Allocator) void {
            secureFree(allocator, job.refresh_token);
            if (job.destroy_ctx_fn) |destroy| destroy(job.exchange_ctx, allocator);
            allocator.destroy(job);
        }
    };

    fn reapFinishedThreadLocked(self: *Session) void {
        if (self.refreshing) return;
        if (self.bg_thread) |t| {
            self.bg_thread = null;
            self.mutex.unlock();
            t.join();
            self.mutex.lock();
        }
    }

    fn waitInFlightLocked(self: *Session, cancel: ?CancelCheck) error{Aborted}!?OAuthError {
        self.active_waiters += 1;
        defer {
            self.active_waiters -= 1;
            if (self.active_waiters == 0 and self.refreshing) {
                if (self.bg_control) |ctrl| _ = ctrl.cancelPreSendIfUnsent();
            }
        }
        const wait_gen = self.generation;
        while (self.refreshing and self.generation == wait_gen) {
            if (cancel) |check| if (check.isCanceled()) return error.Aborted;
            if (self.shutting_down) {
                const remaining_ns = self.shutdown_deadline_ns - util_time.awakeNowNs();
                if (remaining_ns <= 0) {
                    if (self.bg_control) |ctrl| ctrl.triggerShutdown();
                    return error.Aborted;
                }
                const wait_ns: u64 = @intCast(@min(remaining_ns, 20 * std.time.ns_per_ms));
                _ = self.settled.timedWait(&self.mutex, wait_ns);
            } else if (cancel != null) {
                _ = self.settled.timedWait(&self.mutex, 20 * std.time.ns_per_ms);
            } else {
                self.settled.wait(&self.mutex);
            }
        }
        if (cancel) |check| if (check.isCanceled()) return error.Aborted;
        return self.last_error;
    }

    fn startBackgroundRefreshLocked(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
        clone_fn: CloneCtxFn,
    ) OAuthError!void {
        const current = self.tokens orelse return error.NoTokens;
        const job = self.allocator.create(BackgroundJob) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(job);
        const refresh_token = self.allocator.dupe(u8, current.refresh_token) catch return error.OutOfMemory;
        errdefer secureFree(self.allocator, refresh_token);
        const cloned_ctx = try clone_fn(exchange.ctx, self.allocator);
        errdefer if (exchange.destroy_ctx) |destroy| destroy(cloned_ctx, self.allocator);

        job.* = .{
            .session = self,
            .refresh_token = refresh_token,
            .exchange_ctx = cloned_ctx,
            .run_fn = exchange.run,
            .run_controlled_fn = exchange.run_controlled,
            .destroy_ctx_fn = exchange.destroy_ctx,
            .now_seconds = now_seconds,
        };

        self.refreshing = true;
        self.last_error = null;
        self.bg_control = &job.control;
        const thread = platform_thread.spawn(.io_worker, backgroundRefreshMain, .{job}) catch {
            self.bg_control = null;
            self.finishRefresh(error.RefreshFailed);
            return error.RefreshFailed;
        };
        self.bg_thread = thread;
    }

    fn backgroundRefreshMain(job: *BackgroundJob) void {
        const self = job.session;
        const result = self.runBackgroundExchange(job);

        self.mutex.lock();
        self.bg_control = null;
        if (result) |_| {
            self.finishRefresh(null);
        } else |err| {
            self.finishRefresh(err);
        }
        self.mutex.unlock();

        job.deinit(self.allocator);
    }

    fn accessTokenInternal(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
        force_refresh: bool,
        stale_access_token: ?[]const u8,
        cancel: ?CancelCheck,
    ) OAuthError![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        var must_refresh = force_refresh;
        var flushed_dirty_once = false;
        while (true) {
            if (cancel) |check| if (check.isCanceled()) return error.Aborted;
            if (!self.refreshing and self.bg_thread != null) {
                self.reapFinishedThreadLocked();
                continue;
            }
            if (!self.refreshing and self.persist_dirty and !flushed_dirty_once and !self.shutting_down) {
                flushed_dirty_once = true;
                self.mutex.unlock();
                const flush_err: ?OAuthError = blk: {
                    self.flushDirtyPersist(cancel) catch |err| break :blk err;
                    break :blk null;
                };
                self.mutex.lock();
                if (flush_err) |err| {
                    if (err == error.Aborted) return error.Aborted;
                    if (self.tokens == null) return err;
                }
                continue;
            }
            const current = self.tokens orelse return if (self.pending_persist_tokens != null) error.PersistFailed else error.NoTokens;
            if (stale_access_token) |stale| if (!std.mem.eql(u8, current.access_token, stale)) {
                return self.allocator.dupe(u8, current.access_token) catch error.OutOfMemory;
            };
            if (!self.refreshing and !must_refresh and !current.isExpiredAt(now_seconds)) {
                return self.allocator.dupe(u8, current.access_token) catch error.OutOfMemory;
            }
            if (self.refreshing) {
                self.waited_count += 1;
                const settled = try self.waitInFlightLocked(cancel);
                if (settled) |err| {
                    if (err == error.Aborted and !self.shutting_down) {
                        must_refresh = force_refresh;
                        continue;
                    }
                    if (!self.refreshing and self.bg_thread != null) self.reapFinishedThreadLocked();
                    return err;
                }
                if (!self.refreshing) {
                    if (self.bg_thread != null) self.reapFinishedThreadLocked();
                    const settled_tokens = self.tokens orelse return if (self.pending_persist_tokens != null) error.PersistFailed else error.NoTokens;
                    return self.allocator.dupe(u8, settled_tokens.access_token) catch error.OutOfMemory;
                }
                must_refresh = false;
                continue;
            }
            if (self.shutting_down) return error.Aborted;
            if (exchange.clone_ctx) |clone_fn| {
                try self.startBackgroundRefreshLocked(now_seconds, exchange, clone_fn);
                const settled = try self.waitInFlightLocked(cancel);
                if (settled) |err| {
                    if (err == error.Aborted and !self.shutting_down) {
                        must_refresh = force_refresh;
                        continue;
                    }
                    if (!self.refreshing and self.bg_thread != null) self.reapFinishedThreadLocked();
                    return err;
                }
                if (!self.refreshing) {
                    if (self.bg_thread != null) self.reapFinishedThreadLocked();
                    const settled_tokens = self.tokens orelse return if (self.pending_persist_tokens != null) error.PersistFailed else error.NoTokens;
                    return self.allocator.dupe(u8, settled_tokens.access_token) catch error.OutOfMemory;
                }
                must_refresh = false;
                continue;
            }
            break;
        }

        self.refreshing = true;
        self.last_error = null;
        const refresh_token = self.allocator.dupe(u8, self.tokens.?.refresh_token) catch {
            self.finishRefresh(error.OutOfMemory);
            return error.OutOfMemory;
        };
        defer secureFree(self.allocator, refresh_token);

        self.mutex.unlock();
        const result = self.runExchange(refresh_token, exchange, now_seconds, cancel);
        self.mutex.lock();

        if (result) |_| {
            self.finishRefresh(null);
            const current = self.tokens orelse return error.NoTokens;
            return self.allocator.dupe(u8, current.access_token) catch error.OutOfMemory;
        } else |err| {
            self.finishRefresh(err);
            return err;
        }
    }

    fn finishRefresh(self: *Session, err: ?OAuthError) void {
        self.refreshing = false;
        self.last_error = err;
        self.generation +%= 1;
        self.settled.broadcast();
    }

    fn flushDirtyPersist(self: *Session, cancel: ?CancelCheck) OAuthError!void {
        const lock = try self.lockStoreAbortable(cancel);
        defer pfs.close(lock);
        if (cancel) |check| if (check.isCanceled()) return error.Aborted;

        var disk_opt: ?TokenSet = null;
        defer if (disk_opt) |*tokens| tokens.deinit(self.allocator);
        var disk_client_id: ?[]u8 = null;
        defer if (disk_client_id) |id| self.allocator.free(id);

        const text_opt: ?[]u8 = readFile(self.allocator, self.path) catch |err| switch (err) {
            error.OpenFailed => if (pfs.lastErrnoIs(.NOENT)) null else return error.PersistFailed,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.PersistFailed,
        };
        if (text_opt) |text| {
            defer secureFree(self.allocator, text);
            if (text.len == 0) return error.PersistFailed;
            const record = parseStored(self.allocator, text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.PersistFailed,
            };
            disk_client_id = record.client_id;
            disk_opt = record.tokens;
        }

        var snap_opt: ?TokenSet = null;
        defer if (snap_opt) |*s| s.deinit(self.allocator);
        var snap_gen: u64 = 0;
        var writing_gateway_change = false;
        const Action = enum { done, write, logged_out, gateway_changed };
        const action: Action = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.persist_dirty or self.refreshing) break :blk .done;
            const is_pending_gateway = self.pending_persist_tokens != null;
            const target = self.pending_persist_tokens orelse (self.tokens orelse {
                self.clearDirtyPersistLocked();
                break :blk .done;
            });

            const disk = disk_opt orelse {
                self.clearDirtyPersistLocked();
                self.logged_out_cleared = true;
                if (self.tokens) |*old| old.deinit(self.allocator);
                self.tokens = null;
                self.superseded_len = 0;
                self.superseded_next = 0;
                self.generation +%= 1;
                break :blk .logged_out;
            };

            const disk_digest = accessDigest(disk.refresh_token);
            const target_digest = accessDigest(target.refresh_token);
            const same_refresh_as_target = std.crypto.timing_safe.eql(AccessDigest, disk_digest, target_digest);
            const same_refresh_as_source = if (self.dirty_source_refresh_digest) |src|
                std.crypto.timing_safe.eql(AccessDigest, disk_digest, src)
            else
                false;
            const same_gw_as_target = std.mem.eql(u8, target.gateway_url orelse "", disk.gateway_url orelse "");
            const target_already_on_disk = same_refresh_as_target and
                (!same_refresh_as_source or (std.mem.eql(u8, disk.access_token, target.access_token) and same_gw_as_target));

            if (target_already_on_disk) {
                self.clearDirtyPersistLocked();
                if (is_pending_gateway or !same_gw_as_target) {
                    if (self.tokens) |*old| old.deinit(self.allocator);
                    self.tokens = null;
                    self.superseded_len = 0;
                    self.superseded_next = 0;
                    self.generation +%= 1;
                    break :blk .gateway_changed;
                }
                if (disk_client_id) |id| {
                    if (self.client_id) |old_id| self.allocator.free(old_id);
                    self.client_id = id;
                    disk_client_id = null;
                }
                self.installSuccessorLocked(disk);
                disk_opt = null;
                self.generation +%= 1;
                break :blk .done;
            }

            if (same_refresh_as_source) {
                snap_opt = try cloneTokenSet(self.allocator, target);
                snap_gen = self.generation;
                writing_gateway_change = is_pending_gateway;
                break :blk .write;
            }

            self.clearDirtyPersistLocked();
            if (is_pending_gateway or !same_gw_as_target) {
                if (self.tokens) |*old| old.deinit(self.allocator);
                self.tokens = null;
                self.superseded_len = 0;
                self.superseded_next = 0;
                self.generation +%= 1;
                break :blk .gateway_changed;
            }
            if (disk_client_id) |id| {
                if (self.client_id) |old_id| self.allocator.free(old_id);
                self.client_id = id;
                disk_client_id = null;
            }
            self.installSuccessorLocked(disk);
            disk_opt = null;
            self.generation +%= 1;
            break :blk .done;
        };

        switch (action) {
            .done => return,
            .logged_out => return error.NoTokens,
            .gateway_changed => return error.GatewayChanged,
            .write => {},
        }

        const snap = snap_opt orelse return;
        try self.persist(snap);

        self.mutex.lock();
        if (self.generation == snap_gen) {
            self.clearDirtyPersistLocked();
        }
        self.mutex.unlock();

        if (writing_gateway_change) return error.GatewayChanged;
    }

    fn finishExchangeOutcome(
        self: *Session,
        previous_refresh: []const u8,
        previous_gateway: ?[]const u8,
        replacement: TokenSet,
    ) OAuthError!void {
        var owned_replacement: ?TokenSet = replacement;
        defer if (owned_replacement) |*r| r.deinit(self.allocator);

        const rotated_refresh = !std.mem.eql(u8, previous_refresh, replacement.refresh_token);
        const gateway_changed = if (previous_gateway) |gateway|
            !std.mem.eql(u8, gateway, replacement.gateway_url orelse "")
        else
            false;

        const persist_err: ?OAuthError = blk: {
            self.persist(replacement) catch |err| break :blk err;
            break :blk null;
        };

        if (persist_err == null) {
            if (gateway_changed) {
                self.mutex.lock();
                if (rotated_refresh) self.recordInvalidatedRefreshLocked(previous_refresh);
                self.clearDirtyPersistLocked();
                self.mutex.unlock();
                return self.detachGateway();
            }
            self.mutex.lock();
            defer self.mutex.unlock();
            if (rotated_refresh) self.recordInvalidatedRefreshLocked(previous_refresh);
            self.clearDirtyPersistLocked();
            self.exchange_count += 1;
            if (owned_replacement) |rep| {
                owned_replacement = null;
                self.installSuccessorLocked(rep);
            }
            return;
        }

        const err = persist_err orelse return error.PersistFailed;
        log.warn("oauth", "rotated token persisted in memory only ({s}); disk write will be retried without re-sending old refresh token", .{@errorName(err)});
        if (gateway_changed) {
            self.mutex.lock();
            if (rotated_refresh) self.recordInvalidatedRefreshLocked(previous_refresh);
            if (self.pending_persist_tokens) |*old_pending| old_pending.deinit(self.allocator);
            self.pending_persist_tokens = owned_replacement;
            owned_replacement = null;
            self.persist_dirty = true;
            self.dirty_source_refresh_digest = accessDigest(previous_refresh);
            self.had_credentials = true;
            self.exchange_count += 1;
            if (self.tokens) |*old| old.deinit(self.allocator);
            self.tokens = null;
            self.superseded_len = 0;
            self.superseded_next = 0;
            self.mutex.unlock();
            return err;
        }

        self.mutex.lock();
        defer self.mutex.unlock();
        if (rotated_refresh) self.recordInvalidatedRefreshLocked(previous_refresh);
        self.persist_dirty = true;
        self.dirty_source_refresh_digest = accessDigest(previous_refresh);
        if (self.pending_persist_tokens) |*old_pending| old_pending.deinit(self.allocator);
        self.pending_persist_tokens = null;
        self.exchange_count += 1;
        if (owned_replacement) |rep| {
            owned_replacement = null;
            self.installSuccessorLocked(rep);
        }
    }

    fn runBackgroundExchange(
        self: *Session,
        job: *BackgroundJob,
    ) OAuthError!void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const pre_send_cancel = job.control.preSendCancelCheck();
        const lock = try self.lockStoreAbortable(pre_send_cancel);
        defer pfs.close(lock);
        if (job.control.isPreSendCanceled()) return error.Aborted;
        var stored: ?TokenSet = null;
        defer if (stored) |*tokens| tokens.deinit(self.allocator);
        const text = readFile(self.allocator, self.path) catch return error.NoTokens;
        defer secureFree(self.allocator, text);
        const record = try parseStored(self.allocator, text);
        defer if (record.client_id) |id| self.allocator.free(id);
        const disk = record.tokens;
        stored = disk;

        const cached_snap = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            const cached = self.tokens orelse return error.NoTokens;
            const gw = arena.allocator().dupe(u8, cached.gateway_url orelse "") catch return error.OutOfMemory;
            const at = arena.allocator().dupe(u8, cached.access_token) catch return error.OutOfMemory;
            const rt = arena.allocator().dupe(u8, cached.refresh_token) catch return error.OutOfMemory;
            break :blk .{ .gateway_url = gw, .access_token = at, .refresh_token = rt, .dirty = self.persist_dirty };
        };
        if (!std.mem.eql(u8, cached_snap.gateway_url, disk.gateway_url orelse "")) return self.detachGateway();
        const disk_invalidated = self.isRefreshInvalidated(disk.refresh_token);
        if (!disk_invalidated and (!std.mem.eql(u8, disk.refresh_token, job.refresh_token) or !std.mem.eql(u8, disk.access_token, cached_snap.access_token)) and
            !disk.isExpiredAt(job.now_seconds))
        {
            self.mutex.lock();
            self.clearDirtyPersistLocked();
            self.installSuccessorLocked(disk);
            self.mutex.unlock();
            stored = null;
            return;
        }
        const refresh_to_send = if (cached_snap.dirty) cached_snap.refresh_token else disk.refresh_token;
        if (self.isRefreshInvalidated(refresh_to_send)) return error.PersistFailed;
        if (job.control.isPreSendCanceled()) return error.Aborted;
        const outcome = if (job.run_controlled_fn) |controlled|
            try controlled(job.exchange_ctx, self.provider_id, refresh_to_send, arena.allocator(), &job.control)
        else
            try job.run_fn(job.exchange_ctx, self.provider_id, refresh_to_send, arena.allocator());

        const replacement = try own(self.allocator, outcome, refresh_to_send, job.now_seconds, disk);
        try self.finishExchangeOutcome(refresh_to_send, disk.gateway_url, replacement);
    }

    fn runExchange(
        self: *Session,
        refresh_token: []const u8,
        exchange: Exchange,
        now_seconds: i64,
        cancel: ?CancelCheck,
    ) OAuthError!void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const lock = try self.lockStoreAbortable(cancel);
        defer pfs.close(lock);
        if (cancel) |check| if (check.isCanceled()) return error.Aborted;
        var stored: ?TokenSet = null;
        defer if (stored) |*tokens| tokens.deinit(self.allocator);
        const text = readFile(self.allocator, self.path) catch return error.NoTokens;
        defer secureFree(self.allocator, text);
        const record = try parseStored(self.allocator, text);
        defer if (record.client_id) |id| self.allocator.free(id);
        const disk = record.tokens;
        stored = disk;
        const cached_snap = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            const cached = self.tokens orelse return error.NoTokens;
            const gw = arena.allocator().dupe(u8, cached.gateway_url orelse "") catch return error.OutOfMemory;
            const at = arena.allocator().dupe(u8, cached.access_token) catch return error.OutOfMemory;
            const rt = arena.allocator().dupe(u8, cached.refresh_token) catch return error.OutOfMemory;
            break :blk .{ .gateway_url = gw, .access_token = at, .refresh_token = rt, .dirty = self.persist_dirty };
        };
        if (!std.mem.eql(u8, cached_snap.gateway_url, disk.gateway_url orelse "")) return self.detachGateway();
        const disk_invalidated = self.isRefreshInvalidated(disk.refresh_token);
        if (!disk_invalidated and (!std.mem.eql(u8, disk.refresh_token, refresh_token) or !std.mem.eql(u8, disk.access_token, cached_snap.access_token)) and
            !disk.isExpiredAt(now_seconds))
        {
            self.mutex.lock();
            self.clearDirtyPersistLocked();
            self.installSuccessorLocked(disk);
            self.mutex.unlock();
            stored = null;
            return;
        }
        const refresh_to_send = if (cached_snap.dirty) cached_snap.refresh_token else disk.refresh_token;
        if (self.isRefreshInvalidated(refresh_to_send)) return error.PersistFailed;
        if (cancel) |check| if (check.isCanceled()) return error.Aborted;
        const outcome = try exchange.run(exchange.ctx, self.provider_id, refresh_to_send, arena.allocator());

        const replacement = try own(self.allocator, outcome, refresh_to_send, now_seconds, disk);
        try self.finishExchangeOutcome(refresh_to_send, disk.gateway_url, replacement);
    }

    fn detachGateway(self: *Session) error{GatewayChanged} {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.tokens) |*old| old.deinit(self.allocator);
        self.tokens = null;
        self.superseded_len = 0;
        self.superseded_next = 0;
        return error.GatewayChanged;
    }

    fn persist(self: *Session, tokens: TokenSet) OAuthError!void {
        const client_id_copy: ?[]u8 = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            const cid = self.client_id orelse break :blk null;
            break :blk self.allocator.dupe(u8, cid) catch return error.OutOfMemory;
        };
        defer if (client_id_copy) |cid| self.allocator.free(cid);
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(self.allocator);
        renderStored(self.allocator, &buffer, tokens, client_id_copy) catch return error.OutOfMemory;
        util_fs.writeAtomicPrivate(self.allocator, self.path, buffer.items) catch return error.PersistFailed;
    }

    fn lockStore(self: *const Session) OAuthError!pfs.Fd {
        return lockStoreFile(self.allocator, self.path);
    }

    fn lockStoreAbortable(self: *const Session, cancel: ?CancelCheck) OAuthError!pfs.Fd {
        return lockStoreFileAbortable(self.allocator, self.path, cancel);
    }
};

fn storeLockName(allocator: std.mem.Allocator, store_name: []const u8) error{OutOfMemory}![]u8 {
    if (std.mem.eql(u8, store_name, "metask.json")) return allocator.dupe(u8, "bench-oauth.lock");
    const stem = if (std.mem.endsWith(u8, store_name, ".json")) store_name[0 .. store_name.len - ".json".len] else store_name;
    return std.fmt.allocPrint(allocator, "{s}.lock", .{stem});
}

fn lockStoreFile(allocator: std.mem.Allocator, path: []const u8) OAuthError!pfs.Fd {
    ensureParent(allocator, path) catch return error.PersistFailed;
    const parent = std.fs.path.dirname(path) orelse ".";
    const lock_name = try storeLockName(allocator, std.fs.path.basename(path));
    defer allocator.free(lock_name);
    const lock_path = try std.fs.path.joinZ(allocator, &.{ parent, lock_name });
    defer allocator.free(lock_path);
    const fd = pfs.open(lock_path, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
    if (fd < 0) return error.PersistFailed;
    errdefer pfs.close(fd);
    pfs.lockFirstByte(fd) catch return error.PersistFailed;
    return fd;
}

fn lockStoreFileAbortable(allocator: std.mem.Allocator, path: []const u8, cancel: ?CancelCheck) OAuthError!pfs.Fd {
    const check = cancel orelse return lockStoreFile(allocator, path);
    if (check.isCanceled()) return error.Aborted;
    ensureParent(allocator, path) catch return error.PersistFailed;
    const parent = std.fs.path.dirname(path) orelse ".";
    const lock_name = try storeLockName(allocator, std.fs.path.basename(path));
    defer allocator.free(lock_name);
    const lock_path = try std.fs.path.joinZ(allocator, &.{ parent, lock_name });
    defer allocator.free(lock_path);
    const fd = pfs.open(lock_path, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
    if (fd < 0) return error.PersistFailed;
    errdefer pfs.close(fd);
    while (true) {
        if (check.isCanceled()) return error.Aborted;
        const acquired = pfs.tryLockFirstByte(fd) catch return error.PersistFailed;
        if (acquired) return fd;
        sync.sleepMs(20);
    }
}

/// The exact durable bytes before a login replacement, including whether the
/// file existed. Used to roll a failed multi-step sign-in back without
/// reconstructing tokens or changing their recorded expiry.
pub const StoredSnapshot = struct {
    allocator: std.mem.Allocator,
    path: []u8,
    contents: ?[]u8,

    pub fn capture(allocator: std.mem.Allocator, state_root: []const u8, provider_id: Slug) !StoredSnapshot {
        var session = try Session.initHome(allocator, state_root, provider_id);
        defer session.deinit();
        const path = try allocator.dupe(u8, session.path);
        errdefer allocator.free(path);
        const contents = readFile(allocator, path) catch |err| switch (err) {
            // Classify immediately after the failed open, before another
            // platform call can replace errno. `readFile`'s error contract
            // stays unchanged for the API-key store and other callers.
            error.OpenFailed => if (pfs.lastErrnoIs(.NOENT)) null else return err,
            else => return err,
        };
        return .{ .allocator = allocator, .path = path, .contents = contents };
    }

    pub fn deinit(self: *StoredSnapshot) void {
        if (self.contents) |bytes| secureFree(self.allocator, bytes);
        self.allocator.free(self.path);
        self.* = undefined;
    }

    pub fn restore(self: *const StoredSnapshot) !void {
        const lock = try lockStoreFile(self.allocator, self.path);
        defer pfs.close(lock);
        if (self.contents) |bytes| {
            try ensureParent(self.allocator, self.path);
            try util_fs.writeAtomicPrivate(self.allocator, self.path, bytes);
            return;
        }
        const path_z = try self.allocator.dupeZ(u8, self.path);
        defer self.allocator.free(path_z);
        pfs.unlinkPath(path_z) catch |err| switch (err) {
            error.NotFound => {},
            else => return err,
        };
    }
};

fn cloneTokenSet(allocator: std.mem.Allocator, src: TokenSet) OAuthError!TokenSet {
    const access = allocator.dupe(u8, src.access_token) catch return error.OutOfMemory;
    errdefer secureFree(allocator, access);
    const refresh = allocator.dupe(u8, src.refresh_token) catch return error.OutOfMemory;
    errdefer secureFree(allocator, refresh);
    const token_type = allocator.dupe(u8, src.token_type) catch return error.OutOfMemory;
    errdefer allocator.free(token_type);
    const scope = try ownOptional(allocator, src.scope);
    errdefer if (scope) |v| allocator.free(v);
    const account_id = try ownOptional(allocator, src.account_id);
    errdefer if (account_id) |v| allocator.free(v);
    const gateway_url = try ownOptional(allocator, src.gateway_url);
    errdefer if (gateway_url) |v| allocator.free(v);
    const models_url = try ownOptional(allocator, src.models_url);
    errdefer if (models_url) |v| allocator.free(v);
    const client_name = try ownOptional(allocator, src.client_name);
    errdefer if (client_name) |v| allocator.free(v);
    return .{
        .access_token = access,
        .refresh_token = refresh,
        .expires_at = src.expires_at,
        .token_type = token_type,
        .scope = scope,
        .account_id = account_id,
        .gateway_url = gateway_url,
        .models_url = models_url,
        .client_name = client_name,
    };
}

fn own(
    allocator: std.mem.Allocator,
    outcome: RefreshOutcome,
    previous_refresh: []const u8,
    now_seconds: i64,
    previous: ?TokenSet,
) OAuthError!TokenSet {
    if (outcome.access_token.len == 0) return error.MalformedTokenResponse;
    if (outcome.expires_in_seconds <= 0) return error.MalformedTokenResponse;

    const access = allocator.dupe(u8, outcome.access_token) catch return error.OutOfMemory;
    errdefer secureFree(allocator, access);
    // An absent rotated token means the provider kept the existing one; an
    // empty *present* one is malformed, and treating it as "keep" would hide a
    // broken provider until the next expiry.
    if (outcome.refresh_token) |value| {
        if (value.len == 0) return error.MalformedTokenResponse;
    }
    const refresh = allocator.dupe(u8, outcome.refresh_token orelse previous_refresh) catch
        return error.OutOfMemory;
    errdefer secureFree(allocator, refresh);
    const token_type = allocator.dupe(u8, outcome.token_type) catch return error.OutOfMemory;
    errdefer allocator.free(token_type);
    const scope = if (outcome.scope) |value|
        (allocator.dupe(u8, value) catch return error.OutOfMemory)
    else
        null;
    errdefer if (scope) |value| allocator.free(value);

    const account_id = try ownOptional(allocator, outcome.account_id orelse if (previous) |p| p.account_id else null);
    errdefer if (account_id) |value| allocator.free(value);
    const gateway_url = try ownOptional(allocator, outcome.gateway_url orelse if (previous) |p| p.gateway_url else null);
    errdefer if (gateway_url) |value| allocator.free(value);
    const previous_models = if (previous) |p| blk: {
        if (!std.mem.eql(u8, p.gateway_url orelse "", gateway_url orelse "")) break :blk null;
        break :blk p.models_url;
    } else null;
    const models_url = try ownOptional(allocator, outcome.models_url orelse previous_models);
    errdefer if (models_url) |value| allocator.free(value);
    const client_name = try ownOptional(allocator, outcome.client_name orelse if (previous) |p| p.client_name else null);
    errdefer if (client_name) |value| allocator.free(value);

    return .{
        .access_token = access,
        .refresh_token = refresh,
        .expires_at = now_seconds + outcome.expires_in_seconds,
        .token_type = token_type,
        .scope = scope,
        .account_id = account_id,
        .gateway_url = gateway_url,
        .models_url = models_url,
        .client_name = client_name,
    };
}

fn ownOptional(allocator: std.mem.Allocator, value: ?[]const u8) OAuthError!?[]u8 {
    return if (value) |text| blk: {
        if (text.len == 0) break :blk null;
        break :blk allocator.dupe(u8, text) catch return error.OutOfMemory;
    } else null;
}

// ── wire parsing ─────────────────────────────────────────────────────────────

/// Parse a standard OAuth token response. Shared by the initial exchange and
/// the refresh, because RFC 6749 makes them the same shape.
///
/// The account is the ChatGPT workspace an OpenAI grant names: in the
/// OpenID `id_token`, else in the access token (`chatgpt_claims.zig`). Every
/// other provider's tokens name none, and the field stays null. The ID token
/// itself is not kept: it carries the user's email and name, and nothing
/// here needs them.
pub fn parseTokenResponse(arena: std.mem.Allocator, body: []const u8) OAuthError!RefreshOutcome {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
        return error.MalformedTokenResponse;
    if (root != .object) return error.MalformedTokenResponse;

    const access = stringOf(root.object.get("access_token")) orelse return error.MalformedTokenResponse;
    const expires = switch (root.object.get("expires_in") orelse return error.MalformedTokenResponse) {
        .integer => |value| value,
        .float => |value| @as(i64, @intFromFloat(value)),
        else => return error.MalformedTokenResponse,
    };
    return .{
        .access_token = access,
        .refresh_token = stringOf(root.object.get("refresh_token")),
        .expires_in_seconds = expires,
        .token_type = stringOf(root.object.get("token_type")) orelse "Bearer",
        .scope = stringOf(root.object.get("scope")),
        .account_id = chatgpt_claims.firstAccountId(arena, &.{ stringOf(root.object.get("id_token")), access }),
        .gateway_url = stringOf(root.object.get("gateway_url")),
        .models_url = stringOf(root.object.get("models_url")),
        .client_name = stringOf(root.object.get("client_name")),
    };
}

/// Classify a token-endpoint failure. `invalid_grant` means the refresh token
/// is dead: retrying is pointless and the user must log in again, so it is
/// deliberately not reported as a transport error a retry loop would chew on.
pub fn classifyTokenError(status: u16, body: []const u8) OAuthError {
    if (status == 400 or status == 401) {
        if (std.mem.indexOf(u8, body, "invalid_grant") != null) return error.RefreshRejected;
        if (std.mem.indexOf(u8, body, "invalid_client") != null) return error.RefreshRejected;
        return error.RefreshRejected;
    }
    return error.RefreshFailed;
}

// ── persistence ──────────────────────────────────────────────────────────────

fn renderStored(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    tokens: TokenSet,
    client_id: ?[]const u8,
) !void {
    try out.appendSlice(allocator, "{\"schema_version\":1,\"access_token\":");
    try writeJsonString(allocator, out, tokens.access_token);
    try out.appendSlice(allocator, ",\"refresh_token\":");
    try writeJsonString(allocator, out, tokens.refresh_token);
    try out.appendSlice(allocator, ",\"token_type\":");
    try writeJsonString(allocator, out, tokens.token_type);
    const expires = try std.fmt.allocPrint(allocator, ",\"expires_at\":{d}", .{tokens.expires_at});
    defer allocator.free(expires);
    try out.appendSlice(allocator, expires);
    if (tokens.scope) |value| {
        try out.appendSlice(allocator, ",\"scope\":");
        try writeJsonString(allocator, out, value);
    }
    if (tokens.account_id) |value| {
        try out.appendSlice(allocator, ",\"account_id\":");
        try writeJsonString(allocator, out, value);
    }
    if (client_id) |value| {
        try out.appendSlice(allocator, ",\"client_id\":");
        try writeJsonString(allocator, out, value);
    }
    if (tokens.gateway_url) |value| {
        try out.appendSlice(allocator, ",\"gateway_url\":");
        try writeJsonString(allocator, out, value);
    }
    if (tokens.models_url) |value| {
        try out.appendSlice(allocator, ",\"models_url\":");
        try writeJsonString(allocator, out, value);
    }
    if (tokens.client_name) |value| {
        try out.appendSlice(allocator, ",\"client_name\":");
        try writeJsonString(allocator, out, value);
    }
    try out.append(allocator, '}');
}

/// What one persisted login file holds. The client id is owned separately from
/// the token set because it is configuration, not a secret.
pub const StoredLogin = struct {
    tokens: TokenSet,
    client_id: ?[]u8,
};

/// A persisted login file's bytes (what `load` reads, or a `StoredSnapshot`
/// holds), owned by `allocator`.
pub fn parseStored(allocator: std.mem.Allocator, text: []const u8) OAuthError!StoredLogin {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{}) catch
        return error.MalformedTokenResponse;
    if (root != .object) return error.MalformedTokenResponse;

    const access = stringOf(root.object.get("access_token")) orelse return error.MalformedTokenResponse;
    const refresh = stringOf(root.object.get("refresh_token")) orelse return error.MalformedTokenResponse;
    const expires = switch (root.object.get("expires_at") orelse return error.MalformedTokenResponse) {
        .integer => |value| value,
        else => return error.MalformedTokenResponse,
    };
    const token_type = stringOf(root.object.get("token_type")) orelse "Bearer";

    const access_owned = allocator.dupe(u8, access) catch return error.OutOfMemory;
    errdefer secureFree(allocator, access_owned);
    const refresh_owned = allocator.dupe(u8, refresh) catch return error.OutOfMemory;
    errdefer secureFree(allocator, refresh_owned);
    const type_owned = allocator.dupe(u8, token_type) catch return error.OutOfMemory;
    errdefer allocator.free(type_owned);
    const client_owned = if (stringOf(root.object.get("client_id"))) |value|
        (allocator.dupe(u8, value) catch return error.OutOfMemory)
    else
        null;
    errdefer if (client_owned) |value| allocator.free(value);
    const account_owned = try ownOptional(allocator, stringOf(root.object.get("account_id")));
    errdefer if (account_owned) |value| allocator.free(value);
    const gateway_owned = try ownOptional(allocator, stringOf(root.object.get("gateway_url")));
    errdefer if (gateway_owned) |value| allocator.free(value);
    const models_owned = try ownOptional(allocator, stringOf(root.object.get("models_url")));
    errdefer if (models_owned) |value| allocator.free(value);
    const client_name_owned = try ownOptional(allocator, stringOf(root.object.get("client_name")));
    errdefer if (client_name_owned) |value| allocator.free(value);
    return .{
        .tokens = .{
            .access_token = access_owned,
            .refresh_token = refresh_owned,
            .expires_at = expires,
            .token_type = type_owned,
            .account_id = account_owned,
            .gateway_url = gateway_owned,
            .models_url = models_owned,
            .client_name = client_name_owned,
        },
        .client_id = client_owned,
    };
}

pub const writeAtomicPrivate = util_fs.writeAtomicPrivate;

fn ensureParent(allocator: std.mem.Allocator, path: []const u8) !void {
    _ = allocator;
    const dir = std.fs.path.dirname(path) orelse return;
    // Every level, not just the last: on a fresh installation neither
    // `~/.metacodes` nor `~/.metacodes/oauth` exists, and a single `mkdir` of
    // the leaf fails with ENOENT — so the very first `login --provider` could
    // not store its token.
    try @import("metacodes-base").util.fs.mkdirParents(dir);
}

pub fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const fd = util_fs.openPrivateRead(path_z);
    if (fd < 0) return error.OpenFailed;
    defer pfs.close(fd);
    const info = try pfs.fileInfo(fd);
    if (info.size > 256 * 1024) return error.FileTooLarge;
    const buffer = try allocator.alloc(u8, @intCast(info.size));
    errdefer secureFree(allocator, buffer);
    var filled: usize = 0;
    while (filled < buffer.len) {
        const n = try pfs.readZ(fd, buffer[filled..]);
        if (n == 0) break;
        filled += n;
    }
    // A file that shrank since `fileInfo`: hand back an allocation of the
    // returned length, so the caller's free matches it.
    if (filled == buffer.len) return buffer;
    const exact = try allocator.dupe(u8, buffer[0..filled]);
    secureFree(allocator, buffer);
    return exact;
}

fn writeJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    try json_util.serializeString(text, out, allocator);
}

fn stringOf(value: ?std.json.Value) ?[]const u8 {
    const found = value orelse return null;
    return switch (found) {
        .string => |text| text,
        else => null,
    };
}

pub fn secureFree(allocator: std.mem.Allocator, bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    allocator.free(bytes);
}

/// Credential kinds this lifecycle serves.
pub fn servesKind(kind: profile_mod.CredentialKind) bool {
    return switch (kind) {
        .metask_oauth, .openai_oauth, .openai_codex_oauth => true,
        else => false,
    };
}

// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

const FakeExchange = struct {
    calls: usize = 0,
    mutex: sync.Mutex = .{},
    /// Hold the exchange until this many callers wait on the session's
    /// in-flight refresh, so a test's racers are one cohort however late the
    /// runner schedules a thread. A fixed delay is not: on a loaded CI runner
    /// the fourth racer started after the rejected exchange had settled, and
    /// its own, later refresh made a second call. Bounded at ten seconds, so a
    /// broken single flight fails its assertions instead of hanging.
    hold_until_waiters: ?struct { session: *Session, count: usize } = null,
    rotate: bool = true,
    gateway_url: ?[]const u8 = null,
    fail: ?OAuthError = null,
    last_presented: [128]u8 = undefined,
    last_presented_len: usize = 0,

    fn run(
        ctx: *anyopaque,
        _: Slug,
        refresh_token: []const u8,
        arena: std.mem.Allocator,
    ) OAuthError!RefreshOutcome {
        const self: *FakeExchange = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        self.calls += 1;
        const call = self.calls;
        const len = @min(refresh_token.len, self.last_presented.len);
        @memcpy(self.last_presented[0..len], refresh_token[0..len]);
        self.last_presented_len = len;
        const hold = self.hold_until_waiters;
        const failure = self.fail;
        const rotate = self.rotate;
        self.mutex.unlock();

        // The exchange runs with the session lock released, so the waiters'
        // count can be read under it.
        if (hold) |cohort| {
            var waited_ms: u64 = 0;
            while (waited_ms < 10_000) : (waited_ms += 1) {
                cohort.session.mutex.lock();
                const waiting = cohort.session.waited_count;
                cohort.session.mutex.unlock();
                if (waiting >= cohort.count) break;
                sync.sleepMs(1);
            }
        }
        if (failure) |err| return err;

        return .{
            .access_token = std.fmt.allocPrint(arena, "access-{d}", .{call}) catch return error.OutOfMemory,
            .refresh_token = if (rotate)
                (std.fmt.allocPrint(arena, "refresh-{d}", .{call}) catch return error.OutOfMemory)
            else
                null,
            .expires_in_seconds = 3600,
            .gateway_url = self.gateway_url,
        };
    }

    fn exchange(self: *FakeExchange) Exchange {
        return .{ .ctx = @ptrCast(self), .run = FakeExchange.run };
    }

    fn presented(self: *FakeExchange) []const u8 {
        return self.last_presented[0..self.last_presented_len];
    }
};

fn tempSession(a: std.mem.Allocator, name: []const u8) !Session {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "{s}/cc-zig-oauth-{s}-{d}.json", .{
        util_fs.testing.tmpRoot(&root_buf),
        name,
        @import("platform").process.currentPid(),
    });
    var cleanup: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "", ".tmp" }) |suffix| {
        const target = std.fmt.bufPrintZ(&cleanup, "{s}{s}", .{ path, suffix }) catch continue;
        pfs.unlinkPath(target) catch {};
    }
    return Session.init(a, Slug.lit("openai"), path);
}

fn removePath(path: []const u8) void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "", ".tmp" }) |suffix| {
        const target = std.fmt.bufPrintZ(&buffer, "{s}{s}", .{ path, suffix }) catch continue;
        pfs.unlinkPath(target) catch {};
    }
    const lock_name = storeLockName(testing.allocator, std.fs.path.basename(path)) catch return;
    defer testing.allocator.free(lock_name);
    const lock_path = std.fs.path.joinZ(testing.allocator, &.{ std.fs.path.dirname(path) orelse ".", lock_name }) catch return;
    defer testing.allocator.free(lock_path);
    pfs.unlinkPath(lock_path) catch {};
}

fn removeSession(session: *const Session) void {
    removePath(session.path);
}

fn seed(a: std.mem.Allocator, session: *Session, expires_at: i64) !void {
    const tokens: TokenSet = .{
        .access_token = try a.dupe(u8, "access-0"),
        .refresh_token = try a.dupe(u8, "refresh-0"),
        .expires_at = expires_at,
        .token_type = try a.dupe(u8, "Bearer"),
    };
    try session.persist(tokens);
    session.adopt(tokens);
}

test "a live access token is returned without touching the network" {
    const a = testing.allocator;
    var session = try tempSession(a, "live");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 10_000);

    var fake = FakeExchange{};
    const token = try session.accessToken(1_000, fake.exchange());
    defer a.free(token);
    try testing.expectEqualStrings("access-0", token);
    try testing.expectEqual(@as(usize, 0), fake.calls);
}

test "an expiring token refreshes before it expires, not after" {
    const a = testing.allocator;
    var session = try tempSession(a, "margin");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 1_000);

    var fake = FakeExchange{};
    // Still inside the margin: a token that expires mid-flight fails the
    // request it was attached to, so the margin has to trigger early.
    const token = try session.accessToken(1_000 - REFRESH_MARGIN_SECONDS, fake.exchange());
    defer a.free(token);
    try testing.expectEqualStrings("access-1", token);
    try testing.expectEqual(@as(usize, 1), fake.calls);
}

test "a request's live and fresh token has no replacement and costs no exchange" {
    const a = testing.allocator;
    var session = try tempSession(a, "replacement-fresh");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 1_000 + REFRESH_MARGIN_SECONDS + 1);

    var fake = FakeExchange{};
    try testing.expectEqual(@as(?[]u8, null), try session.replacementAccessToken(1_000, fake.exchange(), "access-0"));
    try testing.expectEqual(@as(usize, 0), fake.calls);
}

test "a request's token inside the refresh margin is replaced by a refreshed one" {
    const a = testing.allocator;
    var session = try tempSession(a, "replacement-margin");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 1_000 + REFRESH_MARGIN_SECONDS);

    var fake = FakeExchange{};
    const replacement = (try session.replacementAccessToken(1_000, fake.exchange(), "access-0")) orelse return error.NotReplaced;
    defer a.free(replacement);
    try testing.expectEqualStrings("access-1", replacement);
    try testing.expectEqual(@as(usize, 1), fake.calls);
    try testing.expectEqual(@as(?[]u8, null), try session.replacementAccessToken(1_000, fake.exchange(), "access-1"));
    try testing.expectEqual(@as(usize, 1), fake.calls);
}

test "a credential the session never held is never replaced, however close the session's own token is to expiry" {
    const a = testing.allocator;
    var session = try tempSession(a, "replacement-foreign");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 0);

    var fake = FakeExchange{};
    try testing.expectEqual(@as(?[]u8, null), try session.replacementAccessToken(1_000, fake.exchange(), "an-api-key"));
    try testing.expectEqual(@as(?[]u8, null), try session.replacementAccessToken(1_000, fake.exchange(), ""));
    try testing.expectEqual(@as(usize, 0), fake.calls);

    const renewed = (try session.replacementAccessToken(1_000, fake.exchange(), "access-0")) orelse return error.NotReplaced;
    defer a.free(renewed);
    try testing.expectEqualStrings("access-1", renewed);
    try testing.expectEqual(@as(?[]u8, null), try session.replacementAccessToken(1_000, fake.exchange(), "an-api-key"));
    try testing.expectError(error.NoTokens, session.refreshIssued(1_000, fake.exchange(), "an-api-key"));
    try testing.expectEqual(@as(usize, 1), fake.calls);
}

test "a token the session superseded is replaced by the one it holds, refreshed first only when that one is expiring" {
    const a = testing.allocator;
    var session = try tempSession(a, "replacement-superseded");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 1_000);

    var fake = FakeExchange{};
    const first = (try session.replacementAccessToken(1_000, fake.exchange(), "access-0")) orelse return error.NotReplaced;
    defer a.free(first);
    try testing.expectEqualStrings("access-1", first);
    try testing.expectEqual(Session.Standing.superseded, session.standing(1_000, "access-0"));

    const caught_up = (try session.replacementAccessToken(1_000, fake.exchange(), "access-0")) orelse return error.NotReplaced;
    defer a.free(caught_up);
    try testing.expectEqualStrings("access-1", caught_up);
    try testing.expectEqual(@as(usize, 1), fake.calls);

    const later = 1_000 + 3_600;
    const refreshed = (try session.replacementAccessToken(later, fake.exchange(), "access-0")) orelse return error.NotReplaced;
    defer a.free(refreshed);
    try testing.expectEqualStrings("access-2", refreshed);
    try testing.expectEqual(@as(usize, 2), fake.calls);
}

test "a 401 refresh for a superseded token returns the held one, for the held one refreshes, and for anything else refuses" {
    const a = testing.allocator;
    var session = try tempSession(a, "refresh-issued");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 10_000);

    var fake = FakeExchange{};
    const forced = try session.refreshIssued(1_000, fake.exchange(), "access-0");
    defer a.free(forced);
    try testing.expectEqualStrings("access-1", forced);
    try testing.expectEqual(@as(usize, 1), fake.calls);

    const current = try session.refreshIssued(1_000, fake.exchange(), "access-0");
    defer a.free(current);
    try testing.expectEqualStrings("access-1", current);
    try testing.expectEqual(@as(usize, 1), fake.calls);

    try testing.expectError(error.NoTokens, session.refreshIssued(1_000, fake.exchange(), "access-9"));
    try testing.expectEqual(@as(usize, 1), fake.calls);
}

test "a new login starts a new lineage: the previous login's tokens are no longer replaced" {
    const a = testing.allocator;
    var session = try tempSession(a, "replacement-new-login");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 1_000);

    var fake = FakeExchange{};
    const renewed = (try session.replacementAccessToken(1_000, fake.exchange(), "access-0")) orelse return error.NotReplaced;
    defer a.free(renewed);
    try testing.expectEqual(Session.Standing.superseded, session.standing(1_000, "access-0"));

    session.adopt(.{
        .access_token = try a.dupe(u8, "other-account-access"),
        .refresh_token = try a.dupe(u8, "other-account-refresh"),
        .expires_at = 10_000,
        .token_type = try a.dupe(u8, "Bearer"),
    });
    try testing.expectEqual(Session.Standing.foreign, session.standing(1_000, "access-0"));
    try testing.expectEqual(Session.Standing.foreign, session.standing(1_000, "access-1"));
    try testing.expectEqual(@as(?[]u8, null), try session.replacementAccessToken(1_000, fake.exchange(), "access-1"));
    try testing.expectError(error.NoTokens, session.refreshIssued(1_000, fake.exchange(), "access-1"));
    try testing.expectEqual(@as(usize, 1), fake.calls);
}

test "a session remembers a bounded number of superseded tokens" {
    const a = testing.allocator;
    var session = try tempSession(a, "superseded-bound");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 10_000);

    var fake = FakeExchange{};
    for (0..SUPERSEDED_ACCESS_TOKENS + 1) |_| {
        const token = try session.refreshNow(1_000, fake.exchange());
        a.free(token);
    }
    try testing.expectEqual(Session.Standing.foreign, session.standing(1_000, "access-0"));
    try testing.expectEqual(Session.Standing.superseded, session.standing(1_000, "access-1"));
    var last_buf: [32]u8 = undefined;
    const last = try std.fmt.bufPrint(&last_buf, "access-{d}", .{SUPERSEDED_ACCESS_TOKENS});
    try testing.expectEqual(Session.Standing.superseded, session.standing(1_000, last));
    const live = try std.fmt.bufPrint(&last_buf, "access-{d}", .{SUPERSEDED_ACCESS_TOKENS + 1});
    try testing.expectEqual(Session.Standing.live, session.standing(1_000, live));
}

test "a failed refresh before a request reports the failure and keeps the token" {
    const a = testing.allocator;
    var session = try tempSession(a, "replacement-failed");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 1_000);

    var fake = FakeExchange{ .fail = error.RefreshFailed };
    try testing.expectError(error.RefreshFailed, session.replacementAccessToken(1_000, fake.exchange(), "access-0"));
    try testing.expectEqualStrings("access-0", session.tokens.?.access_token);
    try testing.expectEqual(@as(usize, 1), fake.calls);

    var empty = try tempSession(a, "replacement-empty");
    defer empty.deinit();
    defer removeSession(&empty);
    try testing.expectEqual(@as(?[]u8, null), try empty.replacementAccessToken(1_000, fake.exchange(), "access-0"));
    try testing.expectEqual(@as(usize, 1), fake.calls);
}

test "a rotated refresh token replaces the old one and is what the next refresh presents" {
    const a = testing.allocator;
    var session = try tempSession(a, "rotate");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 0);

    var fake = FakeExchange{};
    const first = try session.accessToken(1_000, fake.exchange());
    a.free(first);
    try testing.expectEqualStrings("refresh-0", fake.presented());

    session.tokens.?.expires_at = 0;
    const second = try session.accessToken(2_000, fake.exchange());
    a.free(second);
    // Presenting the dead token again is exactly the failure rotation causes.
    try testing.expectEqualStrings("refresh-1", fake.presented());
}

test "two processes on one sign-in of any provider refresh once: the second adopts what the first stored" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root);
    for ([_][]const u8{ "openai", "house-oauth", "metask" }) |provider| {
        const name = try std.fmt.allocPrint(a, "{s}.json", .{provider});
        defer a.free(name);
        const path = try std.fs.path.join(a, &.{ root[0..root_len], name });
        defer a.free(path);
        var first = try Session.init(a, try Slug.parse(provider), path);
        defer first.deinit();
        try first.importOutcome(.{ .access_token = "access-0", .refresh_token = "refresh-0", .expires_in_seconds = 600 }, 0);
        var second = try Session.init(a, try Slug.parse(provider), path);
        defer second.deinit();
        try testing.expect(try second.load());

        var exchange = FakeExchange{};
        const renewed = try first.accessToken(1000, exchange.exchange());
        defer a.free(renewed);
        try testing.expectEqualStrings("refresh-0", exchange.presented());
        const adopted = try second.accessToken(1001, exchange.exchange());
        defer a.free(adopted);
        try testing.expectEqual(@as(usize, 1), exchange.calls);
        try testing.expectEqualStrings(renewed, adopted);
        try testing.expectEqualStrings("refresh-1", second.tokens.?.refresh_token);

        const after_expiry = try second.accessToken(1001 + 3600, exchange.exchange());
        defer a.free(after_expiry);
        try testing.expectEqual(@as(usize, 2), exchange.calls);
        try testing.expectEqualStrings("refresh-1", exchange.presented());
    }
}

test "a running Metask session renews from the pair on disk and stops when the gateway changes" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root);
    const path = try std.fs.path.join(a, &.{ root[0..root_len], "metask.json" });
    defer a.free(path);
    var manager = try Session.init(a, Slug.lit("metask"), path);
    defer manager.deinit();
    var other = try Session.init(a, Slug.lit("metask"), path);
    defer other.deinit();
    var latest = RefreshOutcome{
        .access_token = "first",
        .refresh_token = "first-refresh",
        .expires_in_seconds = 600,
        .gateway_url = "https://a.invalid",
    };
    try manager.importOutcome(latest, 0);
    latest.access_token = "second";
    latest.refresh_token = "second-refresh";
    try other.importOutcome(latest, 500);
    var exchange = FakeExchange{};
    const adopted = try manager.accessToken(550, exchange.exchange());
    defer a.free(adopted);
    try testing.expectEqualStrings("second", adopted);
    try testing.expectEqual(@as(usize, 0), exchange.calls);

    latest.access_token = "third";
    latest.refresh_token = "third-refresh";
    try other.importOutcome(latest, 600);
    const renewed = try manager.accessToken(1250, exchange.exchange());
    defer a.free(renewed);
    try testing.expectEqualStrings("third-refresh", exchange.presented());

    latest.gateway_url = "https://b.invalid";
    try other.importOutcome(latest, 0);
    try testing.expectError(error.GatewayChanged, manager.refreshIfStale(1300, exchange.exchange(), renewed));
    try testing.expectEqual(@as(usize, 1), exchange.calls);

    exchange.gateway_url = "https://c.invalid";
    try testing.expectError(error.GatewayChanged, other.accessToken(1300, exchange.exchange()));
    try testing.expectError(error.NoTokens, other.accessToken(1301, exchange.exchange()));
    try testing.expect(try manager.load());
    try testing.expectEqualStrings("https://c.invalid", manager.tokens.?.gateway_url.?);
    try testing.expectEqualStrings("refresh-2", manager.tokens.?.refresh_token);
    const migrated = try manager.accessToken(1301, exchange.exchange());
    defer a.free(migrated);
    try testing.expectEqualStrings("access-2", migrated);
    try testing.expectEqual(@as(usize, 2), exchange.calls);
}

test "a provider that keeps its refresh token does not lose it" {
    const a = testing.allocator;
    var session = try tempSession(a, "keep");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 0);

    var fake = FakeExchange{ .rotate = false };
    const token = try session.accessToken(1_000, fake.exchange());
    a.free(token);
    try testing.expectEqualStrings("refresh-0", session.tokens.?.refresh_token);

    // An empty *present* refresh token is malformed, not "keep": treating it as
    // keep would hide a broken provider until the next expiry.
    const Empty = struct {
        fn run(_: *anyopaque, _: Slug, _: []const u8, _: std.mem.Allocator) OAuthError!RefreshOutcome {
            return .{ .access_token = "a", .refresh_token = "", .expires_in_seconds = 60 };
        }
    };
    var anchor: u8 = 0;
    session.tokens.?.expires_at = 0;
    try testing.expectError(error.MalformedTokenResponse, session.accessToken(2_000, .{
        .ctx = @ptrCast(&anchor),
        .run = Empty.run,
    }));
}

test "rotated tokens are persisted atomically and survive a reload" {
    const a = testing.allocator;
    var session = try tempSession(a, "persist");
    const path = try a.dupe(u8, session.path);
    defer a.free(path);
    defer removePath(path);
    try seed(a, &session, 0);

    var fake = FakeExchange{};
    const token = try session.accessToken(1_000, fake.exchange());
    a.free(token);
    session.deinit();

    // A crash right here is the dangerous moment: the provider has already
    // invalidated `refresh-0`, so the file must already hold `refresh-1`.
    var reloaded = try Session.init(a, Slug.lit("openai"), path);
    defer reloaded.deinit();
    try testing.expect(try reloaded.load());
    try testing.expectEqualStrings("refresh-1", reloaded.tokens.?.refresh_token);
    try testing.expectEqualStrings("access-1", reloaded.tokens.?.access_token);
    try testing.expectEqual(@as(i64, 1_000 + 3600), reloaded.tokens.?.expires_at);
}

test "persisted OAuth JSON repairs malformed UTF-8" {
    const a = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try renderStored(a, &out, .{
        .access_token = @constCast("access\xe4\x60\x80"),
        .refresh_token = @constCast("refresh\xff"),
        .expires_at = 1,
        .token_type = @constCast("Bearer"),
        .client_name = @constCast("host\xc0\x80"),
    }, null);
    try testing.expect(std.unicode.utf8ValidateSlice(out.items));
    var parsed = try std.json.parseFromSlice(std.json.Value, a, out.items, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("access�`�", parsed.value.object.get("access_token").?.string);
    try testing.expectEqualStrings("refresh�", parsed.value.object.get("refresh_token").?.string);
    try testing.expectEqualStrings("host��", parsed.value.object.get("client_name").?.string);
}

test "Metask gateway metadata survives initial import and rotated refresh" {
    const a = testing.allocator;
    var session = try tempSession(a, "metask-metadata");
    session.provider_id = Slug.lit("metask");
    const path = try a.dupe(u8, session.path);
    defer a.free(path);
    defer removePath(path);
    try session.importOutcome(.{
        .access_token = "at-0",
        .refresh_token = "mrt-0",
        .expires_in_seconds = 3600,
        .gateway_url = "http://localhost:9000",
        .models_url = "http://localhost:9000/v1/models",
        .client_name = "MetaCode on host",
    }, 100);
    try testing.expectEqualStrings("http://localhost:9000", session.tokens.?.gateway_url.?);
    session.tokens.?.expires_at = 0;
    var fake = FakeExchange{};
    const token = try session.accessToken(1_000, fake.exchange());
    a.free(token);
    session.deinit();

    var reloaded = try Session.init(a, Slug.lit("metask"), path);
    defer reloaded.deinit();
    try testing.expect(try reloaded.load());
    try testing.expectEqualStrings("http://localhost:9000", reloaded.tokens.?.gateway_url.?);
    try testing.expectEqualStrings("http://localhost:9000/v1/models", reloaded.tokens.?.models_url.?);
    try testing.expectEqualStrings("MetaCode on host", reloaded.tokens.?.client_name.?);
    try testing.expectEqualStrings("refresh-1", reloaded.tokens.?.refresh_token);
}

test "the ChatGPT workspace a grant names is stored, and kept by a refresh that names none" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id_token = try chatgpt_claims.testJwt(arena, "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acc-from-id\"}}");
    const access = try chatgpt_claims.testJwt(arena, "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acc-from-access\"}}");
    const body = try std.fmt.allocPrint(arena, "{{\"access_token\":\"{s}\",\"refresh_token\":\"rt-0\",\"id_token\":\"{s}\",\"expires_in\":3600}}", .{ access, id_token });
    const outcome = try parseTokenResponse(arena, body);
    // The ID token is read first, as the Codex CLI reads it.
    try testing.expectEqualStrings("acc-from-id", outcome.account_id.?);
    // Without an ID token the access token still names it.
    const access_only = try std.fmt.allocPrint(arena, "{{\"access_token\":\"{s}\",\"refresh_token\":\"rt-0\",\"expires_in\":3600}}", .{access});
    try testing.expectEqualStrings("acc-from-access", (try parseTokenResponse(arena, access_only)).account_id.?);
    // An opaque token names nothing.
    try testing.expect((try parseTokenResponse(arena, "{\"access_token\":\"opaque\",\"expires_in\":60}")).account_id == null);

    var session = try tempSession(a, "account-id");
    const path = try a.dupe(u8, session.path);
    defer a.free(path);
    defer removePath(path);
    try session.importOutcome(outcome, 100);
    // A refresh whose answer names no account keeps the stored one.
    session.tokens.?.expires_at = 0;
    var fake = FakeExchange{};
    const token = try session.accessToken(1_000, fake.exchange());
    a.free(token);
    session.deinit();

    var reloaded = try Session.init(a, Slug.lit("openai"), path);
    defer reloaded.deinit();
    try testing.expect(try reloaded.load());
    try testing.expectEqualStrings("acc-from-id", reloaded.tokens.?.account_id.?);
    try testing.expectEqualStrings("access-1", reloaded.tokens.?.access_token);
    const stored = try readFile(a, path);
    defer secureFree(a, stored);
    try testing.expect(std.mem.indexOf(u8, stored, "\"account_id\":\"acc-from-id\"") != null);
    // The ID token, which carries the user's email, is not written.
    try testing.expect(std.mem.indexOf(u8, stored, "id_token") == null);
}

test "concurrent expiry performs exactly one refresh" {
    const a = testing.allocator;
    var session = try tempSession(a, "single-flight");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 0);

    var fake = FakeExchange{ .hold_until_waiters = .{ .session = &session, .count = 7 } };
    const Worker = struct {
        session: *Session,
        exchange: Exchange,
        allocator: std.mem.Allocator,
        token: ?[]u8 = null,
        failed: bool = false,

        fn run(self: *@This()) void {
            const result = self.session.accessToken(1_000, self.exchange) catch {
                self.failed = true;
                return;
            };
            self.token = result;
        }
    };

    var workers: [8]Worker = undefined;
    var threads: [8]std.Thread = undefined;
    for (&workers) |*worker| worker.* = .{ .session = &session, .exchange = fake.exchange(), .allocator = a };
    for (&threads, 0..) |*thread, index| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{&workers[index]});
    }
    for (&threads) |*thread| thread.join();

    for (&workers) |*worker| {
        try testing.expect(!worker.failed);
        defer if (worker.token) |token| a.free(token);
        // Every waiter gets the *same* token — the one refresh that happened.
        try testing.expectEqualStrings("access-1", worker.token.?);
    }
    // The whole point: N threads discovering expiry at once perform one
    // exchange. Without single flight, the losers present a refresh token the
    // server already rotated away.
    try testing.expectEqual(@as(usize, 1), fake.calls);
    try testing.expectEqual(@as(usize, 1), session.exchange_count);
    // And the race really happened. One exchange with nobody waiting would mean
    // the threads merely ran in sequence, each finding a token the previous one
    // had already refreshed — an outcome a broken implementation produces just
    // as happily. Verified by probe: serializing the spawns fails this line.
    try testing.expect(session.waited_count >= 7);
}

test "concurrent stale-token refresh performs exactly one exchange" {
    const a = testing.allocator;
    var session = try tempSession(a, "stale-single-flight");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 10_000);

    // The second racer must find the first one's exchange still running.
    var fake = FakeExchange{ .hold_until_waiters = .{ .session = &session, .count = 1 } };
    const Worker = struct {
        session: *Session,
        exchange: Exchange,
        token: ?[]u8 = null,
        fn run(self: *@This()) void {
            self.token = self.session.refreshIfStale(1_000, self.exchange, "access-0") catch null;
        }
    };
    var workers: [2]Worker = .{ .{ .session = &session, .exchange = fake.exchange() }, .{ .session = &session, .exchange = fake.exchange() } };
    var threads: [2]std.Thread = undefined;
    for (&threads, 0..) |*thread, index| thread.* = try std.Thread.spawn(.{}, Worker.run, .{&workers[index]});
    for (&threads) |*thread| thread.join();
    defer for (&workers) |*worker| if (worker.token) |token| a.free(token);
    try testing.expectEqual(@as(usize, 1), fake.calls);
    try testing.expectEqual(@as(usize, 1), session.exchange_count);
    try testing.expect(session.waited_count > 0);
    for (workers) |worker| try testing.expectEqualStrings("access-1", worker.token.?);
}

test "a rejected refresh reaches every waiter and is not retried as a transport error" {
    const a = testing.allocator;
    var session = try tempSession(a, "rejected");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 0);

    // The exchange settles only once the other three racers wait on it.
    var fake = FakeExchange{ .fail = error.RefreshRejected, .hold_until_waiters = .{ .session = &session, .count = 3 } };
    const Worker = struct {
        session: *Session,
        exchange: Exchange,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            _ = self.session.accessToken(1_000, self.exchange) catch |caught| {
                self.err = caught;
                return;
            };
        }
    };
    var workers: [4]Worker = undefined;
    var threads: [4]std.Thread = undefined;
    for (&workers) |*worker| worker.* = .{ .session = &session, .exchange = fake.exchange() };
    for (&threads, 0..) |*thread, index| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{&workers[index]});
    }
    for (&threads) |*thread| thread.join();

    var rejected: usize = 0;
    for (&workers) |*worker| {
        if (worker.err) |err| {
            try testing.expectEqual(anyerror.RefreshRejected, err);
            rejected += 1;
        }
    }
    // The waiters really waited, so the single exchange below is single flight
    // rather than four calls that happened not to overlap.
    try testing.expect(session.waited_count > 0);
    // Every caller learns the login is dead; none of them silently proceeds
    // with an expired token.
    try testing.expectEqual(@as(usize, 4), rejected);
    // And exactly one exchange happened. `invalid_grant` means the refresh
    // token is already dead, so a waiter that retried would burn another
    // request to be told the same thing — single flight has to cover the
    // failure path, not just the happy one.
    try testing.expectEqual(@as(usize, 1), fake.calls);
}

test "the token endpoint's wire shape parses, and invalid_grant is terminal" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    const outcome = try parseTokenResponse(arena.allocator(),
        \\{"access_token":"at","refresh_token":"rt","token_type":"Bearer","expires_in":3600,"scope":"api"}
    );
    try testing.expectEqualStrings("at", outcome.access_token);
    try testing.expectEqualStrings("rt", outcome.refresh_token.?);
    try testing.expectEqual(@as(i64, 3600), outcome.expires_in_seconds);

    // A response with no rotated token is legal; one with no access token is not.
    const kept = try parseTokenResponse(arena.allocator(),
        \\{"access_token":"at2","expires_in":60}
    );
    try testing.expect(kept.refresh_token == null);
    try testing.expectError(error.MalformedTokenResponse, parseTokenResponse(arena.allocator(),
        \\{"expires_in":60}
    ));

    // `invalid_grant` means the user must log in again; retrying is pointless,
    // so it must not look like a transport failure a retry loop would chew on.
    try testing.expectEqual(OAuthError.RefreshRejected, classifyTokenError(400, "{\"error\":\"invalid_grant\"}"));
    try testing.expectEqual(OAuthError.RefreshFailed, classifyTokenError(503, "upstream down"));
}

test "the lifecycle serves the OAuth kinds and leaves Metask on its own path" {
    try testing.expect(servesKind(.openai_oauth));
    try testing.expect(servesKind(.openai_codex_oauth));
    try testing.expect(servesKind(.metask_oauth));
    try testing.expect(!servesKind(.api_key));
}

test "the token store creates every missing parent directory" {
    const a = std.testing.allocator;
    var root_buf: [512]u8 = undefined;
    const root = util_fs.testing.perPidDir(&root_buf, "cc-zig-oauth-parents");
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/nested/deeper/openai.json", .{root});
    util_fs.testing.rmrfBestEffort(root);
    defer util_fs.testing.rmrfBestEffort(root);

    var session = try Session.init(a, Slug.lit("openai"), path);
    defer session.deinit();
    // A single `mkdir` of the leaf would fail with ENOENT here, which is the
    // state a fresh installation is in.
    try session.importOutcome(.{
        .access_token = "at",
        .refresh_token = "rt",
        .expires_in_seconds = 3600,
    }, 1_000);

    var reloaded = try Session.init(a, Slug.lit("openai"), path);
    defer reloaded.deinit();
    try testing.expect(try reloaded.load());
    try testing.expectEqualStrings("rt", reloaded.tokens.?.refresh_token);
}

test "reload takes another holder's rotation as a successor, a new gateway or a removed store as a new sign-in" {
    const a = testing.allocator;
    var session = try tempSession(a, "reload");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 10_000);

    var other = try Session.init(a, Slug.lit("openai"), session.path);
    defer other.deinit();
    try testing.expect(try other.load());
    other.mutex.lock();
    var rotated = other.tokens.?;
    other.tokens = null;
    other.mutex.unlock();
    secureFree(a, rotated.access_token);
    rotated.access_token = try a.dupe(u8, "access-1");
    rotated.expires_at = 500;
    try other.persist(rotated);
    other.adopt(rotated);

    try testing.expect(try session.reload());
    try testing.expectEqual(Session.Standing.superseded, session.standing(1_000, "access-0"));
    try testing.expectEqual(Session.Standing.expiring, session.standing(1_000, "access-1"));

    other.mutex.lock();
    var moved = other.tokens.?;
    other.tokens = null;
    other.mutex.unlock();
    secureFree(a, moved.access_token);
    moved.access_token = try a.dupe(u8, "access-2");
    moved.gateway_url = try a.dupe(u8, "https://other-gateway.example");
    try other.persist(moved);
    other.adopt(moved);
    try testing.expect(try session.reload());
    try testing.expectEqual(Session.Standing.foreign, session.standing(1_000, "access-1"));
    try testing.expectEqual(Session.Standing.expiring, session.standing(1_000, "access-2"));

    removePath(session.path);
    try testing.expect(!try session.reload());
    try testing.expectEqual(Session.Standing.foreign, session.standing(1_000, "access-2"));
}

test "aborting a waiter while a single-flight refresh is in flight returns Aborted promptly without disturbing the active refresh" {
    const a = testing.allocator;
    var session = try tempSession(a, "waiter-abort");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 100);

    const GatedExchange = struct {
        mu: sync.Mutex = .{},
        cv: sync.Condition = .{},
        entered: bool = false,
        released: bool = false,
        released_by_timeout: std.atomic.Value(bool) = .init(false),
        responded: std.atomic.Value(bool) = .init(false),
        calls: std.atomic.Value(usize) = .init(0),

        fn run(ctx: *anyopaque, _: Slug, _: []const u8, _: std.mem.Allocator) OAuthError!RefreshOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.calls.fetchAdd(1, .acq_rel);
            self.mu.lock();
            self.entered = true;
            self.cv.broadcast();
            const deadline_ns = util_time.nowNs() + @as(i128, 3_500) * std.time.ns_per_ms;
            while (!self.released) {
                const rem_ns = deadline_ns - util_time.nowNs();
                if (rem_ns <= 0) {
                    self.released_by_timeout.store(true, .release);
                    break;
                }
                const wait_ns: u64 = @intCast(@min(rem_ns, @as(i128, 50 * std.time.ns_per_ms)));
                _ = self.cv.timedWait(&self.mu, wait_ns);
            }
            self.mu.unlock();
            self.responded.store(true, .release);
            return .{
                .access_token = "access-rotated",
                .refresh_token = "refresh-rotated",
                .expires_in_seconds = 3600,
            };
        }

        fn waitEntered(self: *@This(), limit_ms: i64) bool {
            self.mu.lock();
            defer self.mu.unlock();
            const deadline_ns = util_time.nowNs() + @as(i128, limit_ms) * std.time.ns_per_ms;
            while (!self.entered) {
                const rem_ns = deadline_ns - util_time.nowNs();
                if (rem_ns <= 0) return false;
                const wait_ns: u64 = @intCast(@min(rem_ns, @as(i128, 50 * std.time.ns_per_ms)));
                _ = self.cv.timedWait(&self.mu, wait_ns);
            }
            return true;
        }

        fn releaseGate(self: *@This()) void {
            self.mu.lock();
            self.released = true;
            self.cv.broadcast();
            self.mu.unlock();
        }
    };
    var gated: GatedExchange = .{};

    const Refresher = struct {
        session: *Session,
        exchange: Exchange,
        token: ?[]u8 = null,
        err: ?OAuthError = null,

        fn run(self: *@This()) void {
            self.token = self.session.accessTokenAbortable(1_000, self.exchange, null) catch |err| {
                self.err = err;
                return;
            };
        }
    };
    var caller_a = Refresher{ .session = &session, .exchange = .{ .ctx = &gated, .run = GatedExchange.run } };
    const thread_a = try std.Thread.spawn(.{}, Refresher.run, .{&caller_a});
    var a_joined = false;
    defer {
        if (!a_joined) {
            gated.releaseGate();
            thread_a.join();
        }
        if (caller_a.token) |tok| secureFree(a, tok);
    }

    try testing.expect(gated.waitEntered(10_000));

    const TestCancel = struct {
        flag: std.atomic.Value(bool) = .init(false),

        fn check(self: *const @This()) CancelCheck {
            return .{ .ctx = @ptrCast(self), .isCanceledFn = isCanceled };
        }

        fn isCanceled(ctx: *const anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.flag.load(.acquire);
        }
    };

    var abort_b: TestCancel = .{};
    const Waiter = struct {
        session: *Session,
        exchange: Exchange,
        cancel: CancelCheck,
        err: ?OAuthError = null,
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            const tok = self.session.accessTokenAbortable(1_000, self.exchange, self.cancel) catch |err| {
                self.err = err;
                return;
            };
            secureFree(self.session.allocator, tok);
        }
    };
    var caller_b = Waiter{ .session = &session, .exchange = .{ .ctx = &gated, .run = GatedExchange.run }, .cancel = abort_b.check() };
    const thread_b = try std.Thread.spawn(.{}, Waiter.run, .{&caller_b});
    var b_joined = false;
    defer if (!b_joined) {
        abort_b.flag.store(true, .release);
        gated.releaseGate();
        thread_b.join();
    };

    const wait_b_start = util_time.nowMs();
    var b_waited = false;
    while (util_time.nowMs() - wait_b_start < 10_000) {
        session.mutex.lock();
        const waited = session.waited_count;
        session.mutex.unlock();
        if (waited >= 1) {
            b_waited = true;
            break;
        }
        sync.sleepMs(5);
    }
    try testing.expect(b_waited);

    const started_ms = util_time.nowMs();
    abort_b.flag.store(true, .release);
    while (!caller_b.done.load(.acquire) and util_time.nowMs() - started_ms < 10_000) sync.sleepMs(5);
    const b_finished = caller_b.done.load(.acquire);
    const elapsed_ms = util_time.nowMs() - started_ms;
    thread_b.join();
    b_joined = true;
    try testing.expect(b_finished);
    try testing.expect(elapsed_ms < 10_000);
    try testing.expect(!gated.released_by_timeout.load(.acquire));
    try testing.expect(!gated.responded.load(.acquire));
    try testing.expectEqual(@as(?OAuthError, error.Aborted), caller_b.err);

    gated.releaseGate();
    thread_a.join();
    a_joined = true;
    try testing.expect(gated.responded.load(.acquire));
    try testing.expect(caller_a.err == null);
    const tok_a = caller_a.token orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("access-rotated", tok_a);
    try testing.expectEqual(@as(usize, 1), gated.calls.load(.acquire));
    secureFree(a, tok_a);
    caller_a.token = null;
}

test "an un-aborted waiter takes over when the active refresher aborts" {
    const a = testing.allocator;
    var session = try tempSession(a, "refresher-abort-handoff");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 100);

    const TestCancel = struct {
        flag: std.atomic.Value(bool) = .init(false),

        fn check(self: *const @This()) CancelCheck {
            return .{ .ctx = @ptrCast(self), .isCanceledFn = isCanceled };
        }

        fn isCanceled(ctx: *const anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.flag.load(.acquire);
        }
    };

    const AbortableExchange = struct {
        cancel: ?CancelCheck = null,
        entered: std.atomic.Value(bool) = .init(false),
        calls: std.atomic.Value(usize) = .init(0),

        fn run(ctx: *anyopaque, _: Slug, _: []const u8, _: std.mem.Allocator) OAuthError!RefreshOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.calls.fetchAdd(1, .acq_rel);
            self.entered.store(true, .release);
            if (self.cancel) |check| {
                const deadline = util_time.nowMs() + 3_500;
                while (!check.isCanceled()) {
                    if (util_time.nowMs() >= deadline) return error.RefreshFailed;
                    sync.sleepMs(5);
                }
                return error.Aborted;
            }
            return .{
                .access_token = "access-handoff",
                .refresh_token = "refresh-handoff",
                .expires_in_seconds = 3600,
            };
        }
    };
    var abort_a: TestCancel = .{};
    var ex_a = AbortableExchange{ .cancel = abort_a.check() };
    var ex_b = AbortableExchange{};

    const Worker = struct {
        session: *Session,
        exchange: Exchange,
        cancel: ?CancelCheck,
        token: ?[]u8 = null,
        err: ?OAuthError = null,

        fn run(self: *@This()) void {
            self.token = self.session.accessTokenAbortable(1_000, self.exchange, self.cancel) catch |err| {
                self.err = err;
                return;
            };
        }
    };
    var worker_a = Worker{ .session = &session, .exchange = .{ .ctx = &ex_a, .run = AbortableExchange.run }, .cancel = abort_a.check() };
    var thread_a: ?std.Thread = try std.Thread.spawn(.{}, Worker.run, .{&worker_a});
    defer {
        if (thread_a) |t| {
            thread_a = null;
            abort_a.flag.store(true, .release);
            t.join();
        }
        if (worker_a.token) |tok| secureFree(a, tok);
    }
    const enter_a_start = util_time.nowMs();
    while (!ex_a.entered.load(.acquire) and util_time.nowMs() - enter_a_start < 10_000) sync.sleepMs(5);
    try testing.expect(ex_a.entered.load(.acquire));

    var worker_b = Worker{ .session = &session, .exchange = .{ .ctx = &ex_b, .run = AbortableExchange.run }, .cancel = null };
    var thread_b: ?std.Thread = try std.Thread.spawn(.{}, Worker.run, .{&worker_b});
    defer {
        if (thread_b) |t| {
            thread_b = null;
            abort_a.flag.store(true, .release);
            t.join();
        }
        if (worker_b.token) |tok| secureFree(a, tok);
    }
    const wait_b_start = util_time.nowMs();
    var b_waited = false;
    while (util_time.nowMs() - wait_b_start < 10_000) {
        session.mutex.lock();
        const waited = session.waited_count;
        session.mutex.unlock();
        if (waited >= 1) {
            b_waited = true;
            break;
        }
        sync.sleepMs(5);
    }
    try testing.expect(b_waited);

    abort_a.flag.store(true, .release);
    if (thread_a) |t| {
        thread_a = null;
        t.join();
    }
    if (thread_b) |t| {
        thread_b = null;
        t.join();
    }

    try testing.expectEqual(@as(?OAuthError, error.Aborted), worker_a.err);
    try testing.expect(worker_b.err == null);
    const tok_b = worker_b.token orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("access-handoff", tok_b);
    try testing.expectEqual(@as(usize, 1), ex_b.calls.load(.acquire));
}

test "managed background refresh keeps sent exchange alive on caller abort, persists token, and shares single flight with waiter" {
    const a = testing.allocator;
    var session = try tempSession(a, "managed-sent-bg");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 100);

    const Shared = struct {
        mu: sync.Mutex = .{},
        cv: sync.Condition = .{},
        entered: bool = false,
        released: bool = false,
        released_by_timeout: std.atomic.Value(bool) = .init(false),
        responded: std.atomic.Value(bool) = .init(false),
        calls: std.atomic.Value(usize) = .init(0),

        fn waitEntered(self: *@This(), limit_ms: i64) bool {
            self.mu.lock();
            defer self.mu.unlock();
            const deadline_ns = util_time.nowNs() + @as(i128, limit_ms) * std.time.ns_per_ms;
            while (!self.entered) {
                const rem_ns = deadline_ns - util_time.nowNs();
                if (rem_ns <= 0) return false;
                const wait_ns: u64 = @intCast(@min(rem_ns, @as(i128, 50 * std.time.ns_per_ms)));
                _ = self.cv.timedWait(&self.mu, wait_ns);
            }
            return true;
        }

        fn releaseGate(self: *@This()) void {
            self.mu.lock();
            self.released = true;
            self.cv.broadcast();
            self.mu.unlock();
        }
    };
    const ManagedEx = struct {
        shared: *Shared,

        fn cloneCtx(ctx: *anyopaque, allocator: std.mem.Allocator) OAuthError!*anyopaque {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const copy = allocator.create(@This()) catch return error.OutOfMemory;
            copy.* = self.*;
            return @ptrCast(copy);
        }

        fn destroyCtx(ctx: *anyopaque, allocator: std.mem.Allocator) void {
            const copy: *@This() = @ptrCast(@alignCast(ctx));
            allocator.destroy(copy);
        }

        fn runSync(_: *anyopaque, _: Slug, _: []const u8, _: std.mem.Allocator) OAuthError!RefreshOutcome {
            return error.RefreshFailed;
        }

        fn runControlled(
            ctx: *anyopaque,
            _: Slug,
            _: []const u8,
            _: std.mem.Allocator,
            control: *RefreshControl,
        ) OAuthError!RefreshOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.shared.calls.fetchAdd(1, .acq_rel);
            if (!control.markRequestSending()) return error.Aborted;
            self.shared.mu.lock();
            self.shared.entered = true;
            self.shared.cv.broadcast();
            const deadline_ns = util_time.nowNs() + @as(i128, 3_500) * std.time.ns_per_ms;
            while (!self.shared.released) {
                if (control.isShutdownCanceled()) {
                    self.shared.mu.unlock();
                    return error.Aborted;
                }
                const rem_ns = deadline_ns - util_time.nowNs();
                if (rem_ns <= 0) {
                    self.shared.released_by_timeout.store(true, .release);
                    break;
                }
                const wait_ns: u64 = @intCast(@min(rem_ns, @as(i128, 20 * std.time.ns_per_ms)));
                _ = self.shared.cv.timedWait(&self.shared.mu, wait_ns);
            }
            self.shared.mu.unlock();
            if (control.isShutdownCanceled()) return error.Aborted;
            self.shared.responded.store(true, .release);
            return .{
                .access_token = "access-bg-new",
                .refresh_token = "refresh-bg-new",
                .expires_in_seconds = 3600,
            };
        }

        fn exchange(self: *@This()) Exchange {
            return .{
                .ctx = @ptrCast(self),
                .run = runSync,
                .run_controlled = runControlled,
                .clone_ctx = cloneCtx,
                .destroy_ctx = destroyCtx,
            };
        }
    };

    const TestCancel = struct {
        flag: std.atomic.Value(bool) = .init(false),

        fn check(self: *const @This()) CancelCheck {
            return .{ .ctx = @ptrCast(self), .isCanceledFn = isCanceled };
        }

        fn isCanceled(ctx: *const anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.flag.load(.acquire);
        }
    };

    var shared: Shared = .{};
    var ex = ManagedEx{ .shared = &shared };
    var cancel_a: TestCancel = .{};

    const Caller = struct {
        session: *Session,
        exchange: Exchange,
        cancel: ?CancelCheck,
        token: ?[]u8 = null,
        err: ?OAuthError = null,
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            self.token = self.session.accessTokenAbortable(1_000, self.exchange, self.cancel) catch |err| {
                self.err = err;
                return;
            };
        }
    };

    var caller_a = Caller{ .session = &session, .exchange = ex.exchange(), .cancel = cancel_a.check() };
    var thread_a: ?std.Thread = try std.Thread.spawn(.{}, Caller.run, .{&caller_a});
    defer {
        if (thread_a) |t| {
            thread_a = null;
            cancel_a.flag.store(true, .release);
            shared.releaseGate();
            t.join();
        }
        if (caller_a.token) |tok| secureFree(a, tok);
    }

    try testing.expect(shared.waitEntered(10_000));

    var caller_b = Caller{ .session = &session, .exchange = ex.exchange(), .cancel = null };
    var thread_b: ?std.Thread = try std.Thread.spawn(.{}, Caller.run, .{&caller_b});
    defer {
        if (thread_b) |t| {
            thread_b = null;
            shared.releaseGate();
            t.join();
        }
        if (caller_b.token) |tok| secureFree(a, tok);
    }

    const wait_b_start = util_time.nowMs();
    var b_waited = false;
    while (util_time.nowMs() - wait_b_start < 10_000) {
        session.mutex.lock();
        const waited = session.waited_count;
        session.mutex.unlock();
        if (waited >= 1) {
            b_waited = true;
            break;
        }
        sync.sleepMs(5);
    }
    try testing.expect(b_waited);

    const abort_start = util_time.nowMs();
    cancel_a.flag.store(true, .release);
    while (!caller_a.done.load(.acquire) and util_time.nowMs() - abort_start < 10_000) sync.sleepMs(5);
    const a_finished = caller_a.done.load(.acquire);
    const abort_elapsed = util_time.nowMs() - abort_start;
    if (thread_a) |t| {
        thread_a = null;
        t.join();
    }

    try testing.expect(a_finished);
    try testing.expect(abort_elapsed < 10_000);
    try testing.expect(!shared.released_by_timeout.load(.acquire));
    try testing.expect(!shared.responded.load(.acquire));
    try testing.expect(!caller_b.done.load(.acquire));
    try testing.expectEqual(@as(?OAuthError, error.Aborted), caller_a.err);

    shared.releaseGate();
    const wait_b_done = util_time.nowMs();
    while (!caller_b.done.load(.acquire) and util_time.nowMs() - wait_b_done < 10_000) sync.sleepMs(5);
    try testing.expect(caller_b.done.load(.acquire));
    if (thread_b) |t| {
        thread_b = null;
        t.join();
    }

    try testing.expect(shared.responded.load(.acquire));
    try testing.expect(caller_b.err == null);
    const tok_b = caller_b.token orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("access-bg-new", tok_b);
    try testing.expectEqual(@as(usize, 1), shared.calls.load(.acquire));

    var reloaded = try Session.init(a, Slug.lit("openai"), session.path);
    defer reloaded.deinit();
    try testing.expect(try reloaded.load());
    const stored = reloaded.tokens orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("access-bg-new", stored.access_token);
    try testing.expectEqualStrings("refresh-bg-new", stored.refresh_token);
}

test "managed background refresh cancels pre-send exchange when all waiters abort and shuts down within grace window" {
    const a = testing.allocator;
    var session = try tempSession(a, "managed-presend-and-grace");
    defer session.deinit();
    defer removeSession(&session);
    try seed(a, &session, 100);
    session.shutdown_grace_ms = 120;

    const Shared = struct {
        phase: std.atomic.Value(u8) = .init(0),
        entered: std.atomic.Value(bool) = .init(false),
        pre_send_aborted: std.atomic.Value(bool) = .init(false),
        shutdown_aborted: std.atomic.Value(bool) = .init(false),
    };
    const ManagedEx = struct {
        shared: *Shared,

        fn cloneCtx(ctx: *anyopaque, allocator: std.mem.Allocator) OAuthError!*anyopaque {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const copy = allocator.create(@This()) catch return error.OutOfMemory;
            copy.* = self.*;
            return @ptrCast(copy);
        }

        fn destroyCtx(ctx: *anyopaque, allocator: std.mem.Allocator) void {
            const copy: *@This() = @ptrCast(@alignCast(ctx));
            allocator.destroy(copy);
        }

        fn runSync(_: *anyopaque, _: Slug, _: []const u8, _: std.mem.Allocator) OAuthError!RefreshOutcome {
            return error.RefreshFailed;
        }

        fn runControlled(
            ctx: *anyopaque,
            _: Slug,
            _: []const u8,
            _: std.mem.Allocator,
            control: *RefreshControl,
        ) OAuthError!RefreshOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.shared.phase.load(.acquire) == 0) {
                self.shared.entered.store(true, .release);
                const deadline = util_time.nowMs() + 4_000;
                while (!control.isPreSendCanceled()) {
                    if (util_time.nowMs() >= deadline) return error.RefreshFailed;
                    sync.sleepMs(5);
                }
                self.shared.pre_send_aborted.store(true, .release);
                return error.Aborted;
            }
            if (!control.markRequestSending()) return error.Aborted;
            self.shared.entered.store(true, .release);
            const deadline = util_time.nowMs() + 4_000;
            while (!control.isShutdownCanceled()) {
                if (util_time.nowMs() >= deadline) return error.RefreshFailed;
                sync.sleepMs(5);
            }
            self.shared.shutdown_aborted.store(true, .release);
            return error.Aborted;
        }

        fn exchange(self: *@This()) Exchange {
            return .{
                .ctx = @ptrCast(self),
                .run = runSync,
                .run_controlled = runControlled,
                .clone_ctx = cloneCtx,
                .destroy_ctx = destroyCtx,
            };
        }
    };

    const TestCancel = struct {
        flag: std.atomic.Value(bool) = .init(false),

        fn check(self: *const @This()) CancelCheck {
            return .{ .ctx = @ptrCast(self), .isCanceledFn = isCanceled };
        }

        fn isCanceled(ctx: *const anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.flag.load(.acquire);
        }
    };

    var shared: Shared = .{};
    var ex = ManagedEx{ .shared = &shared };
    var cancel: TestCancel = .{};

    const Caller = struct {
        session: *Session,
        exchange: Exchange,
        cancel: CancelCheck,
        err: ?OAuthError = null,

        fn run(self: *@This()) void {
            const tok = self.session.accessTokenAbortable(1_000, self.exchange, self.cancel) catch |err| {
                self.err = err;
                return;
            };
            secureFree(self.session.allocator, tok);
        }
    };

    var caller1 = Caller{ .session = &session, .exchange = ex.exchange(), .cancel = cancel.check() };
    var t1: ?std.Thread = try std.Thread.spawn(.{}, Caller.run, .{&caller1});
    defer if (t1) |t| {
        t1 = null;
        cancel.flag.store(true, .release);
        t.join();
    };
    const enter1_start = util_time.nowMs();
    while (!shared.entered.load(.acquire) and util_time.nowMs() - enter1_start < 10_000) sync.sleepMs(5);
    try testing.expect(shared.entered.load(.acquire));
    cancel.flag.store(true, .release);
    if (t1) |t| {
        t1 = null;
        t.join();
    }
    try testing.expectEqual(@as(?OAuthError, error.Aborted), caller1.err);
    const wait_presend = util_time.nowMs();
    while (!shared.pre_send_aborted.load(.acquire) and util_time.nowMs() - wait_presend < 10_000) sync.sleepMs(5);
    try testing.expect(shared.pre_send_aborted.load(.acquire));

    shared.phase.store(1, .release);
    shared.entered.store(false, .release);
    cancel.flag.store(false, .release);

    var caller2 = Caller{ .session = &session, .exchange = ex.exchange(), .cancel = cancel.check() };
    var t2: ?std.Thread = try std.Thread.spawn(.{}, Caller.run, .{&caller2});
    defer if (t2) |t| {
        t2 = null;
        cancel.flag.store(true, .release);
        t.join();
    };
    const enter2_start = util_time.nowMs();
    while (!shared.entered.load(.acquire) and util_time.nowMs() - enter2_start < 10_000) sync.sleepMs(5);
    try testing.expect(shared.entered.load(.acquire));
    cancel.flag.store(true, .release);
    if (t2) |t| {
        t2 = null;
        t.join();
    }
    try testing.expectEqual(@as(?OAuthError, error.Aborted), caller2.err);

    const drain_start = util_time.nowMs();
    session.drainBackground();
    const drain_elapsed = util_time.nowMs() - drain_start;
    try testing.expect(shared.shutdown_aborted.load(.acquire));
    try testing.expect(drain_elapsed >= 100);
    try testing.expect(drain_elapsed < 10_000);
}

test "Session.deinit joins background refresh strictly before freeing Session memory" {
    const a = testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp_dir.dir.realPath(std.testing.io, &root_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/teardown-order.json", .{root});

    const OrderLog = struct {
        bg_exited_at_ms: std.atomic.Value(i64) = .init(0),
        entered: std.atomic.Value(bool) = .init(false),
    };
    const SlowEx = struct {
        log: *OrderLog,

        fn cloneCtx(ctx: *anyopaque, allocator: std.mem.Allocator) OAuthError!*anyopaque {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const copy = allocator.create(@This()) catch return error.OutOfMemory;
            copy.* = self.*;
            return @ptrCast(copy);
        }

        fn destroyCtx(ctx: *anyopaque, allocator: std.mem.Allocator) void {
            const copy: *@This() = @ptrCast(@alignCast(ctx));
            copy.log.bg_exited_at_ms.store(util_time.nowMs(), .release);
            allocator.destroy(copy);
        }

        fn runSync(_: *anyopaque, _: Slug, _: []const u8, _: std.mem.Allocator) OAuthError!RefreshOutcome {
            return error.RefreshFailed;
        }

        fn runControlled(
            ctx: *anyopaque,
            _: Slug,
            _: []const u8,
            _: std.mem.Allocator,
            control: *RefreshControl,
        ) OAuthError!RefreshOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!control.markRequestSending()) return error.Aborted;
            self.log.entered.store(true, .release);
            sync.sleepMs(120);
            return .{
                .access_token = "teardown-access",
                .refresh_token = "teardown-refresh",
                .expires_in_seconds = 3600,
            };
        }

        fn exchange(self: *@This()) Exchange {
            return .{
                .ctx = @ptrCast(self),
                .run = runSync,
                .run_controlled = runControlled,
                .clone_ctx = cloneCtx,
                .destroy_ctx = destroyCtx,
            };
        }
    };

    const TestCancel = struct {
        flag: std.atomic.Value(bool) = .init(false),
        fn check(self: *const @This()) CancelCheck {
            return .{ .ctx = @ptrCast(self), .isCanceledFn = isCanceled };
        }
        fn isCanceled(ctx: *const anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.flag.load(.acquire);
        }
    };

    var order_log: OrderLog = .{};
    var ex = SlowEx{ .log = &order_log };
    var cancel: TestCancel = .{};

    const session = try a.create(Session);
    session.* = try Session.init(a, Slug.lit("openai"), path);
    try seed(a, session, 100);

    const Caller = struct {
        session: *Session,
        exchange: Exchange,
        cancel: CancelCheck,
        fn run(self: *@This()) void {
            const tok = self.session.accessTokenAbortable(1_000, self.exchange, self.cancel) catch return;
            secureFree(self.session.allocator, tok);
        }
    };
    var caller = Caller{ .session = session, .exchange = ex.exchange(), .cancel = cancel.check() };
    var t: ?std.Thread = try std.Thread.spawn(.{}, Caller.run, .{&caller});
    defer if (t) |th| {
        t = null;
        cancel.flag.store(true, .release);
        th.join();
    };
    const enter_deinit_start = util_time.nowMs();
    while (!order_log.entered.load(.acquire) and util_time.nowMs() - enter_deinit_start < 10_000) sync.sleepMs(5);
    try testing.expect(order_log.entered.load(.acquire));
    cancel.flag.store(true, .release);
    if (t) |th| {
        t = null;
        th.join();
    }

    session.deinit();
    const after_deinit_ms = util_time.nowMs();
    @memset(std.mem.asBytes(session), 0xaa);
    a.destroy(session);

    const bg_exited_ms = order_log.bg_exited_at_ms.load(.acquire);
    try testing.expect(bg_exited_ms > 0);
    try testing.expect(bg_exited_ms <= after_deinit_ms);

    var verify = try Session.init(a, Slug.lit("openai"), path);
    defer verify.deinit();
    try testing.expect(try verify.load());
    const stored = verify.tokens orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("teardown-access", stored.access_token);
}

test "persist failure after R0->R1 keeps R1 in memory, flushes on retry without re-sending R0, and blocks R0 on gateway change" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;

    const RotatingEx = struct {
        calls: std.atomic.Value(usize) = .init(0),
        reused_r0: std.atomic.Value(usize) = .init(0),
        next_gateway: ?[]const u8 = null,

        fn cloneCtx(ctx: *anyopaque, allocator: std.mem.Allocator) OAuthError!*anyopaque {
            const ptr = allocator.create(*@This()) catch return error.OutOfMemory;
            ptr.* = @ptrCast(@alignCast(ctx));
            return @ptrCast(ptr);
        }

        fn destroyCtx(ctx: *anyopaque, allocator: std.mem.Allocator) void {
            const ptr: **@This() = @ptrCast(@alignCast(ctx));
            allocator.destroy(ptr);
        }

        fn runImpl(self: *@This(), refresh_token: []const u8) OAuthError!RefreshOutcome {
            const n = self.calls.fetchAdd(1, .acq_rel);
            if (n > 0 and std.mem.eql(u8, refresh_token, "refresh-0")) {
                _ = self.reused_r0.fetchAdd(1, .acq_rel);
                return error.RefreshRejected;
            }
            return .{
                .access_token = "access-r1",
                .refresh_token = "refresh-r1",
                .expires_in_seconds = 3600,
                .gateway_url = self.next_gateway,
            };
        }

        fn runSync(ctx: *anyopaque, _: Slug, refresh_token: []const u8, _: std.mem.Allocator) OAuthError!RefreshOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.runImpl(refresh_token);
        }

        fn runControlled(ctx: *anyopaque, _: Slug, refresh_token: []const u8, _: std.mem.Allocator, control: *RefreshControl) OAuthError!RefreshOutcome {
            const ptr: **@This() = @ptrCast(@alignCast(ctx));
            if (!control.markRequestSending()) return error.Aborted;
            return ptr.*.runImpl(refresh_token);
        }

        fn managedExchange(self: *@This()) Exchange {
            return .{
                .ctx = @ptrCast(self),
                .run = runSync,
                .run_controlled = runControlled,
                .clone_ctx = cloneCtx,
                .destroy_ctx = destroyCtx,
            };
        }

        fn syncExchange(self: *@This()) Exchange {
            return .{
                .ctx = @ptrCast(self),
                .run = runSync,
            };
        }
    };

    inline for ([_]bool{ true, false }) |managed| {
        var tmp_dir = std.testing.tmpDir(.{});
        defer tmp_dir.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try tmp_dir.dir.realPath(std.testing.io, &root_buf)];
        const oauth_dir = try std.fs.path.join(a, &.{ root, "oauth" });
        defer a.free(oauth_dir);
        const oauth_dir_z = try a.dupeZ(u8, oauth_dir);
        defer a.free(oauth_dir_z);
        const path = try std.fs.path.join(a, &.{ oauth_dir, "openai.json" });
        defer a.free(path);

        var session = try Session.init(a, Slug.lit("openai"), path);
        defer session.deinit();
        try session.importOutcome(.{
            .access_token = "access-0",
            .refresh_token = "refresh-0",
            .expires_in_seconds = 60,
        }, 1_000);

        _ = pfs.chmod(oauth_dir_z, 0o500);
        defer _ = pfs.chmod(oauth_dir_z, 0o700);

        var ex: RotatingEx = .{};
        const exchange = if (managed) ex.managedExchange() else ex.syncExchange();
        const tok1 = try session.accessToken(1_000, exchange);
        defer secureFree(a, tok1);
        try testing.expectEqualStrings("access-r1", tok1);
        try testing.expectEqual(@as(usize, 1), ex.calls.load(.acquire));
        try testing.expectEqual(@as(usize, 0), ex.reused_r0.load(.acquire));
        try testing.expect(session.hasPendingPersist());

        _ = pfs.chmod(oauth_dir_z, 0o700);

        const tok2 = try session.accessToken(1_000, exchange);
        defer secureFree(a, tok2);
        try testing.expectEqualStrings("access-r1", tok2);
        try testing.expectEqual(@as(usize, 1), ex.calls.load(.acquire));
        try testing.expectEqual(@as(usize, 0), ex.reused_r0.load(.acquire));
        try testing.expect(!session.hasPendingPersist());

        var reloaded = try Session.init(a, Slug.lit("openai"), path);
        defer reloaded.deinit();
        try testing.expect(try reloaded.load());
        const stored = reloaded.tokens orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("access-r1", stored.access_token);
        try testing.expectEqualStrings("refresh-r1", stored.refresh_token);
    }

    var gw_tmp = std.testing.tmpDir(.{});
    defer gw_tmp.cleanup();
    var gw_root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const gw_root = gw_root_buf[0..try gw_tmp.dir.realPath(std.testing.io, &gw_root_buf)];
    const gw_dir = try std.fs.path.join(a, &.{ gw_root, "oauth" });
    defer a.free(gw_dir);
    const gw_dir_z = try a.dupeZ(u8, gw_dir);
    defer a.free(gw_dir_z);
    const gw_path = try std.fs.path.join(a, &.{ gw_dir, "metask.json" });
    defer a.free(gw_path);

    var gw_session = try Session.init(a, Slug.lit("metask"), gw_path);
    defer gw_session.deinit();
    try gw_session.importOutcome(.{
        .access_token = "access-0",
        .refresh_token = "refresh-0",
        .expires_in_seconds = 60,
        .gateway_url = "https://gw-old.example",
    }, 1_000);

    _ = pfs.chmod(gw_dir_z, 0o500);
    defer _ = pfs.chmod(gw_dir_z, 0o700);

    var gw_ex = RotatingEx{ .next_gateway = "https://gw-new.example" };
    try testing.expectError(error.PersistFailed, gw_session.accessToken(1_000, gw_ex.managedExchange()));
    try testing.expectEqual(@as(usize, 1), gw_ex.calls.load(.acquire));
    try testing.expectEqual(@as(usize, 0), gw_ex.reused_r0.load(.acquire));
    try testing.expect(gw_session.hasPendingPersist());
    try testing.expect(gw_session.statusSnapshot().expires_at == null);

    try testing.expectError(error.PersistFailed, gw_session.accessToken(1_000, gw_ex.managedExchange()));
    try testing.expectEqual(@as(usize, 1), gw_ex.calls.load(.acquire));
    try testing.expectEqual(@as(usize, 0), gw_ex.reused_r0.load(.acquire));

    _ = pfs.chmod(gw_dir_z, 0o700);
    try testing.expectError(error.GatewayChanged, gw_session.accessToken(1_000, gw_ex.managedExchange()));
    try testing.expectEqual(@as(usize, 1), gw_ex.calls.load(.acquire));
    try testing.expect(!gw_session.hasPendingPersist());

    var gw_verify = try Session.init(a, Slug.lit("metask"), gw_path);
    defer gw_verify.deinit();
    try testing.expect(try gw_verify.load());
    const gw_stored = gw_verify.tokens orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("refresh-r1", gw_stored.refresh_token);
    try testing.expectEqualStrings("https://gw-new.example", gw_stored.gateway_url orelse "");
}

test "flushDirtyPersist does not resurrect deleted credentials after logout" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;

    const SimpleEx = struct {
        calls: std.atomic.Value(usize) = .init(0),
        next_gateway: ?[]const u8 = null,

        fn run(ctx: *anyopaque, _: Slug, _: []const u8, _: std.mem.Allocator) OAuthError!RefreshOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.calls.fetchAdd(1, .acq_rel);
            return .{
                .access_token = "access-r1",
                .refresh_token = "refresh-r1",
                .expires_in_seconds = 3600,
                .gateway_url = self.next_gateway,
            };
        }

        fn exchange(self: *@This()) Exchange {
            return .{ .ctx = @ptrCast(self), .run = run };
        }
    };

    inline for ([_]bool{ false, true }) |change_gateway| {
        var tmp_dir = std.testing.tmpDir(.{});
        defer tmp_dir.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try tmp_dir.dir.realPath(std.testing.io, &root_buf)];
        const oauth_dir = try std.fs.path.join(a, &.{ root, "oauth" });
        defer a.free(oauth_dir);
        const oauth_dir_z = try a.dupeZ(u8, oauth_dir);
        defer a.free(oauth_dir_z);
        const path = try std.fs.path.join(a, &.{ oauth_dir, "metask.json" });
        defer a.free(path);
        const path_z = try a.dupeZ(u8, path);
        defer a.free(path_z);

        var session = try Session.init(a, Slug.lit("metask"), path);
        defer session.deinit();
        try session.importOutcome(.{
            .access_token = "access-0",
            .refresh_token = "refresh-0",
            .expires_in_seconds = 60,
            .gateway_url = "https://gw-old.example",
        }, 1_000);

        _ = pfs.chmod(oauth_dir_z, 0o500);
        defer _ = pfs.chmod(oauth_dir_z, 0o700);

        var ex = SimpleEx{ .next_gateway = if (change_gateway) "https://gw-new.example" else "https://gw-old.example" };
        if (change_gateway) {
            try testing.expectError(error.PersistFailed, session.accessToken(1_000, ex.exchange()));
        } else {
            const tok = try session.accessToken(1_000, ex.exchange());
            secureFree(a, tok);
        }
        try testing.expect(session.hasPendingPersist());
        try testing.expectEqual(@as(usize, 1), ex.calls.load(.acquire));

        _ = pfs.chmod(oauth_dir_z, 0o700);
        try pfs.unlinkPath(path_z);
        try testing.expect(!pfs.exists(path_z));

        try testing.expectError(error.NoTokens, session.replacementAccessTokenAbortable(1_000, ex.exchange(), "access-0", null));
        try testing.expect(!pfs.exists(path_z));
        try testing.expect(!session.hasPendingPersist());
        try testing.expect(session.tokens == null);
        try testing.expectEqual(@as(usize, 1), ex.calls.load(.acquire));
    }
}

test "flushDirtyPersist does not overwrite newer R2 on same gateway with expiring access or different gateway, and refuses unreadable disk" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;

    const SimpleEx = struct {
        calls: std.atomic.Value(usize) = .init(0),
        last_refresh: [64]u8 = undefined,
        last_refresh_len: usize = 0,

        fn run(ctx: *anyopaque, _: Slug, refresh_token: []const u8, _: std.mem.Allocator) OAuthError!RefreshOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.calls.fetchAdd(1, .acq_rel);
            const n = @min(refresh_token.len, self.last_refresh.len);
            @memcpy(self.last_refresh[0..n], refresh_token[0..n]);
            self.last_refresh_len = n;
            return .{
                .access_token = "access-r1",
                .refresh_token = "refresh-r1",
                .expires_in_seconds = 3600,
                .gateway_url = "https://gw-a.example",
            };
        }

        fn exchange(self: *@This()) Exchange {
            return .{ .ctx = @ptrCast(self), .run = run };
        }
    };

    {
        var tmp_dir = std.testing.tmpDir(.{});
        defer tmp_dir.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try tmp_dir.dir.realPath(std.testing.io, &root_buf)];
        const oauth_dir = try std.fs.path.join(a, &.{ root, "oauth" });
        defer a.free(oauth_dir);
        const oauth_dir_z = try a.dupeZ(u8, oauth_dir);
        defer a.free(oauth_dir_z);
        const path = try std.fs.path.join(a, &.{ oauth_dir, "metask.json" });
        defer a.free(path);

        var session = try Session.init(a, Slug.lit("metask"), path);
        defer session.deinit();
        try session.importOutcome(.{
            .access_token = "access-0",
            .refresh_token = "refresh-0",
            .expires_in_seconds = 60,
            .gateway_url = "https://gw-a.example",
        }, 1_000);

        _ = pfs.chmod(oauth_dir_z, 0o500);
        defer _ = pfs.chmod(oauth_dir_z, 0o700);

        var ex: SimpleEx = .{};
        const tok = try session.accessToken(1_000, ex.exchange());
        secureFree(a, tok);
        try testing.expect(session.hasPendingPersist());
        try testing.expectEqual(@as(usize, 1), ex.calls.load(.acquire));

        _ = pfs.chmod(oauth_dir_z, 0o700);

        var other = try Session.init(a, Slug.lit("metask"), path);
        defer other.deinit();
        try other.importOutcome(.{
            .access_token = "access-r2-expiring",
            .refresh_token = "refresh-r2",
            .expires_in_seconds = 60,
            .gateway_url = "https://gw-a.example",
        }, 1_000);

        try session.flushDirtyPersist(null);
        try testing.expect(!session.hasPendingPersist());
        const adopted = session.tokens orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("refresh-r2", adopted.refresh_token);
        try testing.expectEqualStrings("access-r2-expiring", adopted.access_token);

        var verify = try Session.init(a, Slug.lit("metask"), path);
        defer verify.deinit();
        try testing.expect(try verify.load());
        const on_disk = verify.tokens orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("refresh-r2", on_disk.refresh_token);
        try testing.expectEqualStrings("access-r2-expiring", on_disk.access_token);
    }

    {
        var tmp_dir = std.testing.tmpDir(.{});
        defer tmp_dir.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try tmp_dir.dir.realPath(std.testing.io, &root_buf)];
        const oauth_dir = try std.fs.path.join(a, &.{ root, "oauth" });
        defer a.free(oauth_dir);
        const oauth_dir_z = try a.dupeZ(u8, oauth_dir);
        defer a.free(oauth_dir_z);
        const path = try std.fs.path.join(a, &.{ oauth_dir, "metask.json" });
        defer a.free(path);

        var session = try Session.init(a, Slug.lit("metask"), path);
        defer session.deinit();
        try session.importOutcome(.{
            .access_token = "access-0",
            .refresh_token = "refresh-0",
            .expires_in_seconds = 60,
            .gateway_url = "https://gw-a.example",
        }, 1_000);

        _ = pfs.chmod(oauth_dir_z, 0o500);
        defer _ = pfs.chmod(oauth_dir_z, 0o700);

        var ex: SimpleEx = .{};
        const tok = try session.accessToken(1_000, ex.exchange());
        secureFree(a, tok);
        try testing.expect(session.hasPendingPersist());

        _ = pfs.chmod(oauth_dir_z, 0o700);

        var other = try Session.init(a, Slug.lit("metask"), path);
        defer other.deinit();
        try other.importOutcome(.{
            .access_token = "access-r2-other",
            .refresh_token = "refresh-r2-other",
            .expires_in_seconds = 3600,
            .gateway_url = "https://gw-b.example",
        }, 1_000);

        try testing.expectError(error.GatewayChanged, session.accessToken(1_000, ex.exchange()));
        try testing.expect(!session.hasPendingPersist());
        try testing.expect(session.tokens == null);
        try testing.expectEqual(@as(usize, 1), ex.calls.load(.acquire));

        var verify = try Session.init(a, Slug.lit("metask"), path);
        defer verify.deinit();
        try testing.expect(try verify.load());
        const on_disk = verify.tokens orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("refresh-r2-other", on_disk.refresh_token);
        try testing.expectEqualStrings("https://gw-b.example", on_disk.gateway_url orelse "");
    }

    {
        var tmp_dir = std.testing.tmpDir(.{});
        defer tmp_dir.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try tmp_dir.dir.realPath(std.testing.io, &root_buf)];
        const oauth_dir = try std.fs.path.join(a, &.{ root, "oauth" });
        defer a.free(oauth_dir);
        const oauth_dir_z = try a.dupeZ(u8, oauth_dir);
        defer a.free(oauth_dir_z);
        const path = try std.fs.path.join(a, &.{ oauth_dir, "metask.json" });
        defer a.free(path);
        const path_z = try a.dupeZ(u8, path);
        defer a.free(path_z);

        var session = try Session.init(a, Slug.lit("metask"), path);
        defer session.deinit();
        try session.importOutcome(.{
            .access_token = "access-0",
            .refresh_token = "refresh-0",
            .expires_in_seconds = 60,
            .gateway_url = "https://gw-a.example",
        }, 1_000);

        _ = pfs.chmod(oauth_dir_z, 0o500);
        defer _ = pfs.chmod(oauth_dir_z, 0o700);

        var ex: SimpleEx = .{};
        const tok = try session.accessToken(1_000, ex.exchange());
        secureFree(a, tok);
        try testing.expect(session.hasPendingPersist());

        _ = pfs.chmod(oauth_dir_z, 0o700);
        _ = pfs.chmod(path_z, 0o000);
        defer _ = pfs.chmod(path_z, 0o600);

        try testing.expectError(error.PersistFailed, session.flushDirtyPersist(null));
        try testing.expect(session.hasPendingPersist());

        _ = pfs.chmod(path_z, 0o600);
        try session.flushDirtyPersist(null);
        try testing.expect(!session.hasPendingPersist());

        var verify = try Session.init(a, Slug.lit("metask"), path);
        defer verify.deinit();
        try testing.expect(try verify.load());
        const on_disk = verify.tokens orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("refresh-r1", on_disk.refresh_token);
    }
}

test "pending_persist_tokens flush failure on PersistFailed and OutOfMemory blocks replacement and refreshIssued" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;

    const ToggleAllocator = struct {
        backing: std.mem.Allocator,
        fail_next: bool = false,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = alloc,
                    .resize = resize,
                    .remap = remap,
                    .free = free,
                },
            };
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail_next) return null;
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }

        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail_next and new_len > memory.len) return false;
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail_next and new_len > memory.len) return null;
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };

    const GwSwitchEx = struct {
        calls: std.atomic.Value(usize) = .init(0),

        fn run(ctx: *anyopaque, _: Slug, _: []const u8, _: std.mem.Allocator) OAuthError!RefreshOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.calls.fetchAdd(1, .acq_rel);
            return .{
                .access_token = "access-r1-newgw",
                .refresh_token = "refresh-r1-newgw",
                .expires_in_seconds = 3600,
                .gateway_url = "https://gw-new.example",
            };
        }

        fn exchange(self: *@This()) Exchange {
            return .{ .ctx = @ptrCast(self), .run = run };
        }
    };

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp_dir.dir.realPath(std.testing.io, &root_buf)];
    const oauth_dir = try std.fs.path.join(a, &.{ root, "oauth" });
    defer a.free(oauth_dir);
    const oauth_dir_z = try a.dupeZ(u8, oauth_dir);
    defer a.free(oauth_dir_z);
    const path = try std.fs.path.join(a, &.{ oauth_dir, "metask.json" });
    defer a.free(path);

    var toggle = ToggleAllocator{ .backing = a };
    var session = try Session.init(toggle.allocator(), Slug.lit("metask"), path);
    defer {
        toggle.fail_next = false;
        session.deinit();
    }
    try session.importOutcome(.{
        .access_token = "access-0",
        .refresh_token = "refresh-0",
        .expires_in_seconds = 60,
        .gateway_url = "https://gw-old.example",
    }, 1_000);

    _ = pfs.chmod(oauth_dir_z, 0o500);
    defer _ = pfs.chmod(oauth_dir_z, 0o700);

    var ex: GwSwitchEx = .{};
    try testing.expectError(error.PersistFailed, session.accessToken(1_000, ex.exchange()));
    try testing.expect(session.hasPendingPersist());
    try testing.expect(session.tokens == null);
    try testing.expectEqual(@as(usize, 1), ex.calls.load(.acquire));

    try testing.expectError(error.PersistFailed, session.replacementAccessTokenAbortable(1_000, ex.exchange(), "access-0", null));
    try testing.expectError(error.PersistFailed, session.refreshIssuedAbortable(1_000, ex.exchange(), "access-0", null));

    _ = pfs.chmod(oauth_dir_z, 0o700);
    toggle.fail_next = true;
    try testing.expectError(error.OutOfMemory, session.replacementAccessTokenAbortable(1_000, ex.exchange(), "access-0", null));
    try testing.expectError(error.OutOfMemory, session.refreshIssuedAbortable(1_000, ex.exchange(), "access-0", null));
    try testing.expect(session.hasPendingPersist());

    toggle.fail_next = false;
    try testing.expectError(error.GatewayChanged, session.replacementAccessTokenAbortable(1_000, ex.exchange(), "access-0", null));
    try testing.expect(!session.hasPendingPersist());
    try testing.expectEqual(@as(usize, 1), ex.calls.load(.acquire));

    var verify = try Session.init(a, Slug.lit("metask"), path);
    defer verify.deinit();
    try testing.expect(try verify.load());
    const on_disk = verify.tokens orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("refresh-r1-newgw", on_disk.refresh_token);
    try testing.expectEqualStrings("https://gw-new.example", on_disk.gateway_url orelse "");
}

test "managed background refresh returns short-lived token once and renews it on next turn boundary" {
    const a = testing.allocator;

    const ShortThenLongEx = struct {
        calls: std.atomic.Value(usize) = .init(0),
        second_saw_short_refresh: std.atomic.Value(bool) = .init(false),

        fn cloneCtx(ctx: *anyopaque, allocator: std.mem.Allocator) OAuthError!*anyopaque {
            const ptr = allocator.create(*@This()) catch return error.OutOfMemory;
            ptr.* = @ptrCast(@alignCast(ctx));
            return @ptrCast(ptr);
        }

        fn destroyCtx(ctx: *anyopaque, allocator: std.mem.Allocator) void {
            const ptr: **@This() = @ptrCast(@alignCast(ctx));
            allocator.destroy(ptr);
        }

        fn runImpl(self: *@This(), refresh_token: []const u8) OAuthError!RefreshOutcome {
            const call = self.calls.fetchAdd(1, .acq_rel);
            if (call == 0) {
                return .{
                    .access_token = "access-short",
                    .refresh_token = "refresh-short",
                    .expires_in_seconds = 60,
                };
            }
            if (call == 1) {
                if (std.mem.eql(u8, refresh_token, "refresh-short")) {
                    self.second_saw_short_refresh.store(true, .release);
                }
                return .{
                    .access_token = "access-long",
                    .refresh_token = "refresh-long",
                    .expires_in_seconds = 3600,
                };
            }
            return error.RefreshFailed;
        }

        fn runSync(ctx: *anyopaque, _: Slug, refresh_token: []const u8, _: std.mem.Allocator) OAuthError!RefreshOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.runImpl(refresh_token);
        }

        fn runControlled(
            ctx: *anyopaque,
            _: Slug,
            refresh_token: []const u8,
            _: std.mem.Allocator,
            control: *RefreshControl,
        ) OAuthError!RefreshOutcome {
            const ptr: **@This() = @ptrCast(@alignCast(ctx));
            if (!control.markRequestSending()) return error.Aborted;
            return ptr.*.runImpl(refresh_token);
        }

        fn exchange(self: *@This()) Exchange {
            return .{
                .ctx = @ptrCast(self),
                .run = runSync,
                .run_controlled = runControlled,
                .clone_ctx = cloneCtx,
                .destroy_ctx = destroyCtx,
            };
        }
    };

    inline for ([_]bool{ false, true }) |via_replacement| {
        var tmp_dir = std.testing.tmpDir(.{});
        defer tmp_dir.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try tmp_dir.dir.realPath(std.testing.io, &root_buf)];
        const path = try std.fs.path.join(a, &.{ root, "oauth", "openai.json" });
        defer a.free(path);

        var session = try Session.init(a, Slug.lit("openai"), path);
        defer session.deinit();
        try session.importOutcome(.{
            .access_token = "access-0",
            .refresh_token = "refresh-0",
            .expires_in_seconds = 10,
        }, 1_000 - 3600);

        var ex: ShortThenLongEx = .{};
        const first = try session.accessToken(1_000, ex.exchange());
        defer secureFree(a, first);
        try testing.expectEqualStrings("access-short", first);
        try testing.expectEqual(@as(usize, 1), ex.calls.load(.acquire));

        const second = if (via_replacement)
            (try session.replacementAccessTokenAbortable(1_000, ex.exchange(), first, null)) orelse return error.TestUnexpectedResult
        else
            try session.accessToken(1_000, ex.exchange());
        defer secureFree(a, second);
        try testing.expectEqualStrings("access-long", second);
        try testing.expectEqual(@as(usize, 2), ex.calls.load(.acquire));
        try testing.expect(ex.second_saw_short_refresh.load(.acquire));

        if (try session.replacementAccessTokenAbortable(1_000, ex.exchange(), second, null)) |unexpected| {
            secureFree(a, unexpected);
            return error.TestUnexpectedResult;
        }
        try testing.expectEqual(@as(usize, 2), ex.calls.load(.acquire));
    }
}
