const std = @import("std");
const builtin = @import("builtin");
const cc = @import("test_core");
const net = @import("platform").net;

const ISSUE_BODY =
    "1. 运行：curl -d '{\"name\":\"<客户端名>@<主机名>\"}' <url>\n" ++
    "\n" ++
    "    <!-- marker -->\n" ++
    "    rule line one\n" ++
    "    rule line two\n" ++
    "    <!-- /marker -->\n";

const ISSUE_BODY_AS_HTML_TEXT = "1. 运行：curl -d '{\"name\":\" @ \"}' rule line one rule line two";

const Answer = struct {
    status: []const u8 = "200 OK",
    content_type: ?[]const u8,
    location: ?[]const u8 = null,
    body: []const u8,
};

const Responder = struct {
    listener: net.Listener,
    answers: []const Answer,
    requests: usize = 0,
    first_target: [512]u8 = undefined,
    first_target_len: usize = 0,

    fn serve(self: *Responder) void {
        for (self.answers) |answer| {
            if (!net.pollReadable(self.listener.sock, 30_000)) return;
            const conn = net.acceptConn(self.listener.sock) orelse return;
            defer net.closeSocket(conn);
            var request: [8192]u8 = undefined;
            var request_len: usize = 0;
            while (request_len < request.len) {
                if (!net.pollReadable(conn, 10_000)) return;
                const n = net.recv(conn, request[request_len..]);
                if (n <= 0) return;
                request_len += @intCast(n);
                if (std.mem.indexOf(u8, request[0..request_len], "\r\n\r\n") != null) break;
            }
            self.noteRequest(request[0..request_len]);
            var head_buffer: [1024]u8 = undefined;
            var head: std.Io.Writer = .fixed(&head_buffer);
            head.print("HTTP/1.1 {s}\r\ncontent-length: {d}\r\nconnection: close\r\n", .{ answer.status, answer.body.len }) catch return;
            if (answer.content_type) |value| head.print("content-type: {s}\r\n", .{value}) catch return;
            if (answer.location) |value| head.print("location: {s}\r\n", .{value}) catch return;
            head.writeAll("\r\n") catch return;
            sendAll(conn, head.buffered());
            sendAll(conn, answer.body);
        }
    }

    fn noteRequest(self: *Responder, request: []const u8) void {
        self.requests += 1;
        if (self.requests != 1) return;
        var parts = std.mem.splitScalar(u8, request[0 .. std.mem.indexOf(u8, request, "\r\n") orelse request.len], ' ');
        _ = parts.next();
        const target = parts.next() orelse return;
        self.first_target_len = @min(target.len, self.first_target.len);
        @memcpy(self.first_target[0..self.first_target_len], target[0..self.first_target_len]);
    }

    fn sendAll(conn: net.Socket, bytes: []const u8) void {
        var off: usize = 0;
        while (off < bytes.len) {
            const n = net.send(conn, bytes[off..]);
            if (n <= 0) return;
            off += @intCast(n);
        }
    }
};

const Fetched = struct {
    content: []const u8,
    bytes: i64,
    requests: usize,
    first_target: []const u8,
};

fn fetchAnswers(
    arena: std.mem.Allocator,
    artifact_root: []const u8,
    target: []const u8,
    answers: []const Answer,
) !Fetched {
    const allocator = std.testing.allocator;
    var responder = Responder{
        .listener = try net.listenLoopback(0, 4),
        .answers = answers,
    };
    defer net.closeSocket(responder.listener.sock);
    const thread = try std.Thread.spawn(.{}, Responder.serve, .{&responder});
    var joined = false;
    defer if (!joined) thread.join();

    const args = try std.fmt.allocPrint(arena, "{{\"url\":\"http://127.0.0.1:{d}{s}\"}}", .{ responder.listener.port, target });
    var detail: ?[]const u8 = null;
    defer if (detail) |text| allocator.free(text);
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.artifact_root = artifact_root;
    ctx.error_detail = &detail;

    var outcome = cc.tools.dispatch(&ctx, "WebFetch", args) catch |err| {
        std.debug.print("WebFetch failed: {s}\n", .{detail orelse @errorName(err)});
        return err;
    };
    defer outcome.deinit(allocator);
    if (outcome != .ok or outcome.ok != .@"inline") return error.UnexpectedResultShape;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, outcome.ok.@"inline".bytes, .{});
    thread.join();
    joined = true;
    return .{
        .content = parsed.object.get("content").?.string,
        .bytes = parsed.object.get("bytes").?.integer,
        .requests = responder.requests,
        .first_target = try arena.dupe(u8, responder.first_target[0..responder.first_target_len]),
    };
}

fn fetchTyped(arena: std.mem.Allocator, artifact_root: []const u8, content_type: ?[]const u8, body: []const u8) !Fetched {
    return fetchAnswers(arena, artifact_root, "/install.md", &.{.{ .content_type = content_type, .body = body }});
}

fn forEachPath(comptime check: anytype) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    var failed = false;
    for ([_][]const u8{ root_buffer[0..root_len], "" }) |artifact_root| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        check(arena_state.allocator(), artifact_root) catch |err| {
            std.debug.print("WebFetch path with artifact_root=\"{s}\" failed: {t}\n", .{ artifact_root, err });
            failed = true;
        };
    }
    if (failed) return error.TestUnexpectedResult;
}

fn expectFetched(fetched: Fetched, content: []const u8) !void {
    try std.testing.expectEqualStrings(content, fetched.content);
    try std.testing.expectEqual(@as(i64, @intCast(content.len)), fetched.bytes);
}

