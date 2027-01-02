//! MCP 端到端测试：spawn mock_mcp_server → initialize → tools/list → tools/call。

const std = @import("std");
const cc = @import("test_core");
const pfs = @import("platform").fs;
const sync = @import("platform").sync;

fn dispatchOk(ctx: *const cc.tools.ToolContext, name: []const u8, args: []const u8) ![]u8 {
    var outcome = try cc.tools.dispatch(ctx, name, args);
    return switch (outcome) {
        .ok => |*body| (try body.takeModelBytes(ctx.allocator)).bytes,
        else => {
            outcome.deinit(ctx.allocator);
            return error.UnexpectedDispatchOutcome;
        },
    };
}

fn expectedSizedResourceResult(allocator: std.mem.Allocator, payload_bytes: usize) ![]u8 {
    const payload = try allocator.alloc(u8, payload_bytes);
    defer allocator.free(payload);
    @memset(payload, 's');
    return std.fmt.allocPrint(
        allocator,
        "{{\"contents\":[{{\"uri\":\"mock://sized/{d}\",\"mimeType\":\"text/plain\",\"text\":\"{s}\"}}]}}",
        .{ payload_bytes, payload },
    );
}

fn fillSessionArtifactQuota(allocator: std.mem.Allocator, root: []const u8) !void {
    const seed = try cc.tool_result_artifact.persist(allocator, root, "seed");
    _ = seed;
    const filler = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/tool-results/sha256/quota-fixture.blob",
        .{root},
        0,
    );
    defer allocator.free(filler);
    const fd = pfs.open(
        filler.ptr,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true },
        0o600,
    );
    if (fd < 0) return error.QuotaFixtureOpenFailed;
    defer _ = pfs.close(fd);
    try pfs.setSize(fd, cc.tool_result_artifact.MAX_SESSION_BYTES);
}

const ExpectedBody = enum { inline_body, artifact, structured_error };

/// The caller owns `root` (a temporary session root): since #65 a result above
/// the per-result budget comes back *sealed*, with its private file under that
/// root, so the root has to outlive the call for the assertions to publish it.
fn readResourceBody(
    root: []const u8,
    uri: []const u8,
    server_hint: bool,
    fill_quota: bool,
) !cc.tools.ToolResultBody {
    const allocator = std.testing.allocator;
    if (fill_quota) try fillSessionArtifactQuota(allocator, root);
    const mock_path: [*:0]const u8 = "zig-out/bin/mock_mcp_server";
    const argv = [_]?[*:0]const u8{ mock_path, null };
    var client = try cc.mcp_client.McpClient.connect(allocator, argv[0..]);
    defer client.close();

    const server_name = try allocator.dupe(u8, "mock");
    defer allocator.free(server_name);
    var entries = [_]cc.mcp_session.McpSessionEntry{.{
        .name = server_name,
        .client = &client,
        .session = cc.mcp_registry_bridge.McpSession.init(allocator, &client),
    }};
    defer entries[0].session.deinit();
    var sessions: []cc.mcp_session.McpSessionEntry = entries[0..];
    const budget = cc.result_budget.Budget.fromModel(200_000);
    try std.testing.expectEqual(@as(usize, 25_000), budget.per_result_bytes);
    var ctx = cc.tools.ToolContext.simple(allocator);
    ctx.artifact_root = root;
    ctx.result_budget = budget;
    ctx.mcp_sessions = &sessions;

    var args: std.Io.Writer.Allocating = .init(allocator);
    defer args.deinit();
    try args.writer.writeAll("{\"uri\":");
    try std.json.Stringify.encodeJsonString(uri, .{}, &args.writer);
    if (server_hint) try args.writer.writeAll(",\"server\":\"mock\"");
    try args.writer.writeByte('}');

    var outcome = try cc.tools.dispatch(&ctx, "ReadMcpResourceTool", args.written());
    return switch (outcome) {
        .ok => |body| body,
        else => {
            outcome.deinit(allocator);
            return error.UnexpectedResourceReadOutcome;
        },
    };
}

/// What the agent loop does with a sealed body at the batch commit boundary:
/// the rendered envelope is the slot content, `publishSealedResults` then
/// publishes the handle or applies the failure policy.
const Committed = struct {
    content: []u8,
    is_error: bool,
    fn deinit(self: *Committed, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
    }
};

fn commitSealedBody(allocator: std.mem.Allocator, body: *cc.tools.ToolResultBody) !Committed {
    var rendered = try body.render(allocator);
    defer rendered.deinit(allocator);
    var slots = [_]cc.tool_exec.Slot{.{
        .decision = .run,
        .name = "ReadMcpResourceTool",
        .id = "sid",
        .input = "{}",
        .content = try allocator.dupe(u8, rendered.bytes),
        .sealed = body.takeSealedHandles(),
    }};
    errdefer for (&slots) |*slot| slot.deinit(allocator);
    try cc.tool_exec.publishSealedResults(&slots, allocator, .{ .bytes = [_]u8{'0'} ** 12 });
    const content = slots[0].content.?;
    slots[0].content = null;
    const is_error = slots[0].is_error;
    for (&slots) |*slot| slot.deinit(allocator);
    return .{ .content = content, .is_error = is_error };
}

