const std = @import("std");
const builtin = @import("builtin");
const cc = @import("test_core");
const platform = @import("platform");

const net = platform.net;
const psync = platform.sync;
const catalog_fetch = cc.api_catalog_fetch;
const metask_listing = cc.api_metask_listing;

const DEADLINE_MS: u32 = 1_500;
const GRACE_MS: i64 = 1_000;
const REFUSED_CONNECT_MS: i64 = if (builtin.os.tag == .windows) 3_000 else GRACE_MS;

const PAGE_ONE = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5\"}],\"has_more\":true,\"last_id\":\"glm-5\"}";
const PAGE_TWO = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5-air\"}],\"has_more\":true,\"last_id\":\"glm-5-air\"}";
const PAGE_THREE = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5-flash\"}]}";

fn answer(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
}

fn halfAnswer(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body[0 .. body.len / 2] });
}

const Step = struct {
    delay_ms: i64 = 0,
    bytes: []const u8 = "",
};

const Stopwatch = struct {
    begun: std.Io.Timestamp,

    fn start() Stopwatch {
        return .{ .begun = std.Io.Timestamp.now(clock(), .awake) };
    }

    fn ms(self: Stopwatch) i64 {
        return self.begun.durationTo(std.Io.Timestamp.now(clock(), .awake)).toMilliseconds();
    }

    fn clock() std.Io {
        return std.Io.Threaded.global_single_threaded.io();
    }
};

const ScriptedGateway = struct {
    listen_sock: net.Socket,
    port: u16,
    steps: []const Step,
    thread: std.Thread = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    handlers: std.atomic.Value(u32) = .init(0),
    requests: std.atomic.Value(u32) = .init(0),

    fn start(steps: []const Step) !*ScriptedGateway {
        const listener = try net.listenLoopback(0, 16);
        errdefer net.closeSocket(listener.sock);
        const self = try std.heap.page_allocator.create(ScriptedGateway);
        errdefer std.heap.page_allocator.destroy(self);
        self.* = .{ .listen_sock = listener.sock, .port = listener.port, .steps = steps };
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
        return self;
    }

    fn stop(self: *ScriptedGateway) void {
        self.stopping.store(true, .release);
        if (net.connectLoopback(self.port)) |wake| net.closeSocket(wake) else |_| {}
        net.closeSocket(self.listen_sock);
        self.thread.join();
        while (self.handlers.load(.acquire) != 0) psync.sleepMs(5);
        std.heap.page_allocator.destroy(self);
    }

    fn url(self: *const ScriptedGateway, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}/v1/models", .{self.port}) catch unreachable;
    }

    fn serve(self: *ScriptedGateway) void {
        while (true) {
            const conn = net.acceptConn(self.listen_sock) orelse return;
            if (self.stopping.load(.acquire)) {
                net.closeSocket(conn);
                return;
            }
            _ = self.handlers.fetchAdd(1, .acq_rel);
            const handler = std.Thread.spawn(.{}, serveConnection, .{ self, conn }) catch {
                _ = self.handlers.fetchSub(1, .acq_rel);
                net.closeSocket(conn);
                continue;
            };
            handler.detach();
        }
    }

    fn serveConnection(self: *ScriptedGateway, conn: net.Socket) void {
        defer _ = self.handlers.fetchSub(1, .acq_rel);
        defer net.closeSocket(conn);
        var buf: [8192]u8 = undefined;
        while (!self.stopping.load(.acquire)) {
            if (!self.readHead(conn, &buf)) return;
            const index = self.requests.fetchAdd(1, .acq_rel);
            const step: Step = if (index < self.steps.len) self.steps[index] else .{};
            if (!self.wait(step.delay_ms)) return;
            if (step.bytes.len > 0) writeAll(conn, step.bytes) catch return;
        }
    }

    fn readHead(self: *ScriptedGateway, conn: net.Socket, buf: []u8) bool {
        var total: usize = 0;
        while (std.mem.indexOf(u8, buf[0..total], "\r\n\r\n") == null) {
            if (total == buf.len) return false;
            if (!net.pollReadable(conn, 20)) {
                if (self.stopping.load(.acquire)) return false;
                continue;
            }
            const n = net.recv(conn, buf[total..]);
            if (n < 0 and net.lastSocketFailure() == .interrupted) continue;
            if (n <= 0) return false;
            total += @intCast(n);
        }
        return true;
    }

    fn wait(self: *ScriptedGateway, delay_ms: i64) bool {
        const watch = Stopwatch.start();
        while (watch.ms() < delay_ms) {
            if (self.stopping.load(.acquire)) return false;
            psync.sleepMs(5);
        }
        return true;
    }
};

