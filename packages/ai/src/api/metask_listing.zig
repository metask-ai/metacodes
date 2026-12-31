const std = @import("std");
const platform = @import("platform");
const pfs = platform.fs;
const time = @import("metacodes-base").util.time;
const log = @import("metacodes-base").util.log;
const catalog_fetch = @import("catalog_fetch.zig");
const core_auth = @import("../core/auth.zig");
const models_cache = @import("models_cache.zig");
const profile_mod = @import("../provider/profile.zig");
const metask_profile = @import("../provider/profiles/metask.zig");

pub const Route = union(enum) {
    session: struct { gateway: []const u8, bearer: []const u8 },
    key: struct { messages_url: []const u8, api_key: []const u8 },
};

pub const Fetched = union(enum) { body: []u8, truncated: []u8, refused, failed: []const u8 };

pub const LISTING_DEADLINE_MS: u32 = models_cache.STARTUP_WAIT_MS;

const MESSAGES_PATH = "/v1/messages";
const MODELS_PATH = "/v1/models";
const SESSION_LIST_NAME = "metask-session-list";
const kept_at_any_age: i64 = std.math.maxInt(i32);
const MAX_REMEMBERED_LISTINGS: usize = 16;

const RememberedRoute = union(enum) {
    session,
    key: models_cache.Key,

    fn eql(self: RememberedRoute, other: RememberedRoute) bool {
        return switch (self) {
            .session => other == .session,
            .key => |k| switch (other) {
                .session => false,
                .key => |ok| k.eql(ok),
            },
        };
    }
};

const RememberedEntry = struct {
    root: []u8,
    gateway: []u8,
    route: RememberedRoute,
    body: []u8,

    fn deinit(self: RememberedEntry, alloc: std.mem.Allocator) void {
        alloc.free(self.root);
        alloc.free(self.gateway);
        alloc.free(self.body);
    }
};

var mem_mutex: platform.sync.Mutex = .{};
var mem_generation: u64 = 0;
var mem_entries: [MAX_REMEMBERED_LISTINGS]?RememberedEntry = [_]?RememberedEntry{null} ** MAX_REMEMBERED_LISTINGS;
var mem_count: usize = 0;

fn routeIdentity(route: Route) ?struct { gateway: []const u8, id: RememberedRoute } {
    return switch (route) {
        .session => |s| .{ .gateway = std.mem.trimEnd(u8, s.gateway, "/"), .id = .session },
        .key => |k| .{
            .gateway = gatewayOrigin(k.messages_url) orelse return null,
            .id = .{ .key = keptKey(route) },
        },
    };
}

pub fn generation() u64 {
    _ = mem_mutex.lock();
    defer _ = mem_mutex.unlock();
    return mem_generation;
}

pub fn rememberInMemory(state_root: []const u8, route: Route, body: []const u8) void {
    const ident = routeIdentity(route) orelse return;
    const alloc = std.heap.c_allocator;
    const owned_root = alloc.dupe(u8, state_root) catch return;
    const owned_gateway = alloc.dupe(u8, ident.gateway) catch {
        alloc.free(owned_root);
        return;
    };
    const owned_body = alloc.dupe(u8, body) catch {
        alloc.free(owned_root);
        alloc.free(owned_gateway);
        return;
    };
    const next: RememberedEntry = .{
        .root = owned_root,
        .gateway = owned_gateway,
        .route = ident.id,
        .body = owned_body,
    };
    _ = mem_mutex.lock();
    defer _ = mem_mutex.unlock();
    for (0..mem_count) |i| {
        const cur = mem_entries[i].?;
        if (std.mem.eql(u8, cur.root, owned_root) and std.mem.eql(u8, cur.gateway, owned_gateway) and cur.route.eql(ident.id)) {
            cur.deinit(alloc);
            mem_entries[i] = next;
            mem_generation +%= 1;
            return;
        }
    }
    if (mem_count == MAX_REMEMBERED_LISTINGS) {
        mem_entries[0].?.deinit(alloc);
        for (1..MAX_REMEMBERED_LISTINGS) |i| mem_entries[i - 1] = mem_entries[i];
        mem_count -= 1;
    }
    mem_entries[mem_count] = next;
    mem_count += 1;
    mem_generation +%= 1;
}