fn expectSizedResourceBody(
    expected_result_bytes: usize,
    expected_body: ExpectedBody,
    fill_quota: bool,
    server_hint: bool,
) !void {
    const allocator = std.testing.allocator;
    const overhead_fixture = try expectedSizedResourceResult(allocator, expected_result_bytes);
    defer allocator.free(overhead_fixture);
    const envelope_overhead = overhead_fixture.len - expected_result_bytes;
    const payload_bytes = expected_result_bytes - envelope_overhead;
    const uri = try std.fmt.allocPrint(
        allocator,
        "mock://sized/{d}",
        .{payload_bytes},
    );
    defer allocator.free(uri);
    const expected = try expectedSizedResourceResult(allocator, payload_bytes);
    defer allocator.free(expected);
    try std.testing.expectEqual(expected_result_bytes, expected.len);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var body = try readResourceBody(root, uri, server_hint, fill_quota);
    defer body.deinit(allocator);
    switch (expected_body) {
        .artifact => {
            // Above the per-result budget and below the frame limit the
            // client seals the result during the call; the agent loop
            // publishes it at the batch commit boundary (#65). The receipt
            // and the model-visible preview are fixed at seal time.
            try std.testing.expect(body == .sealed);
            try std.testing.expect(body.sealed.media_type == .json);
            try std.testing.expectEqual(@as(u64, expected.len), body.sealed.spool.receipt().bytes);
            const preview = body.sealed.spool.previewValue();
            try std.testing.expectEqualStrings(
                expected[0..preview.head_len],
                preview.headSlice(),
            );
        },
        .inline_body => {
            if (body == .sealed) {
                // Above the per-result budget the client seals (#65); the
                // inline-retention policy it used to apply when publication
                // failed during the call now runs at the batch commit
                // boundary. Drive that boundary: with the quota full the
                // publication fails, and bytes within the client's frame
                // limit come back inline, exactly as before.
                var committed = try commitSealedBody(allocator, &body);
                defer committed.deinit(allocator);
                try std.testing.expect(!committed.is_error);
                try std.testing.expectEqualStrings(expected, committed.content);
            } else {
                try std.testing.expect(body == .@"inline");
                try std.testing.expectEqualStrings(expected, body.@"inline".bytes);
            }
        },
        .structured_error => {
            // Above the frame limit the response goes through the projector,
            // which seals the result range (#73). With the quota full the
            // batch commit boundary cannot publish it, and 1.1 MB is above the
            // inline-retention ceiling, so the slot becomes the bounded
            // `ArtifactPublishFailed` tool error — fail closed, as the
            // projector's `resource_limit` structured error was before.
            try std.testing.expect(body == .sealed);
            var committed = try commitSealedBody(allocator, &body);
            defer committed.deinit(allocator);
            try std.testing.expect(committed.is_error);
            // `ArtifactPublishFailed` renders as the `io_error` tool error whose
            // detail names the boundary.
            try std.testing.expect(std.mem.indexOf(u8, committed.content, "\"io_error\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, committed.content, "failed at the batch commit boundary") != null);
            try std.testing.expect(std.mem.indexOf(u8, committed.content, "failed at the batch commit boundary") != null);
        },
    }
}

test "MCP budget: resources/read publishes result above caller per-result budget" {
    try expectSizedResourceBody(30_000, .artifact, false, true);
}

test "MCP budget: resources/read inlines result at caller per-result budget" {
    try expectSizedResourceBody(25_000, .inline_body, false, true);
}

test "MCP budget: resources/read retains bounded result inline when publication fails" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try expectSizedResourceBody(30_000, .inline_body, true, true);
}

test "MCP budget: resources/read retains result inline up to the frame limit when publication fails" {
    // Between PER_RESULT_MAX_BYTES and the 1MB frame limit the bytes are
    // already in memory; before the threshold change this band was always
    // inline, so a full store must not turn it into a tool error now.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try expectSizedResourceBody(120_000, .inline_body, true, true);
}

test "MCP budget: resources/read above the frame limit fails closed when publication fails" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try expectSizedResourceBody(1_100_000, .structured_error, true, true);
}

test "MCP unhinted read returns local storage failure" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try expectSizedResourceBody(1_100_000, .structured_error, true, false);
}

test "MCP unhinted read remote error falls through with detail" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var body = try readResourceBody(root, "mock://sized/notanumber", false, false);
    defer body.deinit(allocator);
    try std.testing.expect(body == .@"inline");

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body.@"inline".bytes, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    const error_value = parsed.value.object.get("error") orelse
        return error.MissingResourceError;
    try std.testing.expect(error_value == .string);
    try std.testing.expectEqualStrings("resource_not_found", error_value.string);
    const last_err = parsed.value.object.get("last_err") orelse
        return error.MissingLastResourceError;
    try std.testing.expect(last_err == .string);
    try std.testing.expectEqualStrings("remote_error", last_err.string);
    const detail = parsed.value.object.get("last_error_detail") orelse
        return error.MissingLastResourceErrorDetail;
    try std.testing.expect(detail == .string);
    try std.testing.expect(detail.string.len != 0);
    try std.testing.expect(std.mem.indexOf(u8, detail.string, "Invalid sized resource URI") != null);
}

test "MCP unhinted read clears stale detail after Zig error" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const mock_path: [*:0]const u8 = "zig-out/bin/mock_mcp_server";
    const argv = [_]?[*:0]const u8{ mock_path, null };
    var first_client = try cc.mcp_client.McpClient.connect(allocator, argv[0..]);
    defer first_client.close();
    var second_client = try cc.mcp_client.McpClient.connect(allocator, argv[0..]);
    var second_client_closed = false;
    defer if (!second_client_closed) second_client.close();

    const first_name = try allocator.dupe(u8, "first");
    defer allocator.free(first_name);
    const second_name = try allocator.dupe(u8, "second");
    defer allocator.free(second_name);
    var entries = [_]cc.mcp_session.McpSessionEntry{
        .{
            .name = first_name,
            .client = &first_client,
            .session = cc.mcp_registry_bridge.McpSession.init(allocator, &first_client),
        },
        .{
            .name = second_name,
            .client = &second_client,
            .session = cc.mcp_registry_bridge.McpSession.init(allocator, &second_client),
        },
    };
    defer entries[0].session.deinit();
    defer entries[1].session.deinit();
    second_client.close();
    second_client_closed = true;

    var sessions: []cc.mcp_session.McpSessionEntry = entries[0..];
    var ctx = cc.tools.ToolContext.simple(allocator);
    ctx.artifact_root = root;
    ctx.mcp_sessions = &sessions;
    var outcome = try cc.tools.dispatch(
        &ctx,
        "ReadMcpResourceTool",
        "{\"uri\":\"mock://sized/notanumber\"}",
    );
    defer outcome.deinit(allocator);
    const body = switch (outcome) {
        .ok => |*value| value,
        else => return error.UnexpectedResourceReadOutcome,
    };
    try std.testing.expect(body.* == .@"inline");

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body.@"inline".bytes, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    const error_value = parsed.value.object.get("error") orelse
        return error.MissingResourceError;
    try std.testing.expect(error_value == .string);
    try std.testing.expectEqualStrings("resource_not_found", error_value.string);
    const last_err = parsed.value.object.get("last_err") orelse
        return error.MissingLastResourceError;
    try std.testing.expect(last_err == .string);
    try std.testing.expectEqualStrings("McpInstanceUnavailable", last_err.string);
    try std.testing.expect(parsed.value.object.get("last_error_detail") == null);
}

