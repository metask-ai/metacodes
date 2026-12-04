const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const abi = @import("agentcore-abi");
const sdk = @import("agentcore-sdk");
const cc = @import("cc");
const state_root = @import("metacodes-base").util.state_root;
const time = @import("metacodes-base").util.time;
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;
const mcp = cc.repl_loop.mcp_status;
const wire = sdk.types;
const a = std.testing.allocator;

const MOCK_MCP = "zig-out/bin/mock_mcp_abi_server";

const reply =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    state: []const u8,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    home: ?[:0]u8,

    fn init(self: *Fixture) !void {
        state_root.resetForTest();
        abi.runtime_settings.resetForTest();
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = std.heap.ArenaAllocator.init(a),
            .root = undefined,
            .state = undefined,
            .api = undefined,
            .runtime = undefined,
            .home = if (std.c.getenv("HOME")) |raw| try a.dupeZ(u8, std.mem.span(raw)) else null,
        };
        errdefer self.tmp.cleanup();
        errdefer self.arena.deinit();
        const scratch = self.arena.allocator();
        var path: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try scratch.dupe(u8, path[0..try self.tmp.dir.realPath(std.testing.io, &path)]);
        ppaths.setEnv("HOME", (try scratch.dupeZ(u8, self.root)).ptr);
        try self.tmp.dir.createDirPath(std.testing.io, ".metacodes");
        self.state = try std.fs.path.join(scratch, &.{ self.root, ".metacodes" });
        var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const mock = try std.fs.path.join(scratch, &.{ pfs.getCwd(&cwd_buffer) orelse return error.NoCwd, MOCK_MCP });
        const config = try std.fmt.allocPrint(scratch, "{{\"mcpServers\":{{\"many\":{{\"command\":\"{s}\",\"args\":[\"--extra-tools\",\"2\"]}},\"gone\":{{\"command\":\"{s}/not-installed-mcp-server\"}}}}}}", .{ mock, self.root });
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".metacodes/config.json", .data = config });
        self.api = try sdk.Api.discover();
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(self.state);
        var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
        runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        runtime_config.settings = &settings;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        var runtime: ?*wire.RuntimeHandle = null;
        try std.testing.expectEqual(wire.STATUS_OK, self.api.runtime().create()(&runtime_config, null, &runtime, &diagnostic));
        self.runtime = runtime.?;
    }

    fn deinit(self: *Fixture) void {
        std.debug.assert(cc.abi_session.retryDeferredCloses());
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        std.debug.assert(self.api.runtime().destroy()(self.runtime, &diagnostic) == wire.STATUS_OK);
        self.api.bufferRelease()(&diagnostic);
        if (self.home) |home| {
            ppaths.setEnv("HOME", home.ptr);
            a.free(home);
        } else ppaths.unsetEnv("HOME");
        self.arena.deinit();
        self.tmp.cleanup();
        abi.runtime_settings.resetForTest();
        state_root.resetForTest();
    }

    fn client(self: *Fixture) mcp.Client {
        return .{ .api = self.api, .runtime = self.runtime, .workspace_root = self.root };
    }

    fn waitReady(self: *Fixture) !mcp.Status {
        var reader = self.client();
        const deadline = time.nowMs() + 15_000;
        while (true) {
            var status = try reader.read(a);
            if (status.ready()) return status;
            status.deinit();
            if (time.nowMs() >= deadline) return error.McpNeverSettled;
            time.sleepMs(20);
        }
    }
};

fn runOptions() wire.RunOptionsV1 {
    var value = std.mem.zeroes(wire.RunOptionsV1);
    value.struct_size = @sizeOf(wire.RunOptionsV1);
    value.max_turns = 2;
    return value;
}

test "L2 REPL /mcp connects the configured servers, reports each one's state, and a connected server's tools reach the model" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply}, 0);
    defer server.stop();

    var client = fixture.client();
    try std.testing.expectError(error.Refused, client.read(a));
    try client.connect(a, null);
    try std.testing.expectError(error.Busy, client.connect(a, null));
    var status = try fixture.waitReady();
    defer status.deinit();
    try std.testing.expectEqual(@as(u64, 2), status.configured.total);
    try std.testing.expectEqual(@as(u64, 2), status.configured.settled);
    try std.testing.expectEqual(@as(u64, 1), status.configured.failed);
    for (status.configured.servers) |entry| {
        if (std.mem.eql(u8, entry.name, "many")) {
            try std.testing.expectEqual(mcp.ServerState.connected, entry.state);
            try std.testing.expect(entry.tool_count > 0);
        } else {
            try std.testing.expectEqualStrings("gone", entry.name);
            try std.testing.expectEqual(mcp.ServerState.failed, entry.state);
            try std.testing.expect(entry.detail != null);
        }
    }

    var frontend = try cc.repl_foreground.Frontend.open(a, fixture.api, fixture.runtime, .{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
        .api_key = "test-key",
        .base_url = try server.urlOwned(fixture.arena.allocator()),
        .workspace_root = fixture.root,
        .workspace_home = fixture.root,
        .model = "test-model",
        .new_session_id = "00112233445566778899aabb",
        .run_policy_json = "{\"configured_mcp\":true}",
        .reload_hooks = false,
    }, .{ .ctx = &fixture, .send = struct {
        fn ignore(_: *anyopaque, _: []const u8) void {}
    }.ignore });
    defer frontend.close() catch unreachable;
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    _ = try frontend.run(.{ .text = &.{"use the tools"} }, runOptions(), &queue, .{});
    const sent = (server.requestAt(0) orelse return error.MissingRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"name\":\"mcp__many__echo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"name\":\"mcp__gone__") == null);

    try client.connect(a, "many");
    var again = try fixture.waitReady();
    defer again.deinit();
    try std.testing.expectError(error.Refused, client.connect(a, "not-configured"));
}