fn curlReportsFinalResponseHeaders() !bool {
    const allocator = std.testing.allocator;
    const curl: [*:0]const u8 = if (builtin.os.tag == .windows) "curl" else "/usr/bin/curl";
    const argv = [_]?[*:0]const u8{ curl, "--version", null };
    const out = try cc.tools_common.spawnCaptureWithStderrTimed(&argv, allocator, null, 15_000, null, cc.tools_common.MAX_SPAWN_CAPTURE_BYTES, null);
    defer allocator.free(out.stdout);
    defer allocator.free(out.stderr);
    var words = std.mem.tokenizeAny(u8, out.stdout, " \r\n");
    if (!std.mem.eql(u8, words.next() orelse "", "curl")) return error.UnexpectedCurlVersion;
    var numbers = std.mem.splitScalar(u8, words.next() orelse return error.UnexpectedCurlVersion, '.');
    const major = try std.fmt.parseInt(u32, numbers.next().?, 10);
    const minor = try std.fmt.parseInt(u32, numbers.next() orelse return error.UnexpectedCurlVersion, 10);
    return major > 7 or (major == 7 and minor >= 84);
}

test "WebFetch #747: a text/markdown response comes back byte for byte" {
    try forEachPath(struct {
        fn check(arena: std.mem.Allocator, artifact_root: []const u8) !void {
            try expectFetched(try fetchTyped(arena, artifact_root, "text/markdown; charset=utf-8", ISSUE_BODY), ISSUE_BODY);
        }
    }.check);
}

test "WebFetch #747: a text/plain response comes back byte for byte" {
    try forEachPath(struct {
        fn check(arena: std.mem.Allocator, artifact_root: []const u8) !void {
            try expectFetched(try fetchTyped(arena, artifact_root, "text/plain; charset=utf-8", ISSUE_BODY), ISSUE_BODY);
        }
    }.check);
}

test "WebFetch #747: a text/html response is still converted to text" {
    try forEachPath(struct {
        fn check(arena: std.mem.Allocator, artifact_root: []const u8) !void {
            try expectFetched(try fetchTyped(arena, artifact_root, "text/html; charset=utf-8", ISSUE_BODY), ISSUE_BODY_AS_HTML_TEXT);
        }
    }.check);
}

test "WebFetch #747: a response without a Content-Type, or with an unrecognized one, is converted as before" {
    try forEachPath(struct {
        fn check(arena: std.mem.Allocator, artifact_root: []const u8) !void {
            for ([_]?[]const u8{ null, "application/octet-stream" }) |content_type| {
                try expectFetched(try fetchTyped(arena, artifact_root, content_type, ISSUE_BODY), ISSUE_BODY_AS_HTML_TEXT);
            }
        }
    }.check);
}

test "WebFetch #747: after a redirect, the final response's Content-Type decides" {
    try forEachPath(struct {
        fn check(arena: std.mem.Allocator, artifact_root: []const u8) !void {
            try expectFetched(try fetchAnswers(arena, artifact_root, "/start", &.{
                .{ .status = "302 Found", .content_type = "text/html; charset=utf-8", .location = "/install.md", .body = "<a href=\"/install.md\">Found</a>" },
                .{ .content_type = "text/markdown; charset=utf-8", .body = ISSUE_BODY },
            }), ISSUE_BODY);
            try expectFetched(try fetchAnswers(arena, artifact_root, "/start", &.{
                .{ .status = "302 Found", .content_type = "text/plain; charset=utf-8", .location = "/install.md", .body = "Found. Redirecting to /install.md" },
                .{ .content_type = "text/html; charset=utf-8", .body = ISSUE_BODY },
            }), ISSUE_BODY_AS_HTML_TEXT);
        }
    }.check);
}

test "WebFetch #747: after a redirect, a final response without a Content-Type is converted as before" {
    if (!try curlReportsFinalResponseHeaders()) return error.SkipZigTest;
    try forEachPath(struct {
        fn check(arena: std.mem.Allocator, artifact_root: []const u8) !void {
            try expectFetched(try fetchAnswers(arena, artifact_root, "/start", &.{
                .{ .status = "302 Found", .content_type = "text/plain; charset=utf-8", .location = "/install.md", .body = "Found. Redirecting to /install.md" },
                .{ .content_type = null, .body = ISSUE_BODY },
            }), ISSUE_BODY_AS_HTML_TEXT);
        }
    }.check);
}

test "WebFetch #747: text keeps its tabs and line breaks but no other control bytes" {
    try forEachPath(struct {
        fn check(arena: std.mem.Allocator, artifact_root: []const u8) !void {
            try expectFetched(
                try fetchTyped(arena, artifact_root, "text/plain", "ok\x1b]0;title\x07\x1b[2Jdone\r\n\tend\x00\x0c"),
                "ok]0;title[2Jdone\r\n\tend",
            );
            try expectFetched(try fetchTyped(arena, artifact_root, "text/plain", ""), "");
        }
    }.check);
}

test "WebFetch #747: a URL with braces and brackets is fetched as written, in one transfer" {
    try forEachPath(struct {
        fn check(arena: std.mem.Allocator, artifact_root: []const u8) !void {
            const target = "/install{1,2}.md?filter[status]=open";
            const fetched = try fetchAnswers(arena, artifact_root, target, &.{
                .{ .content_type = "text/markdown; charset=utf-8", .body = ISSUE_BODY },
            });
            try expectFetched(fetched, ISSUE_BODY);
            try std.testing.expectEqual(@as(usize, 1), fetched.requests);
            try std.testing.expectEqualStrings(target, fetched.first_target);
        }
    }.check);
}