pub fn hasRemembered(state_root: []const u8, route: Route) bool {
    const ident = routeIdentity(route) orelse return false;
    _ = mem_mutex.lock();
    defer _ = mem_mutex.unlock();
    var i: usize = mem_count;
    while (i > 0) {
        i -= 1;
        const cur = mem_entries[i] orelse continue;
        if (std.mem.eql(u8, cur.root, state_root) and std.mem.eql(u8, cur.gateway, ident.gateway) and cur.route.eql(ident.id)) {
            return true;
        }
    }
    return false;
}

pub fn rememberedCopy(gpa: std.mem.Allocator, state_root: []const u8, route: Route) ?[]u8 {
    const ident = routeIdentity(route) orelse return null;
    _ = mem_mutex.lock();
    defer _ = mem_mutex.unlock();
    var i: usize = mem_count;
    while (i > 0) {
        i -= 1;
        const cur = mem_entries[i].?;
        if (std.mem.eql(u8, cur.root, state_root) and std.mem.eql(u8, cur.gateway, ident.gateway) and cur.route.eql(ident.id)) {
            return gpa.dupe(u8, cur.body) catch null;
        }
    }
    return null;
}

pub fn forgetInMemory(state_root: []const u8, gateway: []const u8) void {
    const trimmed = std.mem.trimEnd(u8, gateway, "/");
    const alloc = std.heap.c_allocator;
    _ = mem_mutex.lock();
    defer _ = mem_mutex.unlock();
    var out: usize = 0;
    var removed = false;
    for (0..mem_count) |i| {
        const cur = mem_entries[i].?;
        if (std.mem.eql(u8, cur.root, state_root) and std.mem.eql(u8, cur.gateway, trimmed) and cur.route == .session) {
            cur.deinit(alloc);
            removed = true;
        } else {
            mem_entries[out] = cur;
            out += 1;
        }
    }
    for (out..mem_count) |i| mem_entries[i] = null;
    mem_count = out;
    if (removed) mem_generation +%= 1;
}

pub fn forgetAllInMemory() void {
    const alloc = std.heap.c_allocator;
    _ = mem_mutex.lock();
    defer _ = mem_mutex.unlock();
    for (0..mem_count) |i| {
        mem_entries[i].?.deinit(alloc);
        mem_entries[i] = null;
    }
    mem_count = 0;
    mem_generation +%= 1;
}

pub fn modelsUrl(gpa: std.mem.Allocator, gateway: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}" ++ MODELS_PATH, .{std.mem.trimEnd(u8, gateway, "/")});
}

pub fn gatewayOrigin(messages_url: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, messages_url, MESSAGES_PATH)) return null;
    return messages_url[0 .. messages_url.len - MESSAGES_PATH.len];
}

pub fn requestGateway(buffer: []u8, base_url: []const u8) ?[]const u8 {
    var base = std.mem.trimEnd(u8, base_url, "/");
    for ([_][]const u8{ MESSAGES_PATH, "/v1/chat/completions" }) |path| {
        if (std.mem.endsWith(u8, base, path)) base = base[0 .. base.len - path.len];
    }
    return gatewayOrigin(keyMessagesUrl(buffer, base) catch return null);
}

pub fn keyBaseUrl() []const u8 {
    if (core_auth.overrideFromEnv("METASK_API_BASE_URL")) |raw| {
        const trimmed = std.mem.trimEnd(u8, raw, "/");
        if (trimmed.len > 0) return trimmed;
    }
    return metask_profile.BASE_URL;
}

pub fn matchesKeyGateway(base_url: ?[]const u8) bool {
    const raw = base_url orelse return false;
    var req_buf: [1024]u8 = undefined;
    const req_origin = requestGateway(&req_buf, raw) orelse return false;
    var key_buf: [1024]u8 = undefined;
    if (requestGateway(&key_buf, keyBaseUrl())) |key_origin| {
        if (std.mem.eql(u8, req_origin, key_origin)) return true;
    }
    return std.mem.eql(u8, req_origin, metask_profile.BASE_URL);
}

