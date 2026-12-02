const std = @import("std");
const internal = @import("metacodes-internal");
const platform = internal.platform;
const catalog_fetch = internal.api.catalog_fetch;
const models_cache = internal.api.models_cache;
const time = internal.util.time;
const log = internal.util.log;

pub const refresh_after_ms: i64 = 10 * std.time.ms_per_min;
pub const retry_after_failure_ms: i64 = std.time.ms_per_min;

const kept_at_any_age: i64 = std.math.maxInt(i32);

pub fn modelsUrl(allocator: std.mem.Allocator, gateway: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/v1/models", .{std.mem.trimEnd(u8, gateway, "/")});
}

fn keptKey(models_url: []const u8) models_cache.Key {
    return models_cache.Key.of(models_url, .{ .name = "metask-session-list", .value = "" });
}

pub fn keep(allocator: std.mem.Allocator, state_root: []const u8, models_url: []const u8, body: []const u8) void {
    models_cache.store(allocator, state_root, keptKey(models_url), models_url, body, time.nowUnix()) catch |err| {
        log.debug("catalog", "Metask's model list was not kept: {s}", .{@errorName(err)});
    };
}

pub fn kept(allocator: std.mem.Allocator, state_root: []const u8, models_url: []const u8) ?[]u8 {
    return models_cache.load(allocator, state_root, keptKey(models_url), models_url, time.nowUnix(), kept_at_any_age);
}

pub const Refresh = struct {
    refs: std.atomic.Value(u8) = .init(2),
    state: std.atomic.Value(State) = .init(.running),
    body: ?[]u8 = null,
    gateway: []u8,
    models_url: []u8,
    bearer: []u8,

    pub const State = enum(u8) { running, fetched, failed };

    const gpa = std.heap.c_allocator;

    pub fn start(gateway: []const u8, bearer: []const u8) !*Refresh {
        const self = try gpa.create(Refresh);
        errdefer gpa.destroy(self);
        const owned_gateway = try gpa.dupe(u8, std.mem.trimEnd(u8, gateway, "/"));
        errdefer gpa.free(owned_gateway);
        const owned_url = try modelsUrl(gpa, owned_gateway);
        errdefer gpa.free(owned_url);
        const owned_bearer = try gpa.dupe(u8, bearer);
        errdefer secureFree(owned_bearer);
        self.* = .{
            .gateway = owned_gateway,
            .models_url = owned_url,
            .bearer = owned_bearer,
        };
        const thread = try platform.thread.spawn(.full, run, .{self});
        thread.detach();
        return self;
    }

    pub fn finished(self: *const Refresh) bool {
        return self.state.load(.acquire) != .running;
    }

    pub fn take(self: *Refresh) ?[]u8 {
        if (self.state.load(.acquire) != .fetched) return null;
        const body = self.body;
        self.body = null;
        return body;
    }

    pub fn release(self: *Refresh) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.body) |body| gpa.free(body);
        gpa.free(self.gateway);
        gpa.free(self.models_url);
        secureFree(self.bearer);
        gpa.destroy(self);
    }

    fn run(self: *Refresh) void {
        defer self.release();
        const body = self.fetch() catch |err| {
            log.debug("catalog", "background Metask model list refresh failed: {s}", .{@errorName(err)});
            self.state.store(.failed, .release);
            return;
        };
        self.body = body;
        self.state.store(.fetched, .release);
    }

    fn fetch(self: *Refresh) ![]u8 {
        var threaded = platform.signal.threadedIo(gpa, .{});
        defer threaded.deinit();
        const answer = try catalog_fetch.fetchModelPages(gpa, threaded.io(), .{
            .url = self.models_url,
            .bearer = self.bearer,
        });
        return answer.body;
    }

    fn secureFree(bytes: []u8) void {
        std.crypto.secureZero(u8, bytes);
        gpa.free(bytes);
    }
};

