const std = @import("std");
const auth = @import("auth.zig");
const base = @import("metacodes-base");
const ai = @import("metacodes-ai");
const provider_oauth = ai.provider.oauth;
const Slug = ai.provider.ids.Slug;
const metask_oauth = ai.api.metask_oauth;
const oauth_exchange = ai.api.oauth_exchange;
const token_refresh = ai.api.token_refresh;
const TokenRenewal = ai.client.TokenRenewal;
const AbortSignal = base.util.abort.AbortSignal;

const allocator = std.heap.c_allocator;
const sync = @import("platform").sync;
const pfs = @import("platform").fs;

const SignIn = struct {
    gate: token_refresh.SessionBorrowGate = .{},
    session: ?provider_oauth.Session = null,
    store_path_override: ?[]const u8 = null,
    session_allocator: std.mem.Allocator = allocator,

    const BorrowOutcome = union(enum) {
        session: *provider_oauth.Session,
        no_stored_login,
        logged_out,
    };

    fn of(ctx: *anyopaque) *SignIn {
        return @ptrCast(@alignCast(ctx));
    }

    fn renewBeforeSend(ctx: *anyopaque, out: std.mem.Allocator, current_access_token: []const u8) anyerror!?[]u8 {
        return renewBeforeSendAbortable(ctx, out, current_access_token, null);
    }

    fn renewBeforeSendAbortable(ctx: *anyopaque, out: std.mem.Allocator, current_access_token: []const u8, abort: ?*const AbortSignal) anyerror!?[]u8 {
        if (abort) |signal| try signal.throwIfAborted();
        const self = of(ctx);
        const session = switch (try self.borrowStoredOutcome(abort)) {
            .session => |held| held,
            .no_stored_login => return null,
            .logged_out => return error.NoTokens,
        };
        defer self.gate.releaseBorrow();
        var site_buf: [1024]u8 = undefined;
        var exchange = try metaskExchange(&site_buf);
        const token = (try session.replacementAccessTokenAbortable(base.util.time.nowUnix(), exchange.exchange(), current_access_token, token_refresh.cancelCheck(abort))) orelse return null;
        defer provider_oauth.secureFree(self.session_allocator, token);
        return try out.dupe(u8, token);
    }

    fn refreshAfterExpiry(ctx: *anyopaque, out: std.mem.Allocator, stale_access_token: []const u8) anyerror![]u8 {
        return refreshAfterExpiryAbortable(ctx, out, stale_access_token, null);
    }

    fn refreshAfterExpiryAbortable(ctx: *anyopaque, out: std.mem.Allocator, stale_access_token: []const u8, abort: ?*const AbortSignal) anyerror![]u8 {
        if (abort) |signal| try signal.throwIfAborted();
        const self = of(ctx);
        const session = switch (try self.borrowStoredOutcome(abort)) {
            .session => |held| held,
            .no_stored_login, .logged_out => return error.NoTokens,
        };
        defer self.gate.releaseBorrow();
        var site_buf: [1024]u8 = undefined;
        var exchange = try metaskExchange(&site_buf);
        const token = try session.refreshIssuedAbortable(base.util.time.nowUnix(), exchange.exchange(), stale_access_token, token_refresh.cancelCheck(abort));
        defer provider_oauth.secureFree(self.session_allocator, token);
        return try out.dupe(u8, token);
    }

    fn openSession(self: *const SignIn) !provider_oauth.Session {
        if (self.store_path_override) |path| {
            return provider_oauth.Session.init(self.session_allocator, Slug.lit("metask"), path);
        }
        const root = try base.util.state_root.resolve();
        return provider_oauth.Session.initHome(self.session_allocator, root.path, Slug.lit("metask"));
    }

    fn borrowStoredOutcome(self: *SignIn, abort: ?*const AbortSignal) !BorrowOutcome {
        var probe = try self.openSession();
        defer probe.deinit();
        while (true) {
            try self.gate.borrowAbortable(abort);
            if (self.session) |*held| {
                if (std.mem.eql(u8, held.path, probe.path)) {
                    errdefer self.gate.releaseBorrow();
                    if (held.hasPendingPersist()) return .{ .session = held };
                    if (try held.reload()) return .{ .session = held };
                    const was_logged_out = held.wasLoggedOut();
                    self.gate.releaseBorrow();
                    return if (was_logged_out) .logged_out else .no_stored_login;
                }
            }
            self.gate.releaseBorrow();

            {
                self.gate.borrowForNotify();
                defer self.gate.releaseBorrow();
                if (self.session) |*held| {
                    if (!std.mem.eql(u8, held.path, probe.path)) held.beginShutdown();
                }
            }
            self.gate.lockExclusive();
            defer self.gate.unlockExclusive();
            const needs_replace = if (self.session) |*held| !std.mem.eql(u8, held.path, probe.path) else true;
            if (needs_replace) {
                const opened = try self.openSession();
                if (self.session) |*held| held.deinit();
                self.session = opened;
            }
        }
    }

    fn deinit(self: *SignIn) void {
        self.drain();
        self.gate.lockExclusive();
        defer self.gate.unlockExclusive();
        if (self.session) |*held| {
            held.deinit();
            self.session = null;
        }
    }

    fn notifyShutdown(self: *SignIn) void {
        self.gate.borrowForNotify();
        defer self.gate.releaseBorrow();
        if (self.session) |*held| held.beginShutdown();
    }

    fn drain(self: *SignIn) void {
        self.notifyShutdown();
        self.gate.lockExclusive();
        defer self.gate.unlockExclusive();
        if (self.session) |*held| held.drainBackground();
    }
};

