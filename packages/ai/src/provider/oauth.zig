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
const sync = @import("platform").sync;
const pfs = @import("platform").fs;
const ids = @import("ids.zig");
const profile_mod = @import("profile.zig");
const json_util = @import("metacodes-base").util.json;
const chatgpt_claims = @import("chatgpt_claims.zig");

pub const Slug = ids.Slug;

/// Refresh this many seconds before the server's expiry. A token that expires
/// mid-flight fails the request it was attached to, so the margin has to cover
/// a slow request rather than just clock skew.
pub const REFRESH_MARGIN_SECONDS: i64 = 120;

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

/// Caller-supplied token exchange. Returning an error must not leave partial
/// state: this module writes nothing until the exchange succeeds.
pub const ExchangeFn = *const fn (
    ctx: *anyopaque,
    provider_id: Slug,
    refresh_token: []const u8,
    arena: std.mem.Allocator,
) OAuthError!RefreshOutcome;

pub const Exchange = struct {
    ctx: *anyopaque,
    run: ExchangeFn,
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

    pub const Standing = enum { foreign, live, expiring, superseded };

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
        const dir = if (std.c.getenv("METACODES_OAUTH_DIR")) |raw|
            std.mem.span(raw)
        else blk: {
            if (state_root.len == 0) return error.NoHome;
            break :blk std.fs.path.join(allocator, &.{ state_root, "oauth" }) catch return error.OutOfMemory;
        };
        const owned_dir = std.c.getenv("METACODES_OAUTH_DIR") == null;
        defer if (owned_dir) allocator.free(dir);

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

    pub fn deinit(self: *Session) void {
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
        self.tokens = tokens;
        self.superseded_len = 0;
        self.superseded_next = 0;
        self.generation +%= 1;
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
        const text = readFile(self.allocator, self.path) catch return false;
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
        const text = readFile(self.allocator, self.path) catch {
            self.forget();
            return false;
        };
        defer secureFree(self.allocator, text);
        if (text.len == 0) {
            self.forget();
            return false;
        }
        const parsed = try parseStored(self.allocator, text);
        var tokens = parsed.tokens;
        self.adoptClientId(parsed.client_id);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.refreshing) {
            tokens.deinit(self.allocator);
            return true;
        }
        const continues = if (self.tokens) |current| std.mem.eql(u8, current.gateway_url orelse "", tokens.gateway_url orelse "") else false;
        if (continues) {
            self.installSuccessorLocked(tokens);
        } else {
            if (self.tokens) |*old| old.deinit(self.allocator);
            self.tokens = tokens;
            self.superseded_len = 0;
            self.superseded_next = 0;
        }
        self.generation +%= 1;
        return true;
    }

    fn forget(self: *Session) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.refreshing) return;
        if (self.tokens) |*old| old.deinit(self.allocator);
        self.tokens = null;
        self.superseded_len = 0;
        self.superseded_next = 0;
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
        return self.accessTokenInternal(now_seconds, exchange, false, null);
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
        return self.accessTokenInternal(now_seconds, exchange, true, null);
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
        return self.accessTokenInternal(now_seconds, exchange, true, stale_access_token);
    }

    pub fn replacementAccessToken(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
        current_access_token: []const u8,
    ) OAuthError!?[]u8 {
        const token = switch (self.standing(now_seconds, current_access_token)) {
            .foreign, .live => return null,
            .expiring => try self.accessTokenInternal(now_seconds, exchange, false, current_access_token),
            .superseded => try self.accessTokenInternal(now_seconds, exchange, false, null),
        };
        if (std.mem.eql(u8, token, current_access_token)) {
            secureFree(self.allocator, token);
            return null;
        }
        return token;
    }

    pub fn refreshIssued(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
        stale_access_token: []const u8,
    ) OAuthError![]u8 {
        if (self.standing(now_seconds, stale_access_token) == .foreign) return error.NoTokens;
        return self.refreshIfStale(now_seconds, exchange, stale_access_token);
    }

    fn accessTokenInternal(
        self: *Session,
        now_seconds: i64,
        exchange: Exchange,
        force_refresh: bool,
        stale_access_token: ?[]const u8,
    ) OAuthError![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        var must_refresh = force_refresh;
        while (true) {
            const current = self.tokens orelse return error.NoTokens;
            if (stale_access_token) |stale| if (!std.mem.eql(u8, current.access_token, stale)) {
                return self.allocator.dupe(u8, current.access_token) catch error.OutOfMemory;
            };
            if (!must_refresh and !current.isExpiredAt(now_seconds)) {
                return self.allocator.dupe(u8, current.access_token) catch error.OutOfMemory;
            }
            if (self.refreshing) {
                // Someone else is already exchanging. Wait for them rather than
                // starting a second exchange: with a rotating refresh token the
                // second one would present a token the server just killed.
                self.waited_count += 1;
                self.settled.wait(&self.mutex);
                // The in-flight refresh has settled, and its outcome is ours.
                // Retrying here would perform a second exchange against the
                // same refresh token — and for the failure that matters most,
                // `invalid_grant`, that token is already dead, so every waiter
                // would burn one more request to be told the same thing.
                // A *later* call still retries: only this cohort shares the
                // result.
                if (self.last_error) |err| return err;
                must_refresh = false;
                // Success, or a spurious wake: the loop re-checks. A fresh
                // token returns above; a still-running refresh waits again.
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

        // The exchange runs with the lock released: it is I/O, and holding a
        // lock across it would serialize every reader behind the network.
        self.mutex.unlock();
        const result = self.runExchange(refresh_token, exchange, now_seconds);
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

    /// Perform one exchange and install its result. Called with the lock *not*
    /// held; it takes the lock only to swap the tokens in.
    fn runExchange(
        self: *Session,
        refresh_token: []const u8,
        exchange: Exchange,
        now_seconds: i64,
    ) OAuthError!void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const lock = try self.lockStore();
        defer pfs.close(lock);
        var stored: ?TokenSet = null;
        defer if (stored) |*tokens| tokens.deinit(self.allocator);
        const text = readFile(self.allocator, self.path) catch return error.NoTokens;
        defer secureFree(self.allocator, text);
        const record = try parseStored(self.allocator, text);
        defer if (record.client_id) |id| self.allocator.free(id);
        const disk = record.tokens;
        stored = disk;
        const cached = self.tokens orelse return error.NoTokens;
        if (!std.mem.eql(u8, cached.gateway_url orelse "", disk.gateway_url orelse "")) return self.detachGateway();
        if ((!std.mem.eql(u8, disk.refresh_token, refresh_token) or !std.mem.eql(u8, disk.access_token, cached.access_token)) and
            !disk.isExpiredAt(now_seconds))
        {
            self.continueWith(disk);
            stored = null;
            return;
        }
        const outcome = try exchange.run(exchange.ctx, self.provider_id, disk.refresh_token, arena.allocator());

        var replacement = try own(self.allocator, outcome, disk.refresh_token, now_seconds, disk);
        errdefer replacement.deinit(self.allocator);

        // Persist *before* the new tokens become the live ones. A provider that
        // rotated has already invalidated the old refresh token, so a crash
        // after using it and before saving would lock the user out; writing
        // first means the worst case is a token that is saved but not yet in
        // memory, which the next load recovers.
        try self.persist(replacement);
        if (disk.gateway_url) |gateway| {
            if (!std.mem.eql(u8, gateway, replacement.gateway_url orelse "")) return self.detachGateway();
        }

        self.mutex.lock();
        defer self.mutex.unlock();
        self.exchange_count += 1;
        self.installSuccessorLocked(replacement);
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
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(self.allocator);
        renderStored(self.allocator, &buffer, tokens, self.client_id) catch return error.OutOfMemory;
        util_fs.writeAtomicPrivate(self.allocator, self.path, buffer.items) catch return error.PersistFailed;
    }

    fn lockStore(self: *const Session) OAuthError!pfs.Fd {
        return lockStoreFile(self.allocator, self.path);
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
    const fd = try pfs.openZ(path_z, .{ .ACCMODE = .RDONLY }, 0);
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
    /// Simulated network time, so the single-flight window is real rather than
    /// instantaneous.
    delay_ms: u64 = 0,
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
        const delay = self.delay_ms;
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
        if (delay > 0) sync.sleepMs(delay);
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

    // A real window, so the racers genuinely overlap.
    var fake = FakeExchange{ .delay_ms = 60 };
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
    try testing.expect(session.waited_count > 0);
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