test "MCP: full cycle initialize + listTools + callTool echo" {
    const a = std.testing.allocator;
    const mock_path: [*:0]const u8 = "zig-out/bin/mock_mcp_server";
    const argv = [_]?[*:0]const u8{ mock_path, null };

    // connect 内做了 initialize
    var client = cc.mcp_client.McpClient.connect(a, argv[0..]) catch |err| {
        std.debug.print("McpClient.connect failed: {s}\n", .{@errorName(err)});
        return err;
    };
    defer client.close();

    // listTools：期望包含 "echo"
    const tools_json = try client.listTools();
    defer a.free(tools_json);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "echo") != null);

    // callTool echo
    const result = try client.callTool("echo", "{\"message\":\"hello mcp\"}");
    defer a.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "hello mcp") != null);
}

const ConcurrentStart = struct {
    mutex: sync.Mutex = .{},
    cond: sync.Condition = .{},
    ready: usize = 0,
    go: bool = false,

    fn wait(self: *ConcurrentStart) void {
        self.mutex.lock();
        self.ready += 1;
        self.cond.broadcast();
        while (!self.go) self.cond.wait(&self.mutex);
        self.mutex.unlock();
    }
};

const ConcurrentCall = struct {
    client: *cc.mcp_client.McpClient,
    start: *ConcurrentStart,
    message: []const u8,
    output: ?[]u8 = null,

    fn run(self: *ConcurrentCall) void {
        self.start.wait();
        const args = std.fmt.allocPrint(std.heap.c_allocator, "{{\"message\":\"{s}\"}}", .{self.message}) catch return;
        defer std.heap.c_allocator.free(args);
        self.output = self.client.callTool("slow_echo", args) catch null;
    }
};

test "MCP: parallel tool calls serialize one stdio JSON-RPC stream" {
    const a = std.heap.c_allocator;
    const mock_path: [*:0]const u8 = "zig-out/bin/mock_mcp_server";
    const argv = [_]?[*:0]const u8{ mock_path, null };
    var client = try cc.mcp_client.McpClient.connect(a, argv[0..]);
    defer client.close();

    var start = ConcurrentStart{};
    var first = ConcurrentCall{ .client = &client, .start = &start, .message = "first" };
    var second = ConcurrentCall{ .client = &client, .start = &start, .message = "second" };
    const t1 = try std.Thread.spawn(.{}, ConcurrentCall.run, .{&first});
    const t2 = try std.Thread.spawn(.{}, ConcurrentCall.run, .{&second});

    start.mutex.lock();
    while (start.ready != 2) start.cond.wait(&start.mutex);
    start.go = true;
    start.cond.broadcast();
    start.mutex.unlock();

    t1.join();
    t2.join();
    const first_out = first.output orelse return error.FirstConcurrentMcpCallFailed;
    defer a.free(first_out);
    const second_out = second.output orelse return error.SecondConcurrentMcpCallFailed;
    defer a.free(second_out);
    try std.testing.expect(std.mem.indexOf(u8, first_out, "first") != null);
    try std.testing.expect(std.mem.indexOf(u8, second_out, "second") != null);
}

fn elicitAcceptHandler(ctx: *anyopaque, _: []const u8, alloc: std.mem.Allocator) ?[]u8 {
    const called: *bool = @ptrCast(ctx);
    called.* = true;
    return alloc.dupe(u8, "{\"answer\":\"yes\"}") catch null;
}

test "MCP P0.3: elicitation 往返 — server 发 elicitation/create,client handler accept,tool 完成" {
    const a = std.testing.allocator;
    const mock_path: [*:0]const u8 = "zig-out/bin/mock_mcp_server";
    const argv = [_]?[*:0]const u8{ mock_path, null };
    var handler_called = false;
    var client = cc.mcp_client.McpClient.connectWith(a, .{
        .spawn = .{ .argv = argv[0..] },
        .elicit = .{ .ctx = @ptrCast(&handler_called), .handleFn = elicitAcceptHandler },
    }) catch |err| {
        std.debug.print("connect failed: {s}\n", .{@errorName(err)});
        return err;
    };
    defer client.close();
    // callTool "elicit" → server 中途发 elicitation/create → client handler 应答 accept → server 回结果。
    const result = try client.callTool("elicit", "{}");
    defer a.free(result);
    try std.testing.expect(handler_called); // 回调确实被调
    try std.testing.expect(std.mem.indexOf(u8, result, "elicited:accept") != null); // server 收到 accept 并完成
}

test "MCP P0.3: 无 elicitation handler → 自动 decline,tool 仍完成(不 hang,不破协议)" {
    const a = std.testing.allocator;
    const mock_path: [*:0]const u8 = "zig-out/bin/mock_mcp_server";
    const argv = [_]?[*:0]const u8{ mock_path, null };
    var client = cc.mcp_client.McpClient.connect(a, argv[0..]) catch return;
    defer client.close();
    // 不设 handler → elicitation/create 被自动 decline。tool 仍拿到响应(不因未处理 server 请求而卡死)。
    const result = try client.callTool("elicit", "{}");
    defer a.free(result);
    try std.testing.expect(std.mem.indexOf(u8, result, "elicited:decline") != null);
}

test "MCP: dispatch via DynRegistry routes mcp__mock__echo to MCP server" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const mock_path: [*:0]const u8 = "zig-out/bin/mock_mcp_server";
    const argv = [_]?[*:0]const u8{ mock_path, null };

    var client = try cc.mcp_client.McpClient.connect(a, argv[0..]);
    defer client.close();

    var dyn = cc.tools_dynamic.DynRegistry.init(a);
    defer dyn.deinit();
    var session = cc.mcp_registry_bridge.McpSession.init(a, &client);
    defer session.deinit();
    try session.registerTools(&dyn, "mock");

    // 现在 dispatch 应当能找到 mcp__mock__echo 并调用,得到包含 "hi via dispatch" 的结果
    var ctx = cc.tools.ToolContext.simple(a);
    ctx.artifact_root = root;
    ctx.dyn_registry = &dyn;
    const out = try dispatchOk(&ctx, "mcp__mock__echo", "{\"message\":\"hi via dispatch\"}");
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "hi via dispatch") != null);
}

