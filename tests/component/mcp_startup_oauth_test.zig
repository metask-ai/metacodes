const std = @import("std");
const builtin = @import("builtin");
const cc = @import("test_runner");
const core = @import("test_core");
const process = @import("platform").process;

const MOCK = "tests/_harness/mock_mcp_auth_server.py";

const Mock = struct {
    child: process.PipeChild,
    port: u16,

    fn start() !?Mock {
        if (builtin.os.tag == .windows) return null; // POSIX: shebang script
        if (std.c.access(MOCK, 1) != 0) return null;
        const argv = [_]?[*:0]const u8{ MOCK, null };
        const child = process.spawnPipes(&argv, true, null) catch return null;
        var buffer: [16]u8 = undefined;
        var length: usize = 0;
        while (length < buffer.len) {
            var byte: [1]u8 = undefined;
            if (!child.pollReadable(5000)) break;
            if (child.read(&byte) != 1) break;
            if (byte[0] == '\n') break;
            buffer[length] = byte[0];
            length += 1;
        }
        const port = std.fmt.parseInt(u16, buffer[0..length], 10) catch {
            child.closeStdin();
            child.closeStdout();
            child.terminate();
            return null;
        };
        return .{ .child = child, .port = port };
    }

    fn stop(self: *Mock) void {
        self.child.closeStdin();
        self.child.closeStdout();
        self.child.terminate();
    }

    fn url(self: *const Mock, buffer: []u8, path: []const u8) ![]const u8 {
        return std.fmt.bufPrint(buffer, "http://127.0.0.1:{d}/{s}", .{ self.port, path });
    }

    fn get(self: *const Mock, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        var client: std.http.Client = .{ .allocator = allocator, .io = std.testing.io };
        defer client.deinit();
        var buffer: [128]u8 = undefined;
        const target = try self.url(&buffer, path);
        var body: std.Io.Writer.Allocating = .init(allocator);
        defer body.deinit();
        _ = try client.fetch(.{ .location = .{ .url = target }, .response_writer = &body.writer });
        return body.toOwnedSlice();
    }

    fn post(self: *const Mock, path: []const u8) !void {
        var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = std.testing.io };
        defer client.deinit();
        var buffer: [128]u8 = undefined;
        _ = try client.fetch(.{ .location = .{ .url = try self.url(&buffer, path) }, .method = .POST, .payload = "" });
    }

    /// The observations whose `path` is `path`, parsed.
    fn seen(self: *const Mock, arena: std.mem.Allocator, path: []const u8) ![]std.json.ObjectMap {
        const log = try self.get(arena, "log");
        var out: std.ArrayList(std.json.ObjectMap) = .empty;
        var lines = std.mem.splitScalar(u8, log, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
            if (value != .object) continue;
            const entry_path = value.object.get("path") orelse continue;
            if (entry_path == .string and std.mem.eql(u8, entry_path.string, path)) try out.append(arena, value.object);
        }
        return out.toOwnedSlice(arena);
    }
};

fn field(object: std.json.ObjectMap, comptime path: []const []const u8) ?[]const u8 {
    var current: std.json.Value = .{ .object = object };
    inline for (path) |key| {
        if (current != .object) return null;
        current = current.object.get(key) orelse return null;
    }
    return if (current == .string) current.string else null;
}

const Browser = struct {
    thread: ?std.Thread = null,
    url: ?[]u8 = null,

    fn open(ctx: *anyopaque, url: []const u8) void {
        const self: *Browser = @ptrCast(@alignCast(ctx));
        self.url = std.testing.allocator.dupe(u8, url) catch return;
        self.thread = std.Thread.spawn(.{}, visit, .{self.url.?}) catch null;
    }

    fn visit(url: []const u8) void {
        var client: std.http.Client = .{ .allocator = std.heap.c_allocator, .io = std.testing.io };
        defer client.deinit();
        var location_buffer: [2048]u8 = undefined;
        const location = finalAddress(&client, url, &location_buffer) orelse return;
        // The callback listens on 127.0.0.1; "localhost" is what the
        // authorization server was told.
        var callback_buffer: [2048]u8 = undefined;
        const size = std.mem.replacementSize(u8, location, "//localhost:", "//127.0.0.1:");
        _ = std.mem.replace(u8, location, "//localhost:", "//127.0.0.1:", callback_buffer[0..size]);
        var body: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
        defer body.deinit();
        _ = client.fetch(.{ .location = .{ .url = callback_buffer[0..size] }, .response_writer = &body.writer }) catch {};
    }

    fn finish(self: *Browser) void {
        if (self.thread) |thread| thread.join();
        if (self.url) |url| std.testing.allocator.free(url);
        self.* = .{};
    }

    fn opener(self: *Browser) core.mcp_oauth.OpenUrl {
        return .{ .ctx = self, .open = open };
    }
};

