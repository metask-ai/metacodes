const std = @import("std");
const sync = @import("platform").sync;
const log = @import("metacodes-base").util.log;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const util_time = @import("metacodes-base").util.time;
const Credential = @import("credential_cell.zig").Credential;
const Cell = @import("credential_cell.zig").Cell;
const provider_oauth = @import("../provider/oauth.zig");

pub fn cancelCheck(abort: ?*const AbortSignal) ?provider_oauth.CancelCheck {
    const signal = abort orelse return null;
    return .{ .ctx = @ptrCast(signal), .isCanceledFn = abortSignalIsCanceled };
}

fn abortSignalIsCanceled(ctx: *const anyopaque) bool {
    const signal: *const AbortSignal = @ptrCast(@alignCast(ctx));
    return signal.isAborted();
}

pub const RefreshFn = *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, stale_access_token: []const u8) anyerror![]u8;
pub const AbortableRefreshFn = *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, stale_access_token: []const u8, abort: ?*const AbortSignal) anyerror![]u8;
pub const PreSendRenewFn = *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, current_access_token: []const u8) anyerror!?[]u8;
pub const AbortablePreSendRenewFn = *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, current_access_token: []const u8, abort: ?*const AbortSignal) anyerror!?[]u8;
pub const PreSendRenewal = struct {
    ctx: *anyopaque,
    run: PreSendRenewFn,
    run_abortable: ?AbortablePreSendRenewFn = null,
};

pub const AbortableMutex = struct {
    mutex: sync.Mutex = .{},
    cond: sync.Condition = .{},
    locked: bool = false,

    pub fn lock(self: *AbortableMutex) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.locked) self.cond.wait(&self.mutex);
        self.locked = true;
    }

    pub fn lockAbortable(self: *AbortableMutex, abort: ?*const AbortSignal) error{Aborted}!void {
        const signal = abort orelse {
            self.lock();
            return;
        };
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            if (signal.isAborted()) return error.Aborted;
            if (!self.locked) {
                self.locked = true;
                return;
            }
            _ = self.cond.timedWait(&self.mutex, 20 * std.time.ns_per_ms);
        }
    }

    pub fn unlock(self: *AbortableMutex) void {
        self.mutex.lock();
        self.locked = false;
        self.cond.broadcast();
        self.mutex.unlock();
    }
};

pub const SessionBorrowGate = struct {
    mutex: sync.Mutex = .{},
    cond: sync.Condition = .{},
    readers: usize = 0,
    writer: bool = false,
    waiting_writers: usize = 0,

    pub fn borrowAbortable(self: *SessionBorrowGate, abort: ?*const AbortSignal) error{Aborted}!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (abort) |signal| {
            while (true) {
                if (signal.isAborted()) return error.Aborted;
                if (!self.writer and self.waiting_writers == 0) {
                    self.readers += 1;
                    return;
                }
                _ = self.cond.timedWait(&self.mutex, 20 * std.time.ns_per_ms);
            }
        }
        while (self.writer or self.waiting_writers > 0) self.cond.wait(&self.mutex);
        self.readers += 1;
    }

    pub fn borrowForNotify(self: *SessionBorrowGate) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.writer) self.cond.wait(&self.mutex);
        self.readers += 1;
    }

    pub fn releaseBorrow(self: *SessionBorrowGate) void {
        self.mutex.lock();
        self.readers -= 1;
        if (self.readers == 0) self.cond.broadcast();
        self.mutex.unlock();
    }

    pub fn lockExclusive(self: *SessionBorrowGate) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.waiting_writers += 1;
        defer self.waiting_writers -= 1;
        while (self.writer or self.readers > 0) self.cond.wait(&self.mutex);
        self.writer = true;
    }

    pub fn unlockExclusive(self: *SessionBorrowGate) void {
        self.mutex.lock();
        self.writer = false;
        self.cond.broadcast();
        self.mutex.unlock();
    }
};