fn metaskExchange(site_buf: []u8) !oauth_exchange.MetaskHttpExchange {
    return .{
        .allocator = allocator,
        .io = auth.processIo(),
        .token_url = try metask_oauth.tokenUrl(metask_oauth.siteUrl(), site_buf),
        .timeout_ms = oauth_exchange.EXCHANGE_TIMEOUT_MS,
    };
}

var sign_in: SignIn = .{};
var runtime_lifecycle_mutex: sync.Mutex = .{};
var active_runtime_count: usize = 0;

pub fn registerRuntime() void {
    runtime_lifecycle_mutex.lock();
    defer runtime_lifecycle_mutex.unlock();
    active_runtime_count += 1;
}

pub fn unregisterRuntime() void {
    runtime_lifecycle_mutex.lock();
    defer runtime_lifecycle_mutex.unlock();
    if (active_runtime_count == 0) return;
    active_runtime_count -= 1;
    if (active_runtime_count == 0) {
        sign_in.drain();
    }
}

pub fn activeRuntimeCountForTest() usize {
    runtime_lifecycle_mutex.lock();
    defer runtime_lifecycle_mutex.unlock();
    return active_runtime_count;
}

pub fn drain() void {
    sign_in.drain();
}

pub fn forRoute(base_url: ?[]const u8) TokenRenewal {
    const root = base.util.state_root.resolve() catch return .{};
    if (!metask_oauth.usesGateway(allocator, root.path, base_url)) return .{};
    return .{
        .before_send = .{
            .ctx = @ptrCast(&sign_in),
            .run = SignIn.renewBeforeSend,
            .run_abortable = SignIn.renewBeforeSendAbortable,
        },
        .after_token_expired = .{
            .ctx = @ptrCast(&sign_in),
            .run = SignIn.refreshAfterExpiry,
            .run_abortable = SignIn.refreshAfterExpiryAbortable,
        },
    };
}