fn finalAddress(client: *std.http.Client, url: []const u8, out: []u8) ?[]const u8 {
    const uri = std.Uri.parse(url) catch return null;
    var request = client.request(.GET, uri, .{ .redirect_behavior = .unhandled }) catch return null;
    defer request.deinit();
    request.sendBodiless() catch return null;
    var redirect: [4096]u8 = undefined;
    const response = request.receiveHead(&redirect) catch return null;
    var headers = response.head.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "location") and header.value.len <= out.len) {
            @memcpy(out[0..header.value.len], header.value);
            return out[0..header.value.len];
        }
    }
    return null;
}

fn tmpRoot(tmp: *std.testing.TmpDir, buffer: []u8) ![]const u8 {
    const len = try tmp.dir.realPath(std.testing.io, buffer);
    return buffer[0..len];
}

test "MCP OAuth: configuration reaches the wire — startup connects an sse server and a logged-in http server" {
    var mock = (try Mock.start()) orelse return error.SkipZigTest;
    defer mock.stop();
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const state_root = try tmpRoot(&tmp, &root_buffer);
    var sse_buffer: [128]u8 = undefined;
    const sse_url = try mock.url(&sse_buffer, "sse-oauth");
    var http_buffer: [128]u8 = undefined;
    const http_url = try mock.url(&http_buffer, "oauth-mcp");

    // Log in to both: the SSE server discovers through a GET probe of its
    // stream.
    for ([_]struct { name: []const u8, url: []const u8, wire: core.mcp_config.HttpWire }{
        .{ .name = "linear", .url = sse_url, .wire = .legacy_sse },
        .{ .name = "authd", .url = http_url, .wire = .streamable },
    }) |server| {
        var browser: Browser = .{};
        var result = core.mcp_oauth.login(a, std.testing.io, state_root, .{
            .name = server.name,
            .target = .{ .url = server.url, .wire = server.wire },
        }, .{ .open_browser = false, .open_url = browser.opener() }) catch |err| {
            browser.finish();
            return err;
        };
        browser.finish();
        result.deinit(a);
    }

    const config = try std.fmt.allocPrint(a,
        \\{{"mcpServers":{{"linear":{{"type":"sse","url":"{s}"}},"authd":{{"type":"http","url":"{s}"}}}}}}
    , .{ sse_url, http_url });
    defer a.free(config);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = config });

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var status: cc.app_mcp_startup.Status = .{};
    const startup = try cc.app_mcp_startup.Startup.begin(arena.allocator(), &status, .{
        .io = std.testing.io,
        .state_root = state_root,
        .home = state_root,
        .cwd = state_root,
        .workspace_root = "",
        .codex_home = state_root,
    });
    startup.join();
    defer startup.cancelAndJoin();
    try std.testing.expectEqual(@as(usize, 2), startup.jobs.len);
    for (startup.jobs) |*job| {
        switch (job.result) {
            .connected => |connected| try std.testing.expect(std.mem.indexOf(u8, connected.tools_json, "\"whoami\"") != null),
            .failed => |err| {
                std.debug.print("server {s} failed: {s}\n", .{ job.server.name, @errorName(err) });
                return error.TestUnexpectedResult;
            },
            .pending, .kept => unreachable,
        }
    }
    for (startup.jobs) |*job| {
        const wire: std.meta.Tag(core.mcp_transport.Transport) = if (std.mem.eql(u8, job.server.name, "linear")) .sse else .http;
        try std.testing.expectEqual(wire, std.meta.activeTag(job.result.connected.client.transport));
    }
    // The stream GET carried the stored token.
    const streams = try mock.seen(arena.allocator(), "/sse-oauth");
    const last = streams[streams.len - 1];
    try std.testing.expect(std.mem.startsWith(u8, field(last, &.{ "headers", "authorization" }).?, "Bearer at-"));
}