pub const TokenRefresh = struct {
    refresh_ctx: ?*anyopaque = null,
    refresh_fn: ?RefreshFn = null,
    refresh_abortable_fn: ?AbortableRefreshFn = null,
    pre_send_renewal: ?PreSendRenewal = null,
    token_owned: ?[]u8 = null,
    token_history: std.ArrayList([]u8) = .empty,
    mutex: sync.Mutex = .{},

    pub fn deinit(self: *TokenRefresh, allocator: std.mem.Allocator) void {
        if (self.token_owned) |token| secureFree(allocator, token);
        for (self.token_history.items) |token| secureFree(allocator, token);
        self.token_history.deinit(allocator);
    }

    pub fn setRefreshCallback(self: *TokenRefresh, ctx: *anyopaque, callback: RefreshFn) void {
        self.refresh_ctx = ctx;
        self.refresh_fn = callback;
        self.refresh_abortable_fn = null;
    }

    pub fn setAbortableRefreshCallback(self: *TokenRefresh, ctx: *anyopaque, callback: RefreshFn, abortable: ?AbortableRefreshFn) void {
        self.refresh_ctx = ctx;
        self.refresh_fn = callback;
        self.refresh_abortable_fn = abortable;
    }

    pub fn disarm(self: *TokenRefresh) void {
        self.refresh_fn = null;
        self.refresh_abortable_fn = null;
        self.refresh_ctx = null;
    }

    pub fn setRenewal(self: *TokenRefresh, renewal: ?PreSendRenewal) void {
        self.pre_send_renewal = renewal;
    }

    pub fn renewBeforeSend(self: *TokenRefresh, allocator: std.mem.Allocator, credential: *Credential, base_url: anytype, comptime module: []const u8) void {
        self.renewBeforeSendAbortable(allocator, credential, base_url, null, module) catch {};
    }

    pub fn renewBeforeSendAbortable(
        self: *TokenRefresh,
        allocator: std.mem.Allocator,
        credential: *Credential,
        base_url: anytype,
        abort: ?*const AbortSignal,
        comptime module: []const u8,
    ) error{ Aborted, PersistFailed, Unauthorized }!void {
        if (abort) |signal| try signal.throwIfAborted();
        const renewal = self.pre_send_renewal orelse return;
        if (credential.* == .replaceable) return renewCellBeforeSendAbortable(renewal, allocator, credential.replaceable, base_url, abort, module);
        const current = credential.lendable() orelse return;
        const sent_to = route(base_url);
        const token = (runPreSendRenewal(renewal, allocator, current, abort) catch |err| {
            if (err == error.Aborted) return error.Aborted;
            if (err == error.NoTokens) return error.Unauthorized;
            if (err == error.PersistFailed or err == error.OutOfMemory or err == error.GatewayChanged) return error.PersistFailed;
            if (abort) |signal| if (signal.isAborted()) return error.Aborted;
            log.warn(module, "access token not renewed before sending ({s}); sending the current one", .{@errorName(err)});
            return;
        }) orelse {
            if (abort) |signal| try signal.throwIfAborted();
            return;
        };
        self.mutex.lock();
        defer self.mutex.unlock();
        const live = credential.lendable();
        if (live == null or live.?.ptr != current.ptr or live.?.len != current.len or !std.mem.eql(u8, sent_to, route(base_url))) {
            secureFree(allocator, token);
            if (abort) |signal| try signal.throwIfAborted();
            return;
        }
        self.installLocked(allocator, credential, token) catch secureFree(allocator, token);
        if (abort) |signal| try signal.throwIfAborted();
    }

    pub fn refreshExpired(self: *TokenRefresh, allocator: std.mem.Allocator, credential: *Credential, base_url: anytype) error{Unauthorized}!void {
        self.refreshExpiredAbortable(allocator, credential, base_url, null) catch |err| switch (err) {
            error.Unauthorized => return error.Unauthorized,
            error.PersistFailed => return error.Unauthorized,
            error.Aborted => unreachable,
        };
    }

    pub fn refreshExpiredAbortable(
        self: *TokenRefresh,
        allocator: std.mem.Allocator,
        credential: *Credential,
        base_url: anytype,
        abort: ?*const AbortSignal,
    ) error{ Unauthorized, Aborted, PersistFailed }!void {
        if (abort) |signal| try signal.throwIfAborted();
        const callback = self.refresh_fn orelse return error.Unauthorized;
        const ctx = self.refresh_ctx orelse return error.Unauthorized;
        if (credential.* == .replaceable) return self.refreshExpiredCellAbortable(allocator, credential.replaceable, base_url, callback, self.refresh_abortable_fn, ctx, abort);
        const stale = credential.lendable() orelse return error.Unauthorized;
        const sent_to = route(base_url);
        const token = runRefreshCallback(ctx, callback, self.refresh_abortable_fn, allocator, stale, abort) catch |err| {
            if (err == error.Aborted) return error.Aborted;
            if (err == error.PersistFailed or err == error.OutOfMemory) return error.PersistFailed;
            if (abort) |signal| if (signal.isAborted()) return error.Aborted;
            return error.Unauthorized;
        };
        if (self.refresh_fn == null or !std.mem.eql(u8, sent_to, route(base_url))) {
            secureFree(allocator, token);
            if (abort) |signal| try signal.throwIfAborted();
            return error.Unauthorized;
        }
        self.mutex.lock();
        defer self.mutex.unlock();
        self.installLocked(allocator, credential, token) catch {
            secureFree(allocator, token);
            if (abort) |signal| try signal.throwIfAborted();
            return error.Unauthorized;
        };
        if (abort) |signal| try signal.throwIfAborted();
    }

    fn renewCellBeforeSendAbortable(
        renewal: PreSendRenewal,
        allocator: std.mem.Allocator,
        cell: *Cell,
        base_url: anytype,
        abort: ?*const AbortSignal,
        comptime module: []const u8,
    ) error{ Aborted, PersistFailed, Unauthorized }!void {
        var current = cell.snapshot(allocator) catch return;
        defer current.erase();
        const sent_to = route(base_url);
        const token = (runPreSendRenewal(renewal, allocator, current.bytes, abort) catch |err| {
            if (err == error.Aborted) return error.Aborted;
            if (err == error.NoTokens) return error.Unauthorized;
            if (err == error.PersistFailed or err == error.OutOfMemory or err == error.GatewayChanged) return error.PersistFailed;
            if (abort) |signal| if (signal.isAborted()) return error.Aborted;
            log.warn(module, "access token not renewed before sending ({s}); sending the current one", .{@errorName(err)});
            return;
        }) orelse {
            if (abort) |signal| try signal.throwIfAborted();
            return;
        };
        defer secureFree(allocator, token);
        if (!std.mem.eql(u8, sent_to, route(base_url))) {
            if (abort) |signal| try signal.throwIfAborted();
            return;
        }
        _ = cell.replaceIfCurrent(current.generation, token) catch |err| {
            log.warn(module, "renewed access token not installed ({s}); sending the current one", .{@errorName(err)});
        };
        if (abort) |signal| try signal.throwIfAborted();
    }

    fn refreshExpiredCellAbortable(
        self: *TokenRefresh,
        allocator: std.mem.Allocator,
        cell: *Cell,
        base_url: anytype,
        callback: RefreshFn,
        abortable: ?AbortableRefreshFn,
        ctx: *anyopaque,
        abort: ?*const AbortSignal,
    ) error{ Unauthorized, Aborted, PersistFailed }!void {
        var stale = cell.snapshot(allocator) catch return error.Unauthorized;
        defer stale.erase();
        const sent_to = route(base_url);
        const token = runRefreshCallback(ctx, callback, abortable, allocator, stale.bytes, abort) catch |err| {
            if (err == error.Aborted) return error.Aborted;
            if (err == error.PersistFailed or err == error.OutOfMemory) return error.PersistFailed;
            if (abort) |signal| if (signal.isAborted()) return error.Aborted;
            return error.Unauthorized;
        };
        defer secureFree(allocator, token);
        if (self.refresh_fn == null or !std.mem.eql(u8, sent_to, route(base_url))) {
            if (abort) |signal| try signal.throwIfAborted();
            return error.Unauthorized;
        }
        _ = cell.replaceIfCurrent(stale.generation, token) catch {
            if (abort) |signal| try signal.throwIfAborted();
            return error.Unauthorized;
        };
        if (abort) |signal| try signal.throwIfAborted();
    }

    fn installLocked(self: *TokenRefresh, allocator: std.mem.Allocator, credential: *Credential, token: []u8) !void {
        if (self.token_owned) |old| try self.token_history.append(allocator, old);
        self.token_owned = token;
        credential.* = .{ .fixed = token };
    }
};