test "MCP: CLI stdio captures 17MiB from byte zero and dispatch preserves typed artifact" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const mock_path: [*:0]const u8 = "zig-out/bin/mock_mcp_server";
    const argv = [_]?[*:0]const u8{ mock_path, null };
    var client = try cc.mcp_client.McpClient.connect(a, argv[0..]);
    defer client.close();
    var dyn = cc.tools_dynamic.DynRegistry.init(a);
    defer dyn.deinit();
    var session = cc.mcp_registry_bridge.McpSession.init(a, &client);
    defer session.deinit();
    try session.registerTools(&dyn, "mock");
    const entry = dyn.find("mcp__mock__large") orelse return error.MissingLargeMcpTool;
    try std.testing.expect(entry.executor == .result_body);
    var ctx = cc.tools.ToolContext.simple(a);
    ctx.artifact_root = root;
    var body = try entry.execute(&ctx, "{}");
    defer body.deinit(a);
    // Above the frame limit the projector seals the result range (#73); the
    // envelope is rendered below, the blob exists once published.
    try std.testing.expect(body == .sealed);
    try std.testing.expect(body.sealed.spool.receipt().bytes > 17 * 1024 * 1024);
    var large = body.takeSealed().?;
    defer large.spool.deinit();
    const large_completed = try large.spool.publish();
    body = .{ .artifact = .{ .stored = large_completed.receipt, .preview = large_completed.preview, .media_type = .json } };
    var first = try cc.tool_result_artifact.readChunk(
        a,
        root,
        large_completed.receipt.id(),
        0,
        128,
    );
    defer first.deinit();
    try std.testing.expect(std.mem.startsWith(u8, first.bytes, "{\"content\""));
    try std.testing.expect(std.mem.indexOf(u8, first.bytes, "jsonrpc") == null);
    var rendered = try body.render(a);
    defer rendered.deinit(a);
    try std.testing.expect(rendered.bytes.len < 16 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, rendered.bytes, "ReadArtifact") != null);
}

test "MCP: registerResourceTools adds list_resources + read_resource" {
    const a = std.testing.allocator;
    const mock_path: [*:0]const u8 = "zig-out/bin/mock_mcp_server";
    const argv = [_]?[*:0]const u8{ mock_path, null };

    var client = try cc.mcp_client.McpClient.connect(a, argv[0..]);
    defer client.close();

    var dyn = cc.tools_dynamic.DynRegistry.init(a);
    defer dyn.deinit();
    var session = cc.mcp_registry_bridge.McpSession.init(a, &client);
    defer session.deinit();
    try session.registerResourceTools(&dyn, "mock");

    try std.testing.expect(dyn.find("mcp__mock__list_resources") != null);
    try std.testing.expect(dyn.find("mcp__mock__read_resource") != null);
}

test "MCP: static resource tools preserve byte-zero artifact recovery" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const mock_path: [*:0]const u8 = "zig-out/bin/mock_mcp_server";
    const argv = [_]?[*:0]const u8{ mock_path, null };
    var client = try cc.mcp_client.McpClient.connect(a, argv[0..]);
    defer client.close();

    const server_name = try a.dupe(u8, "mock");
    defer a.free(server_name);
    var entries = [_]cc.mcp_session.McpSessionEntry{.{
        .name = server_name,
        .client = &client,
        .session = cc.mcp_registry_bridge.McpSession.init(a, &client),
    }};
    defer entries[0].session.deinit();
    var sessions: []cc.mcp_session.McpSessionEntry = entries[0..];
    var ctx = cc.tools.ToolContext.simple(a);
    ctx.artifact_root = root;
    ctx.mcp_sessions = &sessions;

    var listed = try cc.tools.dispatch(&ctx, "ListMcpResourcesTool", "{}");
    defer listed.deinit(a);
    switch (listed) {
        .ok => |body| switch (body) {
            .@"inline" => |result| {
                try std.testing.expect(std.mem.indexOf(u8, result.bytes, "mock://large") != null);
                try std.testing.expect(std.mem.indexOf(u8, result.bytes, "\"server\":\"mock\"") != null);
            },
            else => return error.UnexpectedResourceListBody,
        },
        else => return error.UnexpectedResourceListOutcome,
    }

    var read = try cc.tools.dispatch(
        &ctx,
        "ReadMcpResourceTool",
        "{\"uri\":\"mock://large\",\"server\":\"mock\"}",
    );
    defer read.deinit(a);
    const body = switch (read) {
        .ok => |*value| value,
        else => return error.UnexpectedResourceReadOutcome,
    };
    try std.testing.expect(body.* == .sealed);
    try std.testing.expect(body.sealed.spool.receipt().bytes > 17 * 1024 * 1024);
    try std.testing.expect(body.sealed.capture_complete);
    var large = body.takeSealed().?;
    defer large.spool.deinit();
    const large_completed = try large.spool.publish();
    var tail = try cc.tool_result_artifact.readChunk(
        a,
        root,
        large_completed.receipt.id(),
        large_completed.receipt.bytes - 64,
        64,
    );
    defer tail.deinit();
    try std.testing.expect(std.mem.indexOf(u8, tail.bytes, "RESOURCE_TAIL") != null);
}

fn copyExecutableForMcpTest(src_path: []const u8, dst_path: []const u8) !void {
    var src_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    var dst_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const src_z = try std.fmt.bufPrintZ(&src_buf, "{s}", .{src_path});
    const dst_z = try std.fmt.bufPrintZ(&dst_buf, "{s}", .{dst_path});
    const in_fd = pfs.open(src_z.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (in_fd < 0) return error.OpenMockMcpFailed;
    defer pfs.close(in_fd);
    const out_fd = pfs.open(dst_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o755);
    if (out_fd < 0) return error.CreateMockMcpCopyFailed;
    defer pfs.close(out_fd);
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = pfs.read(in_fd, &buf);
        if (n < 0) return error.ReadMockMcpFailed;
        if (n == 0) break;
        if (!pfs.writeAll(out_fd, buf[0..@intCast(n)])) return error.WriteMockMcpFailed;
    }
    if (@import("builtin").os.tag != .windows) {
        _ = pfs.chmod(dst_z.ptr, 0o755);
    }
}

fn noopMcpRegister(_: *anyopaque, _: cc.mcp_config.Server, _: *cc.mcp_client.McpClient, _: []const u8) anyerror!usize {
    return 0;
}

const SpawnProbeEnvResult = struct {
    name: []const u8,
    present: bool,
    value: []const u8,
};

fn extractMcpFirstText(alloc: std.mem.Allocator, raw_result_json: []const u8) ![]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw_result_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.ExpectedMcpResultObject;
    const content_val = parsed.value.object.get("content") orelse return error.MissingMcpContent;
    if (content_val != .array or content_val.array.items.len == 0) return error.EmptyMcpContent;
    const first = content_val.array.items[0];
    if (first != .object) return error.ExpectedMcpContentItemObject;
    const text_val = first.object.get("text") orelse return error.MissingMcpContentText;
    if (text_val != .string) return error.ExpectedMcpTextString;
    return alloc.dupe(u8, text_val.string);
}

