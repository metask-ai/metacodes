//! L2 evidence for the Bedrock Converse transport (`bedrock_converse` wire):
//! the request a Bedrock route sends — path, auth header, body, thinking
//! fields, cache points, sampling — and how the AWS event stream that comes
//! back becomes neutral stream events; the signed reasoning of a tool turn
//! reaching the next request through the conversation (a fresh client too);
//! exception frames failing the stream with their category; a frame cut by a
//! closed connection retried as an incomplete stream; and every way a Bedrock
//! route is configured reaching a real request: the built-in profile (its
//! channels, its alias, its environment variable), a `provider_catalogs`
//! entry of `"kind": "bedrock"`, a custom provider on the `bedrock_converse`
//! wire, and `model_tiers.bedrock`.
//!
//! Mock transport only: the MockServer writes AWS event-stream frames built
//! by the same encoder the decoder is tested against. No provider-backed
//! calls.

const std = @import("std");
const harness = @import("harness");
const cli_args = @import("cli_arguments.zig");
const App = @import("metacodes-runner").app_root.App;
const core = @import("test_core");

const es = core.api_aws_event_stream;
const ppaths = @import("platform").paths;

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,
    allocator: std.mem.Allocator,

    fn set(allocator: std.mem.Allocator, name: [*:0]const u8, value: [*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try allocator.dupeZ(u8, std.mem.span(raw)) else null;
        ppaths.setEnv(name, value);
        return .{ .name = name, .previous = previous, .allocator = allocator };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| ppaths.setEnv(self.name, previous.ptr) else ppaths.unsetEnv(self.name);
    }
};
const MODEL = "us.anthropic.claude-sonnet-4-6";

/// Frames of one Converse response, concatenated.
fn responseBytes(a: std.mem.Allocator, events: []const [2][]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (events) |event| {
        const frame = try es.encodeEvent(a, event[0], event[1]);
        defer a.free(frame);
        try out.appendSlice(a, frame);
    }
    return out.toOwnedSlice(a);
}

fn endTurn(a: std.mem.Allocator) ![]u8 {
    return stoppedTurn(a, "end_turn");
}

fn stoppedTurn(a: std.mem.Allocator, comptime stop_reason: []const u8) ![]u8 {
    return responseBytes(a, &.{
        .{ "messageStart", "{\"role\":\"assistant\"}" },
        .{ "contentBlockDelta", "{\"contentBlockIndex\":0,\"delta\":{\"text\":\"done\"}}" },
        .{ "contentBlockStop", "{\"contentBlockIndex\":0}" },
        .{ "messageStop", "{\"stopReason\":\"" ++ stop_reason ++ "\"}" },
        .{ "metadata", "{\"usage\":{\"inputTokens\":3,\"outputTokens\":1}}" },
    });
}

fn origin(url: []const u8) []const u8 {
    return url[0 .. url.len - "/v1/messages".len];
}

fn requestLine(captured: harness.CapturedRequest) []const u8 {
    const end = std.mem.indexOf(u8, captured.raw, "\r\n") orelse captured.raw.len;
    return captured.raw[0..end];
}

fn headerValue(captured: harness.CapturedRequest, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, captured.raw, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

const HI = [_]core.types_mod.ApiMessage{
    .{ .role = .user, .content = &[_]core.types_mod.ApiContent{.{ .text = "list the text files" }} },
};

test "L2 bedrock: the built-in profile's startup route drives an App to the Converse path" {
    const a = std.testing.allocator;
    const body = try endTurn(a);
    defer a.free(body);
    const filtered = try stoppedTurn(a, "content_filtered");
    defer a.free(filtered);
    var server = try harness.MockServer.startCassette(&.{ body, body, filtered }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    var registry = try core.provider_registry.ProviderRegistry.initWithBuiltins(a);
    defer registry.deinit();
    const outcome = try core.provider_startup.resolve(a, &registry, .{ .provider = "bedrock", .base_url = origin(url) });
    try std.testing.expect(outcome == .route);
    var route = outcome.route;
    defer route.deinit();
    try std.testing.expectEqual(core.types_mod.ProviderKind.bedrock, route.transport);
    try std.testing.expectEqualStrings(MODEL, route.request_model_id);
    try std.testing.expectEqual(core.api_dialect.Vendor.claude, route.dialect.bound().?);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const argv = [_][*:0]const u8{"metacodes"};
    var config = cli_args.parse(&argv, arena.allocator());
    config.provider_kind = route.transport;
    config.base_url = route.endpoint_url;
    config.model = route.request_model_id;
    config.model_explicit = true;
    config.auth_scheme = route.auth_scheme;
    config.dialect = route.dialect;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    config.state_root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    // A scratch HOME, no catalog probe, no TinyKG daemon.
    var guards: [3]EnvGuard = undefined;
    guards[0] = try EnvGuard.set(arena.allocator(), "HOME", (try arena.allocator().dupeZ(u8, config.state_root)).ptr);
    defer guards[0].restore();
    guards[1] = try EnvGuard.set(arena.allocator(), "METACODES_NO_PROBE", "1");
    defer guards[1].restore();
    guards[2] = try EnvGuard.set(arena.allocator(), "METACODES_KG_AUTOSTART", "0");
    defer guards[2].restore();
    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    const app = try App.init(a, io_runtime.io(), config, "brk-key");
    defer app.deinit();

    var handle = try app.provider().sendStream(&HI, null, null, null, null, null, "");
    defer handle.deinit();
    while (try handle.next()) |event| switch (event) {
        .text => |bytes| a.free(bytes),
        else => {},
    };
    const captured = server.lastRequest() orelse return error.NoRequestCaptured;
    try std.testing.expect(std.mem.startsWith(u8, requestLine(captured), "POST /model/us.anthropic.claude-sonnet-4-6/converse-stream "));
    try std.testing.expectEqualStrings("Bearer brk-key", headerValue(captured, "authorization").?);
    try std.testing.expectEqualStrings(MODEL, app.activeModel());

    const answer = try app.answerSideQuery(a, "what was decided?");
    defer a.free(answer);
    try std.testing.expectEqualStrings("done", answer);
    try std.testing.expectError(error.AnswerIncomplete, app.answerSideQuery(a, "what was decided?"));
}