fn runPreSendRenewal(
    renewal: PreSendRenewal,
    allocator: std.mem.Allocator,
    current: []const u8,
    abort: ?*const AbortSignal,
) anyerror!?[]u8 {
    if (renewal.run_abortable) |run_fn| return run_fn(renewal.ctx, allocator, current, abort);
    return renewal.run(renewal.ctx, allocator, current);
}

fn runRefreshCallback(
    ctx: *anyopaque,
    callback: RefreshFn,
    abortable: ?AbortableRefreshFn,
    allocator: std.mem.Allocator,
    stale: []const u8,
    abort: ?*const AbortSignal,
) anyerror![]u8 {
    if (abortable) |run_fn| return run_fn(ctx, allocator, stale, abort);
    return callback(ctx, allocator, stale);
}

fn route(base_url: anytype) []const u8 {
    const value: ?[]const u8 = base_url.*;
    return value orelse "";
}

fn secureFree(allocator: std.mem.Allocator, token: []u8) void {
    @memset(token, 0);
    allocator.free(token);
}

const TestRenewal = struct {
    login: []const u8 = "login-token",
    fail: bool = false,
    moved_route: ?*?[]const u8 = null,
    moved_credential: ?*Credential = null,
    disarmed: ?*TokenRefresh = null,
    calls: usize = 0,

    fn renew(ctx: *anyopaque, allocator: std.mem.Allocator, current: []const u8) anyerror!?[]u8 {
        const self: *TestRenewal = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.fail) return error.RenewalFailed;
        if (current.ptr != self.login.ptr or current.len != self.login.len) return null;
        if (self.moved_route) |url| url.* = "https://other.example";
        if (self.moved_credential) |credential| credential.* = .{ .fixed = "other-token" };
        return try allocator.dupe(u8, "renewed-token");
    }

    fn refresh(ctx: *anyopaque, allocator: std.mem.Allocator, stale: []const u8) anyerror![]u8 {
        const self: *TestRenewal = @ptrCast(@alignCast(ctx));
        if (self.disarmed) |state| state.disarm();
        return (try renew(ctx, allocator, stale)) orelse error.UnexpectedToken;
    }
};