fn seedPendingGatewayPersist(
    sign_in_slot: *SignIn,
    path: []const u8,
    dir_z: [:0]const u8,
) !void {
    const SwitchEx = struct {
        fn run(_: *anyopaque, _: Slug, _: []const u8, _: std.mem.Allocator) provider_oauth.OAuthError!provider_oauth.RefreshOutcome {
            return .{
                .access_token = "access-r1-newgw",
                .refresh_token = "refresh-r1-newgw",
                .expires_in_seconds = 3600,
                .gateway_url = "https://gw-new.example",
            };
        }
    };

    var session = try provider_oauth.Session.init(allocator, Slug.lit("metask"), path);
    errdefer session.deinit();
    try session.importOutcome(.{
        .access_token = "access-0",
        .refresh_token = "refresh-0",
        .expires_in_seconds = 60,
        .gateway_url = "https://gw-old.example",
    }, 1_000);

    _ = pfs.chmod(dir_z, 0o500);
    var dummy: u8 = 0;
    const exchange: provider_oauth.Exchange = .{ .ctx = @ptrCast(&dummy), .run = SwitchEx.run };
    try std.testing.expectError(error.PersistFailed, session.accessToken(1_000, exchange));
    try std.testing.expect(session.hasPendingPersist());
    try std.testing.expect(session.tokens == null);

    sign_in_slot.store_path_override = path;
    sign_in_slot.session = session;
}

test "SignIn pending_persist_tokens propagates PersistFailed when store is unwritable or unreadable" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;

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

    var local: SignIn = .{};
    defer local.deinit();
    defer _ = pfs.chmod(oauth_dir_z, 0o700);
    defer _ = pfs.chmod(path_z, 0o600);
    try seedPendingGatewayPersist(&local, path, oauth_dir_z);

    var refresh: token_refresh.TokenRefresh = .{};
    defer refresh.deinit(a);
    refresh.setRenewal(.{
        .ctx = @ptrCast(&local),
        .run = SignIn.renewBeforeSend,
        .run_abortable = SignIn.renewBeforeSendAbortable,
    });
    refresh.setAbortableRefreshCallback(&local, SignIn.refreshAfterExpiry, SignIn.refreshAfterExpiryAbortable);

    var credential: ai.api.credential_cell.Credential = .{ .fixed = "access-0" };
    var url: ?[]const u8 = "https://gw-old.example/v1/messages";
    var sig = AbortSignal.init();

    try std.testing.expectError(error.PersistFailed, SignIn.renewBeforeSendAbortable(@ptrCast(&local), a, "access-0", &sig));
    try std.testing.expectError(error.PersistFailed, refresh.renewBeforeSendAbortable(a, &credential, &url, &sig, "agentcore"));
    try std.testing.expectError(error.PersistFailed, SignIn.refreshAfterExpiryAbortable(@ptrCast(&local), a, "access-0", &sig));
    try std.testing.expectError(error.PersistFailed, refresh.refreshExpiredAbortable(a, &credential, &url, &sig));

    _ = pfs.chmod(oauth_dir_z, 0o700);
    _ = pfs.chmod(path_z, 0o000);

    try std.testing.expectError(error.PersistFailed, SignIn.renewBeforeSendAbortable(@ptrCast(&local), a, "access-0", &sig));
    try std.testing.expectError(error.PersistFailed, refresh.renewBeforeSendAbortable(a, &credential, &url, &sig, "agentcore"));
    try std.testing.expectError(error.PersistFailed, SignIn.refreshAfterExpiryAbortable(@ptrCast(&local), a, "access-0", &sig));
    try std.testing.expectError(error.PersistFailed, refresh.refreshExpiredAbortable(a, &credential, &url, &sig));
}

test "SignIn pending_persist_tokens clears memory without resurrecting deleted store after logout" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;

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

        var local: SignIn = .{};
        defer local.deinit();
        defer _ = pfs.chmod(oauth_dir_z, 0o700);
        try seedPendingGatewayPersist(&local, path, oauth_dir_z);

        _ = pfs.chmod(oauth_dir_z, 0o700);
        try pfs.unlinkPath(path_z);
        try std.testing.expect(!pfs.exists(path_z));

        var sig = AbortSignal.init();
        try std.testing.expectError(error.NoTokens, SignIn.renewBeforeSendAbortable(@ptrCast(&local), a, "access-0", &sig));
        try std.testing.expect(!pfs.exists(path_z));
        const held = if (local.session) |*s| s else return error.TestUnexpectedResult;
        try std.testing.expect(!held.hasPendingPersist());
        try std.testing.expect(held.tokens == null);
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

        var local: SignIn = .{};
        defer local.deinit();
        defer _ = pfs.chmod(oauth_dir_z, 0o700);
        try seedPendingGatewayPersist(&local, path, oauth_dir_z);

        _ = pfs.chmod(oauth_dir_z, 0o700);
        try pfs.unlinkPath(path_z);

        var refresh: token_refresh.TokenRefresh = .{};
        defer refresh.deinit(a);
        refresh.setRenewal(.{
            .ctx = @ptrCast(&local),
            .run = SignIn.renewBeforeSend,
            .run_abortable = SignIn.renewBeforeSendAbortable,
        });
        var credential: ai.api.credential_cell.Credential = .{ .fixed = "access-0" };
        var url: ?[]const u8 = "https://gw-old.example/v1/messages";
        var sig = AbortSignal.init();
        try std.testing.expectError(error.Unauthorized, refresh.renewBeforeSendAbortable(a, &credential, &url, &sig, "agentcore"));
        try std.testing.expect(!pfs.exists(path_z));
    }
}