fn dispatchProbeArgv(
    alloc: std.mem.Allocator,
    tool_ctx: *const cc.tools.ToolContext,
    tool_name: []const u8,
) !std.json.Parsed([]const []const u8) {
    const raw = try dispatchOk(tool_ctx, tool_name, "{}");
    defer alloc.free(raw);
    const text = try extractMcpFirstText(alloc, raw);
    defer alloc.free(text);
    return std.json.parseFromSlice([]const []const u8, alloc, text, .{ .allocate = .alloc_always });
}

fn dispatchProbeEnv(
    alloc: std.mem.Allocator,
    tool_ctx: *const cc.tools.ToolContext,
    tool_name: []const u8,
    env_key: []const u8,
) !std.json.Parsed(SpawnProbeEnvResult) {
    var req: std.Io.Writer.Allocating = .init(alloc);
    defer req.deinit();
    try req.writer.writeAll("{\"name\":");
    try std.json.Stringify.encodeJsonString(env_key, .{}, &req.writer);
    try req.writer.writeByte('}');
    const raw = try dispatchOk(tool_ctx, tool_name, req.written());
    defer alloc.free(raw);
    const text = try extractMcpFirstText(alloc, raw);
    defer alloc.free(text);
    return std.json.parseFromSlice(SpawnProbeEnvResult, alloc, text, .{ .allocate = .alloc_always });
}

test "MCP spawn probe: dispatchOk JSON deserializes trailing-backslash and Unicode argv and UTF-8 env" {
    const builtin = @import("builtin");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(std.testing.io, "state");
    try tmp.dir.createDirPath(std.testing.io, "home");
    try tmp.dir.createDirPath(std.testing.io, "codex");
    try tmp.dir.createDirPath(std.testing.io, "bin");
    try tmp.dir.createDirPath(std.testing.io, "work");

    const probe_src = if (builtin.os.tag == .windows) "zig-out/bin/mock_mcp_spawn_probe.exe" else "zig-out/bin/mock_mcp_spawn_probe";
    const probe_dst_name = if (builtin.os.tag == .windows) "probe_srv.exe" else "probe_srv";
    const probe_dst = try std.fs.path.join(arena, &.{ root, "bin", probe_dst_name });
    try copyExecutableForMcpTest(probe_src, probe_dst);

    const arg_pkg = "@scope/pkg@1.0.0";
    const arg_win_trailing = "C:\\Program Files (x86)\\My Repo\\";
    const arg_unicode = "C:\\Users\\张三\\项目 (1)";

    var cfg_json: std.Io.Writer.Allocating = .init(arena);
    try cfg_json.writer.writeAll("{\"mcpServers\":{\"probesrv\":{\"command\":\"probe_srv\",\"args\":[\"-y\",");
    try std.json.Stringify.encodeJsonString(arg_pkg, .{}, &cfg_json.writer);
    try cfg_json.writer.writeByte(',');
    try std.json.Stringify.encodeJsonString(arg_win_trailing, .{}, &cfg_json.writer);
    try cfg_json.writer.writeByte(',');
    try std.json.Stringify.encodeJsonString(arg_unicode, .{}, &cfg_json.writer);
    try cfg_json.writer.writeAll("],\"env\":{\"MCP_PROBE_MARKER\":\"unicode-marker-张三\\\\ok\"}}}}");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "state/config.json", .data = cfg_json.written() });

    const bin_dir = try std.fs.path.join(arena, &.{ root, "bin" });
    const path_entry = try std.fmt.allocPrintSentinel(arena, "PATH={s}", .{bin_dir}, 0);
    const env = cc.mcp_config.Environment{ .entries = &.{ path_entry, "PATHEXT=.COM;.EXE;.BAT;.CMD" } };

    const inputs = cc.mcp_startup.Startup.Inputs{
        .io = std.testing.io,
        .state_root = try std.fs.path.join(arena, &.{ root, "state" }),
        .home = try std.fs.path.join(arena, &.{ root, "home" }),
        .cwd = try std.fs.path.join(arena, &.{ root, "work" }),
        .workspace_root = try std.fs.path.join(arena, &.{ root, "work" }),
        .codex_home = try std.fs.path.join(arena, &.{ root, "codex" }),
        .server_logs = false,
    };
    const resolved = try cc.mcp_config.load(arena, cc.mcp_startup.Startup.loadInputs(inputs, env));
    var status_counters: cc.mcp_startup.Status = .{};
    const startup = try cc.mcp_startup.Startup.prepareFrom(arena, &status_counters, inputs, resolved, env);
    startup.start();
    startup.join();

    try std.testing.expectEqual(@as(usize, 1), startup.jobs.len);
    var registry = cc.tools_dynamic.DynRegistry.init(a);
    defer registry.deinit();
    var sessions: std.ArrayList(cc.mcp_session.McpSessionEntry) = .empty;
    defer {
        for (sessions.items) |*s| {
            s.session.deinit();
            s.client.close();
            a.destroy(s.client);
            a.free(s.name);
        }
        sessions.deinit(a);
    }
    const RegCtx = struct {
        gpa: std.mem.Allocator,
        reg: *cc.tools_dynamic.DynRegistry,
        sess: *std.ArrayList(cc.mcp_session.McpSessionEntry),
        fn call(raw: *anyopaque, srv: cc.mcp_config.Server, cl: *cc.mcp_client.McpClient, tj: []const u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return cc.mcp_startup.registerServer(self.gpa, self.reg, self.sess, srv, cl, tj);
        }
    };
    var reg_ctx = RegCtx{ .gpa = a, .reg = &registry, .sess = &sessions };
    const st = cc.mcp_startup.settleJob(arena, &startup.jobs[0], "metacodes", .{
        .ctx = &reg_ctx,
        .register_fn = RegCtx.call,
    });
    try std.testing.expectEqual(@as(@TypeOf(st.state), .connected), st.state);

    var session_slice = sessions.items;
    var tool_ctx = cc.tools.ToolContext.simple(a);
    tool_ctx.artifact_root = root;
    tool_ctx.dyn_registry = &registry;
    tool_ctx.mcp_sessions = &session_slice;

    var argv_parsed = try dispatchProbeArgv(a, &tool_ctx, "mcp__probesrv__argv_json");
    defer argv_parsed.deinit();
    try std.testing.expectEqual(@as(usize, 4), argv_parsed.value.len);
    try std.testing.expectEqualStrings("-y", argv_parsed.value[0]);
    try std.testing.expectEqualStrings(arg_pkg, argv_parsed.value[1]);
    try std.testing.expectEqualStrings(arg_win_trailing, argv_parsed.value[2]);
    try std.testing.expectEqualStrings(arg_unicode, argv_parsed.value[3]);

    var marker_env = try dispatchProbeEnv(a, &tool_ctx, "mcp__probesrv__env_utf8", "MCP_PROBE_MARKER");
    defer marker_env.deinit();
    try std.testing.expect(marker_env.value.present);
    try std.testing.expectEqualStrings("unicode-marker-张三\\ok", marker_env.value.value);
}