pub fn keyMessagesUrl(buffer: []u8, base_url: ?[]const u8) profile_mod.EndpointError![]const u8 {
    return metask_profile.PROFILE.channels[0].endpointFor(metask_profile.PROFILE.endpoint_policy, .anthropic_messages, base_url, buffer);
}

pub fn keptKey(route: Route) models_cache.Key {
    return switch (route) {
        .session => |session| models_cache.Key.ofParts(&.{ std.mem.trimEnd(u8, session.gateway, "/"), MODELS_PATH }, SESSION_LIST_NAME, &.{}),
        .key => |key| models_cache.Key.ofParts(&.{key.messages_url}, "authorization", &.{ "Bearer ", key.api_key }),
    };
}

fn keptUrl(gpa: std.mem.Allocator, route: Route) ![]u8 {
    return switch (route) {
        .session => |session| modelsUrl(gpa, session.gateway),
        .key => |key| gpa.dupe(u8, key.messages_url),
    };
}

pub fn keep(gpa: std.mem.Allocator, state_root: []const u8, route: Route, body: []const u8) void {
    rememberInMemory(state_root, route, body);
    const url = keptUrl(gpa, route) catch return;
    defer gpa.free(url);
    models_cache.store(gpa, state_root, keptKey(route), url, body, time.nowUnix()) catch |err| {
        log.debug("catalog", "Metask's model list was not kept: {s}", .{@errorName(err)});
    };
}

pub fn kept(gpa: std.mem.Allocator, state_root: []const u8, route: Route) ?[]u8 {
    const url = keptUrl(gpa, route) catch return null;
    defer gpa.free(url);
    return models_cache.load(gpa, state_root, keptKey(route), url, time.nowUnix(), kept_at_any_age);
}

pub fn fetch(gpa: std.mem.Allocator, io: std.Io, route: Route, deadline_ms: u32) Fetched {
    const gateway, const secret = switch (route) {
        .session => |session| .{ session.gateway, session.bearer },
        .key => |key| .{ gatewayOrigin(key.messages_url) orelse return .{ .failed = "the Metask address is not a Messages endpoint" }, key.api_key },
    };
    const url = modelsUrl(gpa, gateway) catch return .{ .failed = "out of memory" };
    defer gpa.free(url);
    const answer = catalog_fetch.fetchModelPages(gpa, io, .{
        .url = url,
        .bearer = secret,
        .timeout_ms = deadline_ms,
        .deadline_ms = deadline_ms,
    }) catch |err| return switch (err) {
        error.Unauthorized => .refused,
        error.RateLimited => .{ .failed = "rate limited" },
        error.TimedOut => .{ .failed = "no answer in time" },
        error.HttpError => .{ .failed = "server error" },
        error.TooLarge => .{ .failed = "the list is too large" },
        error.OutOfMemory => .{ .failed = "out of memory" },
        else => .{ .failed = "no connection" },
    };
    return if (answer.complete) .{ .body = answer.body } else .{ .truncated = answer.body };
}

pub fn forgetKept(gpa: std.mem.Allocator, state_root: []const u8, gateway: []const u8) void {
    forgetInMemory(state_root, gateway);
    if (state_root.len == 0) return;
    const path = models_cache.pathFor(gpa, state_root, keptKey(.{ .session = .{ .gateway = gateway, .bearer = "" } })) catch return;
    defer gpa.free(path);
    const path_z = gpa.dupeZ(u8, path) catch return;
    defer gpa.free(path_z);
    pfs.unlinkPath(path_z) catch |err| switch (err) {
        error.NotFound => {},
        error.UnlinkFailed => log.debug("catalog", "the kept Metask model list was not deleted", .{}),
    };
}

const testing = std.testing;

const GATEWAY = "http://127.0.0.1:9";
const LIST =
    \\{"object":"list","data":[{"id":"glm-5.3-flash","display_name":"GLM 5.3 Flash","max_tokens":8192}]}
;

fn tmpRoot(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    const n = try tmp.dir.realPath(testing.io, buf);
    return buf[0..n];
}