test "SignIn without pending persist returns null when no Metask credentials file exists" {
    const a = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp_dir.dir.realPath(std.testing.io, &root_buf)];
    const missing_path = try std.fs.path.join(a, &.{ root, "oauth", "metask.json" });
    defer a.free(missing_path);

    var local: SignIn = .{ .store_path_override = missing_path };
    defer local.deinit();

    var sig = AbortSignal.init();
    const renewed = try SignIn.renewBeforeSendAbortable(@ptrCast(&local), a, "sk-static-key", &sig);
    try std.testing.expect(renewed == null);

    var refresh: token_refresh.TokenRefresh = .{};
    defer refresh.deinit(a);
    refresh.setRenewal(.{
        .ctx = @ptrCast(&local),
        .run = SignIn.renewBeforeSend,
        .run_abortable = SignIn.renewBeforeSendAbortable,
    });
    var credential: ai.api.credential_cell.Credential = .{ .fixed = "sk-static-key" };
    var url: ?[]const u8 = "https://api.example/v1/messages";
    try refresh.renewBeforeSendAbortable(a, &credential, &url, &sig, "agentcore");
    const live = credential.lendable() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("sk-static-key", live);
}

test "SignIn without pending persist propagates PersistFailed on unreadable store and OutOfMemory on reload failure" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;

    const CountdownFailAllocator = struct {
        backing: std.mem.Allocator,
        fail_after: ?usize = null,

        fn get(self: *@This()) std.mem.Allocator {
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

        fn shouldFail(self: *@This()) bool {
            const rem = self.fail_after orelse return false;
            if (rem == 0) return true;
            self.fail_after = rem - 1;
            return false;
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.shouldFail()) return null;
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }

        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (new_len > memory.len and self.shouldFail()) return false;
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (new_len > memory.len and self.shouldFail()) return null;
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp_dir.dir.realPath(std.testing.io, &root_buf)];
    const oauth_dir = try std.fs.path.join(a, &.{ root, "oauth" });
    defer a.free(oauth_dir);
    const path = try std.fs.path.join(a, &.{ oauth_dir, "metask.json" });
    defer a.free(path);
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);

    var seeder = try provider_oauth.Session.init(a, Slug.lit("metask"), path);
    defer seeder.deinit();
    try seeder.importOutcome(.{
        .access_token = "access-0",
        .refresh_token = "refresh-0",
        .expires_in_seconds = 3600,
        .gateway_url = "https://gw-old.example",
    }, base.util.time.nowUnix());

    var failing = CountdownFailAllocator{ .backing = a };
    var local: SignIn = .{
        .store_path_override = path,
        .session_allocator = failing.get(),
    };
    defer {
        failing.fail_after = null;
        local.deinit();
    }
    defer _ = pfs.chmod(path_z, 0o600);

    var refresh: token_refresh.TokenRefresh = .{};
    defer refresh.deinit(a);
    refresh.setRenewal(.{
        .ctx = @ptrCast(&local),
        .run = SignIn.renewBeforeSend,
        .run_abortable = SignIn.renewBeforeSendAbortable,
    });
    refresh.setAbortableRefreshCallback(&local, SignIn.refreshAfterExpiry, SignIn.refreshAfterExpiryAbortable);

    var credential: ai.api.credential_cell.Credential = .{ .fixed = "access-0" };
    var url: ?[]const u8 = "https://gw-old.example/v1/messages";
    var sig = AbortSignal.init();

    _ = pfs.chmod(path_z, 0o000);
    try std.testing.expectError(error.PersistFailed, SignIn.renewBeforeSendAbortable(@ptrCast(&local), a, "access-0", &sig));
    try std.testing.expectError(error.PersistFailed, refresh.renewBeforeSendAbortable(a, &credential, &url, &sig, "agentcore"));
    try std.testing.expectError(error.PersistFailed, SignIn.refreshAfterExpiryAbortable(@ptrCast(&local), a, "access-0", &sig));
    try std.testing.expectError(error.PersistFailed, refresh.refreshExpiredAbortable(a, &credential, &url, &sig));

    _ = pfs.chmod(path_z, 0o600);
    const ok_res = try SignIn.renewBeforeSendAbortable(@ptrCast(&local), a, "access-0", &sig);
    try std.testing.expect(ok_res == null);

    failing.fail_after = 1;
    try std.testing.expectError(error.OutOfMemory, SignIn.renewBeforeSendAbortable(@ptrCast(&local), a, "access-0", &sig));
    failing.fail_after = 1;
    try std.testing.expectError(error.PersistFailed, refresh.renewBeforeSendAbortable(a, &credential, &url, &sig, "agentcore"));
    failing.fail_after = 1;
    try std.testing.expectError(error.OutOfMemory, SignIn.refreshAfterExpiryAbortable(@ptrCast(&local), a, "access-0", &sig));
    failing.fail_after = 1;
    try std.testing.expectError(error.PersistFailed, refresh.refreshExpiredAbortable(a, &credential, &url, &sig));
}