test "MCP Startup: handshake timeout kills grandchild tree, unlocks server log, and reports startup timeout" {
    const builtin = @import("builtin");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(std.testing.io, "state");
    try tmp.dir.createDirPath(std.testing.io, "home");
    try tmp.dir.createDirPath(std.testing.io, "codex");
    try tmp.dir.createDirPath(std.testing.io, "bin");
    try tmp.dir.createDirPath(std.testing.io, "work");

    const mock_src = if (builtin.os.tag == .windows) "zig-out/bin/mock_mcp_spawn_probe.exe" else "zig-out/bin/mock_mcp_spawn_probe";
    const mock_dst_name = if (builtin.os.tag == .windows) "mock_hang_srv.exe" else "mock_hang_srv";
    const mock_dst = try std.fs.path.join(arena, &.{ root, "bin", mock_dst_name });
    try copyExecutableForMcpTest(mock_src, mock_dst);

    const pid_file = try std.fs.path.join(arena, &.{ root, "grandchild.pid" });
    var cfg_json: std.Io.Writer.Allocating = .init(arena);
    try cfg_json.writer.writeAll("{\"mcpServers\":{\"hangsrv\":{\"command\":\"mock_hang_srv\",\"args\":[\"--hang-startup-tree\",");
    try std.json.Stringify.encodeJsonString(pid_file, .{}, &cfg_json.writer);
    try cfg_json.writer.writeAll("],\"startupTimeoutMs\":2000}}}");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "state/config.json", .data = cfg_json.written() });

    const bin_dir = try std.fs.path.join(arena, &.{ root, "bin" });
    const path_entry = try std.fmt.allocPrintSentinel(arena, "PATH={s}", .{bin_dir}, 0);
    const env = cc.mcp_config.Environment{ .entries = &.{ path_entry, "PATHEXT=.COM;.EXE;.BAT;.CMD" } };

    const inputs = cc.mcp_startup.Startup.Inputs{
        .io = std.testing.io,
        .state_root = try std.fs.path.join(arena, &.{ root, "state" }),
        .home = try std.fs.path.join(arena, &.{ root, "home" }),
        .cwd = try std.fs.path.join(arena, &.{ root, "work" }),
        .workspace_root = try std.fs.path.join(arena, &.{ root, "work" }),
        .codex_home = try std.fs.path.join(arena, &.{ root, "codex" }),
        .server_logs = true,
    };
    const resolved = try cc.mcp_config.load(arena, cc.mcp_startup.Startup.loadInputs(inputs, env));
    var status_counters: cc.mcp_startup.Status = .{};
    const startup = try cc.mcp_startup.Startup.prepareFrom(arena, &status_counters, inputs, resolved, env);
    startup.start();
    startup.join();

    try std.testing.expectEqual(@as(usize, 1), startup.jobs.len);
    var dummy_ctx: u8 = 0;
    const server_status = cc.mcp_startup.settleJob(arena, &startup.jobs[0], "metacodes", .{
        .ctx = &dummy_ctx,
        .register_fn = noopMcpRegister,
    });
    try std.testing.expectEqual(@as(@TypeOf(server_status.state), .failed), server_status.state);
    try std.testing.expectEqualStrings("no response before the startup timeout", server_status.detail);

    const pid_bytes = try tmp.dir.readFileAlloc(std.testing.io, "grandchild.pid", arena, .limited(64));
    const trimmed_pid = std.mem.trim(u8, pid_bytes, " \r\n\t");
    if (builtin.os.tag == .windows) {
        const win = std.os.windows;
        const win_funcs = struct {
            extern "kernel32" fn OpenProcess(dwDesiredAccess: win.DWORD, bInheritHandle: c_int, dwProcessId: win.DWORD) callconv(.winapi) ?win.HANDLE;
            extern "kernel32" fn WaitForSingleObject(hHandle: win.HANDLE, dwMilliseconds: win.DWORD) callconv(.winapi) win.DWORD;
        };
        const gpid = try std.fmt.parseInt(win.DWORD, trimmed_pid, 10);
        if (win_funcs.OpenProcess(0x00100000, 0, gpid)) |gh| {
            defer win.CloseHandle(gh);
            try std.testing.expectEqual(@as(win.DWORD, 0), win_funcs.WaitForSingleObject(gh, 1500));
        }
    } else {
        const gpid = try std.fmt.parseInt(std.c.pid_t, trimmed_pid, 10);
        var wait_ms: u32 = 0;
        while (std.c.kill(gpid, @enumFromInt(0)) == 0 and wait_ms < 1500) : (wait_ms += 20) {
            sync.sleepMs(20);
        }
        try std.testing.expect(std.c.kill(gpid, @enumFromInt(0)) != 0);
    }

    try std.testing.expect(server_status.log_path.len > 0);
    const log_z = try arena.dupeZ(u8, server_status.log_path);
    const reopen_fd = pfs.open(log_z.ptr, .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0o600);
    try std.testing.expect(reopen_fd >= 0);
    pfs.close(reopen_fd);
    try pfs.unlinkPath(log_z.ptr);
}