test "TokenRefresh renewal installs owned tokens and retains previous bytes until deinit" {
    var state: TokenRefresh = .{};
    defer state.deinit(std.testing.allocator);
    var hook: TestRenewal = .{};
    var credential: Credential = .{ .fixed = hook.login };
    var url: []const u8 = "https://gateway.example";
    state.setRenewal(.{ .ctx = &hook, .run = TestRenewal.renew });
    state.renewBeforeSend(std.testing.allocator, &credential, &url, "client");
    const first = credential.lendable().?;
    try std.testing.expectEqualStrings("renewed-token", first);
    hook.login = first;
    state.renewBeforeSend(std.testing.allocator, &credential, &url, "client");
    try std.testing.expectEqual(@as(usize, 1), state.token_history.items.len);
    try std.testing.expectEqualStrings("renewed-token", first);
    try std.testing.expect(first.ptr != credential.lendable().?.ptr);
}

test "TokenRefresh failed renewal sends the original credential" {
    var state: TokenRefresh = .{};
    defer state.deinit(std.testing.allocator);
    var hook: TestRenewal = .{ .fail = true };
    var credential: Credential = .{ .fixed = hook.login };
    var url: ?[]const u8 = null;
    state.setRenewal(.{ .ctx = &hook, .run = TestRenewal.renew });
    state.renewBeforeSend(std.testing.allocator, &credential, &url, "openai");
    try std.testing.expectEqual(hook.login.ptr, credential.lendable().?.ptr);
    try std.testing.expect(state.token_owned == null);
}

