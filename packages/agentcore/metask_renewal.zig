const std = @import("std");
const auth = @import("auth.zig");
const platform = @import("platform");
const base = @import("metacodes-base");
const ai = @import("metacodes-ai");
const provider_oauth = ai.provider.oauth;
const Slug = ai.provider.ids.Slug;
const metask_oauth = ai.api.metask_oauth;
const oauth_exchange = ai.api.oauth_exchange;
const TokenRenewal = ai.client.TokenRenewal;

const allocator = std.heap.c_allocator;

const SignIn = struct {
    mutex: platform.sync.Mutex = .{},
    session: ?provider_oauth.Session = null,

    fn of(ctx: *anyopaque) *SignIn {
        return @ptrCast(@alignCast(ctx));
    }

    fn renewBeforeSend(ctx: *anyopaque, out: std.mem.Allocator, current_access_token: []const u8) anyerror!?[]u8 {
        const self = of(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        const session = try self.stored();
        var site_buf: [1024]u8 = undefined;
        var exchange = try metaskExchange(&site_buf);
        const token = (try session.replacementAccessToken(base.util.time.nowUnix(), exchange.exchange(), current_access_token)) orelse return null;
        defer provider_oauth.secureFree(allocator, token);
        return try out.dupe(u8, token);
    }

    fn refreshAfterExpiry(ctx: *anyopaque, out: std.mem.Allocator, stale_access_token: []const u8) anyerror![]u8 {
        const self = of(ctx);
        self.mutex.lock();
        defer self.mutex.unlock();
        const session = try self.stored();
        var site_buf: [1024]u8 = undefined;
        var exchange = try metaskExchange(&site_buf);
        const token = try session.refreshIssued(base.util.time.nowUnix(), exchange.exchange(), stale_access_token);
        defer provider_oauth.secureFree(allocator, token);
        return try out.dupe(u8, token);
    }

    fn stored(self: *SignIn) !*provider_oauth.Session {
        const root = try base.util.state_root.resolve();
        var opened = try provider_oauth.Session.initHome(allocator, root.path, Slug.lit("metask"));
        if (self.session) |*held| {
            if (std.mem.eql(u8, held.path, opened.path)) {
                opened.deinit();
            } else {
                held.deinit();
                self.session = opened;
            }
        } else {
            self.session = opened;
        }
        const session = &self.session.?;
        if (!try session.reload()) return error.NoTokens;
        return session;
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

pub fn forRoute(base_url: ?[]const u8) TokenRenewal {
    const root = base.util.state_root.resolve() catch return .{};
    if (!metask_oauth.usesGateway(allocator, root.path, base_url)) return .{};
    return .{
        .before_send = .{ .ctx = @ptrCast(&sign_in), .run = SignIn.renewBeforeSend },
        .after_token_expired = .{ .ctx = @ptrCast(&sign_in), .run = SignIn.refreshAfterExpiry },
    };
}
