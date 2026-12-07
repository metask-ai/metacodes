const std = @import("std");
const sync = @import("platform").sync;
const log = @import("metacodes-base").util.log;
const Credential = @import("credential_cell.zig").Credential;
const Cell = @import("credential_cell.zig").Cell;

pub const RefreshFn = *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, stale_access_token: []const u8) anyerror![]u8;
pub const PreSendRenewFn = *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, current_access_token: []const u8) anyerror!?[]u8;
pub const PreSendRenewal = struct {
    ctx: *anyopaque,
    run: PreSendRenewFn,
};

pub const TokenRefresh = struct {
    refresh_ctx: ?*anyopaque = null,
    refresh_fn: ?RefreshFn = null,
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
    }

    pub fn disarm(self: *TokenRefresh) void {
        self.refresh_fn = null;
        self.refresh_ctx = null;
    }

    pub fn setRenewal(self: *TokenRefresh, renewal: ?PreSendRenewal) void {
        self.pre_send_renewal = renewal;
    }

    pub fn renewBeforeSend(self: *TokenRefresh, allocator: std.mem.Allocator, credential: *Credential, base_url: anytype, comptime module: []const u8) void {
        const renewal = self.pre_send_renewal orelse return;
        if (credential.* == .replaceable) return renewCellBeforeSend(renewal, allocator, credential.replaceable, base_url, module);
        const current = credential.lendable() orelse return;
        const sent_to = route(base_url);
        const token = (renewal.run(renewal.ctx, allocator, current) catch |err| {
            log.warn(module, "access token not renewed before sending ({s}); sending the current one", .{@errorName(err)});
            return;
        }) orelse return;
        self.mutex.lock();
        defer self.mutex.unlock();
        const live = credential.lendable();
        if (live == null or live.?.ptr != current.ptr or live.?.len != current.len or !std.mem.eql(u8, sent_to, route(base_url))) {
            secureFree(allocator, token);
            return;
        }
        self.installLocked(allocator, credential, token) catch secureFree(allocator, token);
    }

    pub fn refreshExpired(self: *TokenRefresh, allocator: std.mem.Allocator, credential: *Credential, base_url: anytype) error{Unauthorized}!void {
        const callback = self.refresh_fn orelse return error.Unauthorized;
        const ctx = self.refresh_ctx orelse return error.Unauthorized;
        if (credential.* == .replaceable) return self.refreshExpiredCell(allocator, credential.replaceable, base_url, callback, ctx);
        const stale = credential.lendable() orelse return error.Unauthorized;
        const sent_to = route(base_url);
        const token = callback(ctx, allocator, stale) catch return error.Unauthorized;
        if (self.refresh_fn == null or !std.mem.eql(u8, sent_to, route(base_url))) {
            secureFree(allocator, token);
            return error.Unauthorized;
        }
        self.mutex.lock();
        defer self.mutex.unlock();
        self.installLocked(allocator, credential, token) catch {
            secureFree(allocator, token);
            return error.Unauthorized;
        };
    }

    fn renewCellBeforeSend(renewal: PreSendRenewal, allocator: std.mem.Allocator, cell: *Cell, base_url: anytype, comptime module: []const u8) void {
        var current = cell.snapshot(allocator) catch return;
        defer current.erase();
        const sent_to = route(base_url);
        const token = (renewal.run(renewal.ctx, allocator, current.bytes) catch |err| {
            log.warn(module, "access token not renewed before sending ({s}); sending the current one", .{@errorName(err)});
            return;
        }) orelse return;
        defer secureFree(allocator, token);
        if (!std.mem.eql(u8, sent_to, route(base_url))) return;
        _ = cell.replaceIfCurrent(current.generation, token) catch |err| {
            log.warn(module, "renewed access token not installed ({s}); sending the current one", .{@errorName(err)});
        };
    }

    fn refreshExpiredCell(self: *TokenRefresh, allocator: std.mem.Allocator, cell: *Cell, base_url: anytype, callback: RefreshFn, ctx: *anyopaque) error{Unauthorized}!void {
        var stale = cell.snapshot(allocator) catch return error.Unauthorized;
        defer stale.erase();
        const sent_to = route(base_url);
        const token = callback(ctx, allocator, stale.bytes) catch return error.Unauthorized;
        defer secureFree(allocator, token);
        if (self.refresh_fn == null or !std.mem.eql(u8, sent_to, route(base_url))) return error.Unauthorized;
        _ = cell.replaceIfCurrent(stale.generation, token) catch return error.Unauthorized;
    }

    fn installLocked(self: *TokenRefresh, allocator: std.mem.Allocator, credential: *Credential, token: []u8) !void {
        if (self.token_owned) |old| try self.token_history.append(allocator, old);
        self.token_owned = token;
        credential.* = .{ .fixed = token };
    }
};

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