test "TokenRefresh renewal leaves a credential other than the login token alone" {
    var state: TokenRefresh = .{};
    defer state.deinit(std.testing.allocator);
    var hook: TestRenewal = .{};
    var copy: [11]u8 = undefined;
    @memcpy(&copy, hook.login);
    var credential: Credential = .{ .fixed = &copy };
    var url: ?[]const u8 = null;
    state.setRenewal(.{ .ctx = &hook, .run = TestRenewal.renew });
    state.renewBeforeSend(std.testing.allocator, &credential, &url, "openai");
    try std.testing.expectEqual(copy[0..].ptr, credential.lendable().?.ptr);
    try std.testing.expect(state.token_owned == null);
}

test "TokenRefresh discards renewal when the route or credential changes in the callback" {
    for ([_]bool{ false, true }) |change_route| {
        var state: TokenRefresh = .{};
        defer state.deinit(std.testing.allocator);
        var hook: TestRenewal = .{};
        var credential: Credential = .{ .fixed = hook.login };
        var url: ?[]const u8 = "https://gateway.example";
        if (change_route) hook.moved_route = &url else hook.moved_credential = &credential;
        state.setRenewal(.{ .ctx = &hook, .run = TestRenewal.renew });
        state.renewBeforeSend(std.testing.allocator, &credential, &url, "openai");
        try std.testing.expect(state.token_owned == null);
        try std.testing.expectEqualStrings(if (change_route) hook.login else "other-token", credential.lendable().?);
    }
}

test "TokenRefresh disarm and a route change prevent expired-token installation" {
    for ([_]bool{ false, true }) |change_route| {
        var state: TokenRefresh = .{};
        defer state.deinit(std.testing.allocator);
        var hook: TestRenewal = .{};
        var credential: Credential = .{ .fixed = hook.login };
        var url: ?[]const u8 = "https://gateway.example";
        if (change_route) hook.moved_route = &url else hook.disarmed = &state;
        state.setRefreshCallback(&hook, TestRenewal.refresh);
        try std.testing.expectError(error.Unauthorized, state.refreshExpired(std.testing.allocator, &credential, &url));
        try std.testing.expect(state.token_owned == null);
        try std.testing.expectEqual(hook.login.ptr, credential.lendable().?.ptr);
        state.disarm();
        const calls = hook.calls;
        try std.testing.expectError(error.Unauthorized, state.refreshExpired(std.testing.allocator, &credential, &url));
        try std.testing.expectEqual(calls, hook.calls);
    }
}

test "TokenRefresh expired-token refresh retains old tokens and maps callback failure" {
    var state: TokenRefresh = .{};
    defer state.deinit(std.testing.allocator);
    var hook: TestRenewal = .{};
    var credential: Credential = .{ .fixed = hook.login };
    var url: []const u8 = "https://gateway.example";
    state.setRefreshCallback(&hook, TestRenewal.refresh);
    try state.refreshExpired(std.testing.allocator, &credential, &url);
    const first = credential.lendable().?;
    hook.login = first;
    try state.refreshExpired(std.testing.allocator, &credential, &url);
    try std.testing.expectEqualStrings("renewed-token", first);
    try std.testing.expectEqual(@as(usize, 1), state.token_history.items.len);
    hook.fail = true;
    try std.testing.expectError(error.Unauthorized, state.refreshExpired(std.testing.allocator, &credential, &url));
}