test "SignIn after logout keeps rejecting repeated pre-send calls until new R2 login is written" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;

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

    var local: SignIn = .{};
    defer local.deinit();
    defer _ = pfs.chmod(oauth_dir_z, 0o700);
    try seedPendingGatewayPersist(&local, path, oauth_dir_z);

    _ = pfs.chmod(oauth_dir_z, 0o700);
    try pfs.unlinkPath(path_z);
    try std.testing.expect(!pfs.exists(path_z));

    var refresh: token_refresh.TokenRefresh = .{};
    defer refresh.deinit(a);
    refresh.setRenewal(.{
        .ctx = @ptrCast(&local),
        .run = SignIn.renewBeforeSend,
        .run_abortable = SignIn.renewBeforeSendAbortable,
    });
    var credential: ai.api.credential_cell.Credential = .{ .fixed = "access-0" };
    var url: ?[]const u8 = "https://gw-old.example/v1/messages";
    var sig = AbortSignal.init();

    try std.testing.expectError(error.Unauthorized, refresh.renewBeforeSendAbortable(a, &credential, &url, &sig, "agentcore"));
    try std.testing.expect(!pfs.exists(path_z));

    try std.testing.expectError(error.NoTokens, SignIn.renewBeforeSendAbortable(@ptrCast(&local), a, "access-0", &sig));
    try std.testing.expectError(error.Unauthorized, refresh.renewBeforeSendAbortable(a, &credential, &url, &sig, "agentcore"));
    try std.testing.expect(!pfs.exists(path_z));

    var relogin = try provider_oauth.Session.init(a, Slug.lit("metask"), path);
    defer relogin.deinit();
    try relogin.importOutcome(.{
        .access_token = "access-r2",
        .refresh_token = "refresh-r2",
        .expires_in_seconds = 3600,
        .gateway_url = "https://gw-old.example",
    }, base.util.time.nowUnix());

    const after_relogin = try SignIn.renewBeforeSendAbortable(@ptrCast(&local), a, "access-r2", &sig);
    try std.testing.expect(after_relogin == null);
    const held = if (local.session) |*s| s else return error.TestUnexpectedResult;
    try std.testing.expect(!held.wasLoggedOut());
    const recovered = held.tokens orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("refresh-r2", recovered.refresh_token);
    try std.testing.expectEqualStrings("access-r2", recovered.access_token);
}