test "requestGateway is the origin of a Messages endpoint, a chat endpoint or a bare origin" {
    var buffer: [256]u8 = undefined;
    for ([_][]const u8{ "http://127.0.0.1:9000", "http://127.0.0.1:9000/", "http://127.0.0.1:9000/v1/messages", "http://127.0.0.1:9000/v1/chat/completions" }) |base_url| {
        try std.testing.expectEqualStrings("http://127.0.0.1:9000", requestGateway(&buffer, base_url).?);
    }
}

test "the kept Metask sign-in list answers whatever its age, and only for its own gateway" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);
    const url = try modelsUrl(testing.allocator, GATEWAY ++ "/");
    defer testing.allocator.free(url);
    try testing.expectEqualStrings(GATEWAY ++ "/v1/models", url);
    const session: Route = .{ .session = .{ .gateway = GATEWAY, .bearer = "at-one" } };
    try testing.expect(keptKey(session).eql(models_cache.Key.of(url, .{ .name = SESSION_LIST_NAME, .value = "" })));

    try models_cache.store(testing.allocator, root, keptKey(session), url, LIST, time.nowUnix() - 30 * std.time.s_per_day);
    const old = kept(testing.allocator, root, session) orelse return error.NotKept;
    defer testing.allocator.free(old);
    try testing.expectEqualStrings(LIST, old);

    try testing.expect(kept(testing.allocator, root, .{ .session = .{ .gateway = "http://127.0.0.1:10", .bearer = "at-one" } }) == null);

    const newer = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-6\"}]}";
    keep(testing.allocator, root, .{ .session = .{ .gateway = GATEWAY ++ "/", .bearer = "at-two" } }, newer);
    const replaced = kept(testing.allocator, root, session) orelse return error.NotKept;
    defer testing.allocator.free(replaced);
    try testing.expectEqualStrings(newer, replaced);

    forgetKept(testing.allocator, root, GATEWAY);
    try testing.expect(kept(testing.allocator, root, session) == null);
    forgetKept(testing.allocator, root, GATEWAY);
}

test "a key route's kept list is the one the route's model catalog keeps, never another key's, and the file holds no key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);
    const messages = GATEWAY ++ "/v1/messages";
    const route: Route = .{ .key = .{ .messages_url = messages, .api_key = "sk-unit-one" } };
    try testing.expect(keptKey(route).eql(models_cache.Key.of(messages, .{ .name = "authorization", .value = "Bearer sk-unit-one" })));
    try testing.expectEqualStrings(GATEWAY, gatewayOrigin(messages).?);
    try testing.expect(gatewayOrigin(GATEWAY ++ "/v1/chat/completions") == null);

    keep(testing.allocator, root, route, LIST);
    const found = kept(testing.allocator, root, route) orelse return error.NotKept;
    defer testing.allocator.free(found);
    try testing.expectEqualStrings(LIST, found);
    try testing.expect(kept(testing.allocator, root, .{ .key = .{ .messages_url = messages, .api_key = "sk-unit-two" } }) == null);
    try testing.expect(kept(testing.allocator, root, .{ .session = .{ .gateway = GATEWAY, .bearer = "sk-unit-one" } }) == null);

    const path = try models_cache.pathFor(testing.allocator, root, keptKey(route));
    defer testing.allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "sk-unit-one") == null);
}

test "a key route lists the Metask gateway, or the address --base-url would route to" {
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings(metask_profile.BASE_URL ++ "/v1/messages", try keyMessagesUrl(&buffer, null));
    try testing.expectEqualStrings("http://127.0.0.1:9/v1/messages", try keyMessagesUrl(&buffer, "http://127.0.0.1:9/"));
    try testing.expectError(error.InsecureEndpoint, keyMessagesUrl(&buffer, "http://gateway.example.com"));
}