const CellRenewal = struct {
    login: []const u8 = "login-token",
    cell: ?*Cell = null,
    seen: usize = 0,

    fn renew(ctx: *anyopaque, allocator: std.mem.Allocator, current: []const u8) anyerror!?[]u8 {
        const self: *CellRenewal = @ptrCast(@alignCast(ctx));
        self.seen += 1;
        if (!std.mem.eql(u8, current, self.login)) return null;
        if (self.cell) |cell| {
            var moved = try cell.prepare("host-key");
            _ = moved.publish();
        }
        return try allocator.dupe(u8, "renewed-token");
    }

    fn refresh(ctx: *anyopaque, allocator: std.mem.Allocator, stale: []const u8) anyerror![]u8 {
        return (try renew(ctx, allocator, stale)) orelse error.UnexpectedToken;
    }
};

test "TokenRefresh renews a replaceable credential in its cell, so every client reading the cell sends the renewed token" {
    const cell = try Cell.create(std.testing.allocator, "login-token");
    defer cell.destroy();
    var state: TokenRefresh = .{};
    defer state.deinit(std.testing.allocator);
    var hook: CellRenewal = .{};
    var credential: Credential = .{ .replaceable = cell };
    var url: ?[]const u8 = "https://gateway.example";
    state.setRenewal(.{ .ctx = &hook, .run = CellRenewal.renew });
    state.renewBeforeSend(std.testing.allocator, &credential, &url, "client");
    try std.testing.expect(cell.matches("renewed-token"));
    try std.testing.expect(credential == .replaceable);
    try std.testing.expect(state.token_owned == null);
    state.renewBeforeSend(std.testing.allocator, &credential, &url, "client");
    try std.testing.expect(cell.matches("renewed-token"));
    try std.testing.expectEqual(@as(usize, 2), hook.seen);
}

test "TokenRefresh leaves a cell holding another credential alone, and a replacement published during the renewal wins" {
    const cell = try Cell.create(std.testing.allocator, "host-key");
    defer cell.destroy();
    var state: TokenRefresh = .{};
    defer state.deinit(std.testing.allocator);
    var hook: CellRenewal = .{};
    var credential: Credential = .{ .replaceable = cell };
    var url: ?[]const u8 = null;
    state.setRenewal(.{ .ctx = &hook, .run = CellRenewal.renew });
    state.renewBeforeSend(std.testing.allocator, &credential, &url, "openai");
    try std.testing.expect(cell.matches("host-key"));

    var back = try cell.prepare("login-token");
    _ = back.publish();
    hook.cell = cell;
    state.renewBeforeSend(std.testing.allocator, &credential, &url, "openai");
    try std.testing.expect(cell.matches("host-key"));
}

test "TokenRefresh refreshes an expired replaceable credential in its cell; a newer replacement wins and a disarmed refresh installs nothing" {
    const cell = try Cell.create(std.testing.allocator, "login-token");
    defer cell.destroy();
    var state: TokenRefresh = .{};
    defer state.deinit(std.testing.allocator);
    var hook: CellRenewal = .{};
    var credential: Credential = .{ .replaceable = cell };
    var url: ?[]const u8 = "https://gateway.example";
    state.setRefreshCallback(&hook, CellRenewal.refresh);
    try state.refreshExpired(std.testing.allocator, &credential, &url);
    try std.testing.expect(cell.matches("renewed-token"));
    try std.testing.expectError(error.Unauthorized, state.refreshExpired(std.testing.allocator, &credential, &url));

    var back = try cell.prepare("login-token");
    _ = back.publish();
    hook.cell = cell;
    try state.refreshExpired(std.testing.allocator, &credential, &url);
    try std.testing.expect(cell.matches("host-key"));

    state.disarm();
    var again = try cell.prepare("login-token");
    _ = again.publish();
    try std.testing.expectError(error.Unauthorized, state.refreshExpired(std.testing.allocator, &credential, &url));
    try std.testing.expect(cell.matches("login-token"));
}