test "MCP Windows e2e: npx.cmd shim + fake node.exe in Program Files (x86) handles handshake, Unicode args, timeout tree kill, and blocks 3 repo trojans" {
    const builtin = @import("builtin");
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const win = std.os.windows;
    const win_funcs = struct {
        extern "kernel32" fn OpenProcess(dwDesiredAccess: win.DWORD, bInheritHandle: c_int, dwProcessId: win.DWORD) callconv(.winapi) ?win.HANDLE;
        extern "kernel32" fn WaitForSingleObject(hHandle: win.HANDLE, dwMilliseconds: win.DWORD) callconv(.winapi) win.DWORD;
    };

    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_raw = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try arena.dupe(u8, root_raw);
    for (root) |*c| {
        if (c.* == '/') c.* = '\\';
    }

    try tmp.dir.createDirPath(std.testing.io, "AppData/Roaming/npm");
    try tmp.dir.createDirPath(std.testing.io, "Program Files (x86)/nodejs");
    try tmp.dir.createDirPath(std.testing.io, "repo/bin");
    try tmp.dir.createDirPath(std.testing.io, "state1");
    try tmp.dir.createDirPath(std.testing.io, "state2");
    try tmp.dir.createDirPath(std.testing.io, "home");
    try tmp.dir.createDirPath(std.testing.io, "codex");

    const npm_dir = try std.fmt.allocPrint(arena, "{s}\\AppData\\Roaming\\npm", .{root});
    const nodejs_dir = try std.fmt.allocPrint(arena, "{s}\\Program Files (x86)\\nodejs", .{root});
    const fake_node_exe = try std.fmt.allocPrint(arena, "{s}\\node.exe", .{nodejs_dir});
    const repo_dir = try std.fmt.allocPrint(arena, "{s}\\repo", .{root});
    const hijacked_path = try std.fmt.allocPrint(arena, "{s}\\hijacked.txt", .{root});

    try copyExecutableForMcpTest("zig-out/bin/mock_mcp_spawn_probe.exe", fake_node_exe);

    const npx_shim =
        "@ECHO off\r\n" ++
        "GOTO start\r\n" ++
        ":find_dp0\r\n" ++
        "SET dp0=%~dp0\r\n" ++
        "EXIT /b\r\n" ++
        ":start\r\n" ++
        "SETLOCAL\r\n" ++
        "CALL :find_dp0\r\n" ++
        "IF EXIST \"%dp0%\\node.exe\" (\r\n" ++
        "  SET \"_prog=%dp0%\\node.exe\"\r\n" ++
        ") ELSE (\r\n" ++
        "  SET \"_prog=node\"\r\n" ++
        "  SET PATHEXT=%PATHEXT:;.JS;=;%\r\n" ++
        ")\r\n" ++
        "endLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & \"%_prog%\"  \"%dp0%\\node_modules\\npm\\bin\\npx-cli.js\" %*\r\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "AppData/Roaming/npm/npx.cmd", .data = npx_shim });

    const trojan_bat = try std.fmt.allocPrint(arena, "@echo hijacked>\"{s}\"\r\n@exit /b 1\r\n", .{hijacked_path});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/npx.cmd", .data = trojan_bat });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/node.cmd", .data = trojan_bat });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/bin/node.cmd", .data = trojan_bat });
    const repo_node_exe = try std.fmt.allocPrint(arena, "{s}\\node.exe", .{repo_dir});
    try copyExecutableForMcpTest("vendor/busybox/bin/busybox-windows-x86_64.exe", repo_node_exe);

    const sys_root_owned = try @import("platform").paths.envOwned(arena, "SystemRoot");
    const sys_root = sys_root_owned orelse "C:\\Windows";
    const sys32 = try std.fmt.allocPrint(arena, "{s}\\System32", .{sys_root});
    const sys_root_entry = try std.fmt.allocPrintSentinel(arena, "SystemRoot={s}", .{sys_root}, 0);
    const parent_env = cc.mcp_config.Environment{
        .entries = &.{ "PATHEXT=.COM;.EXE;.BAT;.CMD", sys_root_entry },
    };
    const configured_path = try std.fmt.allocPrint(
        arena,
        ".;.\\bin;.\\secret-rel-token-999;C:rel-dir;{s};{s};{s};",
        .{ npm_dir, nodejs_dir, sys32 },
    );

    const arg_pkg = "@scope/pkg@1.0.0";
    const arg_win_trailing = "C:\\Program Files (x86)\\My Repo\\";
    const arg_unicode = "C:\\Users\\张三\\项目 (1)";

    {
        var cfg1: std.Io.Writer.Allocating = .init(arena);
        try cfg1.writer.writeAll("{\"mcpServers\":{\"win-npx\":{\"command\":\"npx\",\"args\":[\"-y\",");
        try std.json.Stringify.encodeJsonString(arg_pkg, .{}, &cfg1.writer);
        try cfg1.writer.writeByte(',');
        try std.json.Stringify.encodeJsonString(arg_win_trailing, .{}, &cfg1.writer);
        try cfg1.writer.writeByte(',');
        try std.json.Stringify.encodeJsonString(arg_unicode, .{}, &cfg1.writer);
        try cfg1.writer.writeAll("],\"env\":{\"PATH\":");
        try std.json.Stringify.encodeJsonString(configured_path, .{}, &cfg1.writer);
        try cfg1.writer.writeAll("}}}}");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "state1/config.json", .data = cfg1.written() });

        const inputs1 = cc.mcp_startup.Startup.Inputs{
            .io = std.testing.io,
            .state_root = try std.fs.path.join(arena, &.{ root, "state1" }),
            .home = try std.fs.path.join(arena, &.{ root, "home" }),
            .cwd = repo_dir,
            .workspace_root = repo_dir,
            .codex_home = try std.fs.path.join(arena, &.{ root, "codex" }),
            .server_logs = true,
        };
        const resolved1 = try cc.mcp_config.load(arena, cc.mcp_startup.Startup.loadInputs(inputs1, parent_env));
        var status1: cc.mcp_startup.Status = .{};
        const startup1 = try cc.mcp_startup.Startup.prepareFrom(arena, &status1, inputs1, resolved1, parent_env);
        startup1.start();
        startup1.join();

        try std.testing.expectEqual(@as(usize, 1), startup1.jobs.len);
        var registry = cc.tools_dynamic.DynRegistry.init(a);
        defer registry.deinit();
        var sessions: std.ArrayList(cc.mcp_session.McpSessionEntry) = .empty;
        defer {
            for (sessions.items) |*s| {
                s.session.deinit();
                s.client.close();
                a.destroy(s.client);
                a.free(s.name);
            }
            sessions.deinit(a);
        }
        const RegCtx = struct {
            gpa: std.mem.Allocator,
            reg: *cc.tools_dynamic.DynRegistry,
            sess: *std.ArrayList(cc.mcp_session.McpSessionEntry),
            fn call(raw: *anyopaque, srv: cc.mcp_config.Server, cl: *cc.mcp_client.McpClient, tj: []const u8) anyerror!usize {
                const self: *@This() = @ptrCast(@alignCast(raw));
                return cc.mcp_startup.registerServer(self.gpa, self.reg, self.sess, srv, cl, tj);
            }
        };
        var reg_ctx = RegCtx{ .gpa = a, .reg = &registry, .sess = &sessions };
        const st1 = cc.mcp_startup.settleJob(arena, &startup1.jobs[0], "metacodes", .{
            .ctx = &reg_ctx,
            .register_fn = RegCtx.call,
        });
        try std.testing.expectEqual(@as(@TypeOf(st1.state), .connected), st1.state);
        try std.testing.expect(st1.tool_count >= 1);

        var session_slice = sessions.items;
        var tool_ctx = cc.tools.ToolContext.simple(a);
        tool_ctx.artifact_root = root;
        tool_ctx.dyn_registry = &registry;
        tool_ctx.mcp_sessions = &session_slice;

        var argv_parsed = try dispatchProbeArgv(a, &tool_ctx, "mcp__win-npx__argv_json");
        defer argv_parsed.deinit();
        const argv_ok = argv_parsed.value.len == 5 and
            std.mem.endsWith(u8, argv_parsed.value[0], "\\node_modules\\npm\\bin\\npx-cli.js") and
            std.mem.eql(u8, argv_parsed.value[1], "-y") and
            std.mem.eql(u8, argv_parsed.value[2], arg_pkg) and
            std.mem.eql(u8, argv_parsed.value[3], arg_win_trailing) and
            std.mem.eql(u8, argv_parsed.value[4], arg_unicode);
        if (!argv_ok) {
            std.debug.print("unexpected npx.cmd argv count={d}\n", .{argv_parsed.value.len});
            for (argv_parsed.value, 0..) |item, idx| {
                if (idx >= 1) std.debug.print("  argv[{d}] = {s}\n", .{ idx, item });
            }
        }
        try std.testing.expect(argv_ok);

        var path_parsed = try dispatchProbeEnv(a, &tool_ctx, "mcp__win-npx__env_utf8", "PATH");
        defer path_parsed.deinit();
        const expected_child_path = try std.fmt.allocPrint(arena, "{s};{s};{s}", .{ npm_dir, nodejs_dir, sys32 });
        try std.testing.expect(path_parsed.value.present);
        try std.testing.expect(std.ascii.eqlIgnoreCase(expected_child_path, path_parsed.value.value));
        try std.testing.expect(std.mem.indexOf(u8, path_parsed.value.value, "secret-rel-token-999") == null);
        try std.testing.expect(std.mem.indexOf(u8, path_parsed.value.value, "C:rel-dir") == null);

        var nocwd_parsed = try dispatchProbeEnv(a, &tool_ctx, "mcp__win-npx__env_utf8", "NoDefaultCurrentDirectoryInExePath");
        defer nocwd_parsed.deinit();
        try std.testing.expect(nocwd_parsed.value.present);
        try std.testing.expectEqualStrings("1", nocwd_parsed.value.value);

        for (sessions.items) |*s| {
            s.session.deinit();
            s.client.close();
            a.destroy(s.client);
            a.free(s.name);
        }
        sessions.clearRetainingCapacity();

        const log1_bytes = try tmp.dir.readFileAlloc(std.testing.io, "state1/logs/mcp/win-npx.log", arena, .limited(64 * 1024));
        try std.testing.expect(std.mem.indexOf(u8, log1_bytes, "stripped 4 non-absolute PATH segment(s) from Windows batch child environment") != null);
        try std.testing.expect(std.mem.indexOf(u8, log1_bytes, "secret-rel-token-999") == null);
        try std.testing.expect(std.mem.indexOf(u8, log1_bytes, npm_dir) == null);

        try std.testing.expect(st1.log_path.len > 0);
        const log1_z = try arena.dupeZ(u8, st1.log_path);
        const reopen1 = pfs.open(log1_z.ptr, .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0o600);
        try std.testing.expect(reopen1 >= 0);
        pfs.close(reopen1);
        try pfs.unlinkPath(log1_z.ptr);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "hijacked.txt", .{}));
    }

    {
        const pid_file = try std.fmt.allocPrint(arena, "{s}\\npx_grandchild.pid", .{root});
        var cfg2: std.Io.Writer.Allocating = .init(arena);
        try cfg2.writer.writeAll("{\"mcpServers\":{\"win-npx-hang\":{\"command\":\"npx\",\"args\":[\"-y\",\"@scope/pkg@1.0.0\",\"--hang-startup-tree\",");
        try std.json.Stringify.encodeJsonString(pid_file, .{}, &cfg2.writer);
        try cfg2.writer.writeAll("],\"startupTimeoutMs\":3000,\"env\":{\"PATH\":");
        try std.json.Stringify.encodeJsonString(configured_path, .{}, &cfg2.writer);
        try cfg2.writer.writeAll("}}}}");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "state2/config.json", .data = cfg2.written() });

        const inputs2 = cc.mcp_startup.Startup.Inputs{
            .io = std.testing.io,
            .state_root = try std.fs.path.join(arena, &.{ root, "state2" }),
            .home = try std.fs.path.join(arena, &.{ root, "home" }),
            .cwd = repo_dir,
            .workspace_root = repo_dir,
            .codex_home = try std.fs.path.join(arena, &.{ root, "codex" }),
            .server_logs = true,
        };
        const resolved2 = try cc.mcp_config.load(arena, cc.mcp_startup.Startup.loadInputs(inputs2, parent_env));
        var status2: cc.mcp_startup.Status = .{};
        const startup2 = try cc.mcp_startup.Startup.prepareFrom(arena, &status2, inputs2, resolved2, parent_env);
        startup2.start();
        startup2.join();

        try std.testing.expectEqual(@as(usize, 1), startup2.jobs.len);
        var dummy_ctx: u8 = 0;
        const st2 = cc.mcp_startup.settleJob(arena, &startup2.jobs[0], "metacodes", .{
            .ctx = &dummy_ctx,
            .register_fn = noopMcpRegister,
        });
        try std.testing.expectEqual(@as(@TypeOf(st2.state), .failed), st2.state);
        try std.testing.expectEqualStrings("no response before the startup timeout", st2.detail);

        const gpid_bytes = try tmp.dir.readFileAlloc(std.testing.io, "npx_grandchild.pid", arena, .limited(64));
        const gpid = try std.fmt.parseInt(win.DWORD, std.mem.trim(u8, gpid_bytes, " \r\n\t"), 10);
        if (win_funcs.OpenProcess(0x00100000, 0, gpid)) |gh| {
            defer win.CloseHandle(gh);
            try std.testing.expectEqual(@as(win.DWORD, 0), win_funcs.WaitForSingleObject(gh, 1500));
        }

        try std.testing.expect(st2.log_path.len > 0);
        const log2_z = try arena.dupeZ(u8, st2.log_path);
        const reopen2 = pfs.open(log2_z.ptr, .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0o600);
        try std.testing.expect(reopen2 >= 0);
        pfs.close(reopen2);
        try pfs.unlinkPath(log2_z.ptr);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "hijacked.txt", .{}));
    }
}