test "matchesKeyGateway matches the built-in and METASK_API_BASE_URL origins" {
    const paths = @import("platform").paths;
    const saved = if (std.c.getenv("METASK_API_BASE_URL")) |raw| try testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
    defer {
        if (saved) |prev| {
            paths.setEnv("METASK_API_BASE_URL", prev.ptr);
            testing.allocator.free(prev);
        } else paths.unsetEnv("METASK_API_BASE_URL");
    }
    paths.unsetEnv("METASK_API_BASE_URL");
    try testing.expectEqualStrings(metask_profile.BASE_URL, keyBaseUrl());
    try testing.expect(matchesKeyGateway("https://www.metask-ai.com"));
    try testing.expect(matchesKeyGateway("https://www.metask-ai.com/v1/messages"));
    try testing.expect(matchesKeyGateway("https://www.metask-ai.com/v1/chat/completions"));
    try testing.expect(!matchesKeyGateway("https://api.openai.com/v1/chat/completions"));
    try testing.expect(!matchesKeyGateway("http://127.0.0.1:9000/v1/messages"));
    try testing.expect(!matchesKeyGateway(null));

    paths.setEnv("METASK_API_BASE_URL", "http://127.0.0.1:9000/");
    try testing.expectEqualStrings("http://127.0.0.1:9000", keyBaseUrl());
    try testing.expect(matchesKeyGateway("http://127.0.0.1:9000/v1/messages"));
    try testing.expect(matchesKeyGateway("http://127.0.0.1:9000/v1/chat/completions"));
    try testing.expect(matchesKeyGateway("https://www.metask-ai.com/v1/messages"));
    try testing.expect(!matchesKeyGateway("http://127.0.0.1:9001/v1/messages"));
}

test "a listing request to a gateway that refuses the connection fails at once" {
    var threaded = @import("platform").signal.threadedIo(testing.allocator, .{});
    defer threaded.deinit();
    const started = time.nowMs();
    const fetched = fetch(testing.allocator, threaded.io(), .{ .key = .{ .messages_url = "http://127.0.0.1:9/v1/messages", .api_key = "sk-unit" } }, LISTING_DEADLINE_MS);
    try testing.expect(fetched == .failed);
    try testing.expect(time.nowMs() - started < LISTING_DEADLINE_MS);
}

test "fetch returns truncated when a continuation page fails" {
    const net = platform.net;
    const Server = struct {
        listener: net.Socket,
        answers: []const []const u8,

        fn run(self: *@This()) void {
            for (self.answers) |reply| {
                const conn = net.acceptConn(self.listener) orelse return;
                defer net.closeSocket(conn);
                var req_buf: [2048]u8 = undefined;
                var total: usize = 0;
                while (std.mem.indexOf(u8, req_buf[0..total], "\r\n\r\n") == null and total < req_buf.len) {
                    const n = net.recv(conn, req_buf[total..]);
                    if (n < 0 and net.lastSocketFailure() == .interrupted) continue;
                    if (n <= 0) break;
                    total += @intCast(n);
                }
                var sent: usize = 0;
                while (sent < reply.len) {
                    const n = net.send(conn, reply[sent..]);
                    if (n < 0 and net.lastSocketFailure() == .interrupted) continue;
                    if (n <= 0) break;
                    sent += @intCast(n);
                }
            }
        }
    };
    const page_one = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5\"}],\"has_more\":true,\"last_id\":\"glm-5\"}";
    const ok_one = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ page_one.len, page_one });
    const fail_two = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    const bound = try net.listenLoopback(0, 4);
    defer net.closeSocket(bound.sock);
    var server = Server{ .listener = bound.sock, .answers = &.{ ok_one, fail_two } };
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    defer thread.join();
    var gw_buf: [64]u8 = undefined;
    const gw = try std.fmt.bufPrint(&gw_buf, "http://127.0.0.1:{d}", .{bound.port});
    var threaded = platform.signal.threadedIo(testing.allocator, .{});
    defer threaded.deinit();
    const fetched = fetch(testing.allocator, threaded.io(), .{ .session = .{ .gateway = gw, .bearer = "at-test" } }, LISTING_DEADLINE_MS);
    switch (fetched) {
        .truncated => |body| {
            defer testing.allocator.free(body);
            try testing.expectEqualStrings(page_one, body);
        },
        else => return error.TestUnexpectedResult,
    }
}