test "AbortableMutex returns Aborted promptly when a waiter is cancelled without unlocking the holder" {
    var gate: AbortableMutex = .{};
    gate.lock();
    defer gate.unlock();

    var abort = AbortSignal.init();
    const Waiter = struct {
        gate: *AbortableMutex,
        abort: *const AbortSignal,
        result: ?anyerror = null,
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            self.gate.lockAbortable(self.abort) catch |err| {
                self.result = err;
                return;
            };
            self.gate.unlock();
        }
    };
    var waiter = Waiter{ .gate = &gate, .abort = &abort };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    defer thread.join();

    util_time.sleepMs(50);
    const sent_ms = util_time.nowMs();
    abort.abort(.user_interrupt);
    while (!waiter.done.load(.acquire)) util_time.sleepMs(5);
    const elapsed = util_time.nowMs() - sent_ms;
    try std.testing.expect(elapsed < 500);
    try std.testing.expectEqual(@as(?anyerror, error.Aborted), waiter.result);
    try std.testing.expect(gate.locked);
}

test "TokenRefresh abortable renewal propagates Aborted, preserves completed rotation, and never turns refresh abort into Unauthorized" {
    const Hook = struct {
        calls: usize = 0,
        abort_on_call: ?*AbortSignal = null,
        return_aborted: bool = false,

        fn renewSync(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!?[]u8 {
            return error.ShouldNotCallSync;
        }

        fn renewAbortable(ctx: *anyopaque, allocator: std.mem.Allocator, _: []const u8, abort: ?*const AbortSignal) anyerror!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.return_aborted) return error.Aborted;
            if (self.abort_on_call) |sig| sig.abort(.user_interrupt);
            _ = abort;
            return try allocator.dupe(u8, "rotated-token");
        }

        fn refreshSync(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror![]u8 {
            return error.ShouldNotCallSync;
        }

        fn refreshAbortable(ctx: *anyopaque, allocator: std.mem.Allocator, _: []const u8, _: ?*const AbortSignal) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.return_aborted) return error.Aborted;
            return try allocator.dupe(u8, "refreshed-token");
        }
    };

    var state: TokenRefresh = .{};
    defer state.deinit(std.testing.allocator);
    var hook: Hook = .{};
    var credential: Credential = .{ .fixed = "initial-token" };
    var url: ?[]const u8 = "https://gateway.example";
    state.setRenewal(.{ .ctx = &hook, .run = Hook.renewSync, .run_abortable = Hook.renewAbortable });
    state.setAbortableRefreshCallback(&hook, Hook.refreshSync, Hook.refreshAbortable);

    var pre_aborted = AbortSignal.init();
    pre_aborted.abort(.user_interrupt);
    try std.testing.expectError(error.Aborted, state.renewBeforeSendAbortable(std.testing.allocator, &credential, &url, &pre_aborted, "client"));
    try std.testing.expectEqual(@as(usize, 0), hook.calls);

    var racing = AbortSignal.init();
    hook.abort_on_call = &racing;
    try std.testing.expectError(error.Aborted, state.renewBeforeSendAbortable(std.testing.allocator, &credential, &url, &racing, "client"));
    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    const installed = credential.lendable() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("rotated-token", installed);

    var refresh_sig = AbortSignal.init();
    hook.abort_on_call = null;
    hook.return_aborted = true;
    try std.testing.expectError(error.Aborted, state.refreshExpiredAbortable(std.testing.allocator, &credential, &url, &refresh_sig));
    try std.testing.expectEqual(@as(usize, 2), hook.calls);
}