pub const Schedule = struct {
    background: bool = false,
    gateway: ?[]u8 = null,
    due_ms: i64 = 0,
    refresh: ?*Refresh = null,

    pub fn begin(self: *Schedule, allocator: std.mem.Allocator, gateway: []const u8) !void {
        const owned = try allocator.dupe(u8, std.mem.trimEnd(u8, gateway, "/"));
        self.forget(allocator);
        self.gateway = owned;
    }

    pub fn forget(self: *Schedule, allocator: std.mem.Allocator) void {
        self.drop();
        if (self.gateway) |owned| allocator.free(owned);
        self.gateway = null;
    }

    pub fn deinit(self: *Schedule, allocator: std.mem.Allocator) void {
        self.forget(allocator);
    }

    pub fn listedAt(self: *Schedule, now_ms: i64) void {
        self.due_ms = now_ms + refresh_after_ms;
    }

    pub fn missedAtStart(self: *Schedule, now_ms: i64) void {
        self.due_ms = now_ms;
    }

    pub fn missedAt(self: *Schedule, now_ms: i64) void {
        self.due_ms = now_ms + retry_after_failure_ms;
    }

    pub fn due(self: *const Schedule, now_ms: i64) bool {
        return self.background and self.gateway != null and self.refresh == null and now_ms >= self.due_ms;
    }

    pub fn track(self: *Schedule, refresh: *Refresh) void {
        self.drop();
        self.refresh = refresh;
    }

    pub fn takeFinished(self: *Schedule) ?*Refresh {
        const refresh = self.refresh orelse return null;
        if (!refresh.finished()) return null;
        self.refresh = null;
        return refresh;
    }

    fn drop(self: *Schedule) void {
        const refresh = self.refresh orelse return;
        self.refresh = null;
        refresh.release();
    }
};

const testing = std.testing;

const GATEWAY = "http://127.0.0.1:9";
const LIST =
    \\{"object":"list","data":[{"id":"glm-5.3-flash","display_name":"GLM 5.3 Flash","max_tokens":8192}]}
;

fn tmpRoot(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    const n = try tmp.dir.realPath(testing.io, buf);
    return buf[0..n];
}

test "the kept Metask sign-in list answers whatever its age, and only for its own gateway" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);
    const url = try modelsUrl(testing.allocator, GATEWAY ++ "/");
    defer testing.allocator.free(url);
    try testing.expectEqualStrings(GATEWAY ++ "/v1/models", url);

    try models_cache.store(testing.allocator, root, keptKey(url), url, LIST, time.nowUnix() - 30 * std.time.s_per_day);
    const old = kept(testing.allocator, root, url) orelse return error.NotKept;
    defer testing.allocator.free(old);
    try testing.expectEqualStrings(LIST, old);

    const other = try modelsUrl(testing.allocator, "http://127.0.0.1:10");
    defer testing.allocator.free(other);
    try testing.expect(kept(testing.allocator, root, other) == null);

    const newer = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-6\"}]}";
    keep(testing.allocator, root, url, newer);
    const replaced = kept(testing.allocator, root, url) orelse return error.NotKept;
    defer testing.allocator.free(replaced);
    try testing.expectEqualStrings(newer, replaced);
}

test "the Metask sign-in list schedule: due after the interval, at once after a failed start, after a pause after a failed refresh" {
    var schedule: Schedule = .{ .background = true };
    defer schedule.deinit(testing.allocator);
    try testing.expect(!schedule.due(0));

    try schedule.begin(testing.allocator, GATEWAY ++ "/");
    try testing.expectEqualStrings(GATEWAY, schedule.gateway.?);
    schedule.listedAt(1_000);
    try testing.expect(!schedule.due(1_000 + refresh_after_ms - 1));
    try testing.expect(schedule.due(1_000 + refresh_after_ms));

    schedule.missedAtStart(5_000);
    try testing.expect(schedule.due(5_000));

    schedule.missedAt(5_000);
    try testing.expect(!schedule.due(5_000 + retry_after_failure_ms - 1));
    try testing.expect(schedule.due(5_000 + retry_after_failure_ms));

    schedule.forget(testing.allocator);
    try testing.expect(schedule.gateway == null);
    try testing.expect(!schedule.due(std.math.maxInt(i32)));

    var foreground: Schedule = .{};
    defer foreground.deinit(testing.allocator);
    try foreground.begin(testing.allocator, GATEWAY);
    foreground.missedAtStart(0);
    try testing.expect(!foreground.due(0));
}