fn writeAll(conn: net.Socket, bytes: []const u8) error{WriteFailed}!void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const n = net.send(conn, bytes[sent..]);
        if (n < 0 and net.lastSocketFailure() == .interrupted) continue;
        if (n <= 0) return error.WriteFailed;
        sent += @intCast(n);
    }
}

fn fetchPages(gateway: *ScriptedGateway) catalog_fetch.FetchError!catalog_fetch.Response {
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var url_buf: [64]u8 = undefined;
    return catalog_fetch.fetchModelPages(std.testing.allocator, io_runtime.io(), .{
        .url = gateway.url(&url_buf),
        .bearer = "sk-deadline",
        .timeout_ms = DEADLINE_MS,
        .deadline_ms = DEADLINE_MS,
    });
}

fn expectWithinDeadline(watch: Stopwatch) !void {
    const took = watch.ms();
    if (took >= DEADLINE_MS + GRACE_MS) {
        std.debug.print("the listing took {d} ms against a {d} ms deadline\n", .{ took, DEADLINE_MS });
        return error.TestListingOverran;
    }
}

test "L2 #1276 listing deadline: a page cut off mid-body ends the list at the pages read in full, within the deadline" {
    const gateway = try ScriptedGateway.start(&.{
        .{ .bytes = answer(PAGE_ONE) },
        .{ .bytes = halfAnswer(PAGE_TWO) },
    });
    defer gateway.stop();
    const watch = Stopwatch.start();
    const listed = try fetchPages(gateway);
    defer std.testing.allocator.free(listed.body);
    try expectWithinDeadline(watch);
    try std.testing.expect(!listed.complete);
    try std.testing.expectEqualStrings(PAGE_ONE, listed.body);
    try std.testing.expectEqual(@as(u32, 2), gateway.requests.load(.acquire));
}

test "L2 #1276 listing deadline: a gateway that accepts and never answers fails the list within the deadline" {
    const gateway = try ScriptedGateway.start(&.{.{}});
    defer gateway.stop();
    const watch = Stopwatch.start();
    try std.testing.expectError(error.TimedOut, fetchPages(gateway));
    try expectWithinDeadline(watch);
}

test "L2 #1276 listing deadline: the deadline runs from the start of the list, so slow pages end it at the deadline, not one deadline per page" {
    const slow: i64 = DEADLINE_MS * 4 / 5;
    const gateway = try ScriptedGateway.start(&.{
        .{ .delay_ms = slow, .bytes = answer(PAGE_ONE) },
        .{ .delay_ms = slow, .bytes = answer(PAGE_TWO) },
        .{ .delay_ms = slow, .bytes = answer(PAGE_THREE) },
    });
    defer gateway.stop();
    const watch = Stopwatch.start();
    const listed = try fetchPages(gateway);
    defer std.testing.allocator.free(listed.body);
    try expectWithinDeadline(watch);
    try std.testing.expect(!listed.complete);
    try std.testing.expectEqualStrings(PAGE_ONE, listed.body);
}

test "L2 #1276 listing deadline: a refused connection fails the list at once" {
    const listener = try net.listenLoopback(0, 1);
    const port = listener.port;
    net.closeSocket(listener.sock);
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var url_buf: [64]u8 = undefined;
    const messages_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/messages", .{port});
    const watch = Stopwatch.start();
    const fetched = metask_listing.fetch(std.testing.allocator, io_runtime.io(), .{ .key = .{ .messages_url = messages_url, .api_key = "sk-deadline" } }, metask_listing.LISTING_DEADLINE_MS);
    try std.testing.expect(fetched == .failed);
    try std.testing.expectEqualStrings("no connection", fetched.failed);
    try std.testing.expect(watch.ms() < REFUSED_CONNECT_MS);
    try std.testing.expect(watch.ms() < metask_listing.LISTING_DEADLINE_MS);
}

test "L2 #1276 listing deadline: without a deadline every page still gets the whole page timeout" {
    const gateway = try ScriptedGateway.start(&.{
        .{ .bytes = answer(PAGE_ONE) },
        .{ .bytes = answer(PAGE_TWO) },
        .{ .bytes = answer(PAGE_THREE) },
    });
    defer gateway.stop();
    var io_runtime = platform.signal.threadedIo(std.testing.allocator, .{});
    defer io_runtime.deinit();
    var url_buf: [64]u8 = undefined;
    const listed = try catalog_fetch.fetchModelPages(std.testing.allocator, io_runtime.io(), .{ .url = gateway.url(&url_buf), .bearer = "sk-deadline" });
    defer std.testing.allocator.free(listed.body);
    try std.testing.expect(listed.complete);
    for ([_][]const u8{ "glm-5\"", "glm-5-air", "glm-5-flash" }) |model| try std.testing.expect(std.mem.indexOf(u8, listed.body, model) != null);
}