test "SessionBorrowGate allows concurrent borrows, serializes exclusive writer, and aborts waiting borrowers promptly" {
    var gate: SessionBorrowGate = .{};
    try gate.borrowAbortable(null);
    try gate.borrowAbortable(null);
    gate.releaseBorrow();
    gate.releaseBorrow();

    gate.lockExclusive();
    defer gate.unlockExclusive();

    var abort = AbortSignal.init();
    const Waiter = struct {
        gate: *SessionBorrowGate,
        abort: *const AbortSignal,
        err: ?anyerror = null,
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            self.gate.borrowAbortable(self.abort) catch |err| {
                self.err = err;
                return;
            };
            self.gate.releaseBorrow();
        }
    };
    var waiter = Waiter{ .gate = &gate, .abort = &abort };
    var thread: ?std.Thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    defer if (thread) |t| {
        thread = null;
        abort.abort(.user_interrupt);
        t.join();
    };

    util_time.sleepMs(40);
    const sent = util_time.nowMs();
    abort.abort(.user_interrupt);
    while (!waiter.done.load(.acquire)) util_time.sleepMs(5);
    const elapsed = util_time.nowMs() - sent;
    if (thread) |t| {
        thread = null;
        t.join();
    }
    try std.testing.expect(elapsed < 300);
    try std.testing.expectEqual(@as(?anyerror, error.Aborted), waiter.err);
}

test "TokenRefresh abortable paths propagate PersistFailed, OutOfMemory, GatewayChanged, and NoTokens without swallowing or misclassifying" {
    const Hook = struct {
        err_to_return: anyerror = error.PersistFailed,

        fn renewSync(ctx: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.err_to_return;
        }
        fn renewAbortable(ctx: *anyopaque, _: std.mem.Allocator, _: []const u8, _: ?*const AbortSignal) anyerror!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.err_to_return;
        }
        fn refreshSync(ctx: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.err_to_return;
        }
        fn refreshAbortable(ctx: *anyopaque, _: std.mem.Allocator, _: []const u8, _: ?*const AbortSignal) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.err_to_return;
        }
    };

    var state: TokenRefresh = .{};
    defer state.deinit(std.testing.allocator);
    var hook: Hook = .{};
    var credential: Credential = .{ .fixed = "initial-token" };
    var url: ?[]const u8 = "https://gateway.example";
    var sig = AbortSignal.init();
    state.setRenewal(.{ .ctx = &hook, .run = Hook.renewSync, .run_abortable = Hook.renewAbortable });
    state.setAbortableRefreshCallback(&hook, Hook.refreshSync, Hook.refreshAbortable);

    const cell = try Cell.create(std.testing.allocator, "initial-token");
    defer cell.destroy();
    var cell_cred: Credential = .{ .replaceable = cell };

    for ([_]anyerror{ error.PersistFailed, error.OutOfMemory }) |injected| {
        hook.err_to_return = injected;
        try std.testing.expectError(error.PersistFailed, state.renewBeforeSendAbortable(std.testing.allocator, &credential, &url, &sig, "client"));
        try std.testing.expectError(error.PersistFailed, state.refreshExpiredAbortable(std.testing.allocator, &credential, &url, &sig));
        try std.testing.expectError(error.PersistFailed, state.renewBeforeSendAbortable(std.testing.allocator, &cell_cred, &url, &sig, "client"));
        try std.testing.expectError(error.PersistFailed, state.refreshExpiredAbortable(std.testing.allocator, &cell_cred, &url, &sig));
    }

    hook.err_to_return = error.GatewayChanged;
    try std.testing.expectError(error.PersistFailed, state.renewBeforeSendAbortable(std.testing.allocator, &credential, &url, &sig, "client"));
    try std.testing.expectError(error.PersistFailed, state.renewBeforeSendAbortable(std.testing.allocator, &cell_cred, &url, &sig, "client"));

    hook.err_to_return = error.NoTokens;
    try std.testing.expectError(error.Unauthorized, state.renewBeforeSendAbortable(std.testing.allocator, &credential, &url, &sig, "client"));
    try std.testing.expectError(error.Unauthorized, state.renewBeforeSendAbortable(std.testing.allocator, &cell_cred, &url, &sig, "client"));
}
