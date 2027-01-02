const std = @import("std");
const builtin = @import("builtin");
const cc = @import("test_core");
const harness = @import("harness");
const platform = @import("platform");

const pfs = cc.platform_fs;

const FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"done\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const TOOL_USE_ID = "read-1";
const UNKNOWN_ID = "sha256:" ++ "a" ** 64;
const PAYLOAD = "alpha-artifact-payload";

const NOT_STORED_RESULT = "{\"error\":{\"code\":\"other\",\"category\":\"system_error\",\"detail\":\"ReadArtifact failed with ArtifactNotFound\",\"recoverable\":true}}";
const UNREADABLE_RESULT = "{{\"error\":{{\"code\":\"other\",\"category\":\"system_error\",\"detail\":\"The artifact store could not be read ({s}), so it is unknown whether {s} is stored. This is a storage fault, not a missing artifact. Retry once; if it fails again, use the preview in the original result or run the tool that produced it again.\",\"recoverable\":true}}}}";
const UNTRUSTED_RESULT = "{{\"error\":{{\"code\":\"other\",\"category\":\"system_error\",\"detail\":\"The artifact store failed a safety check ({s}), so {s} was not read and it is unknown whether it is stored. This is a storage fault, not a missing artifact. Do not retry; use the preview in the original result and tell the user the artifact store needs attention.\",\"recoverable\":true}}}}";
const DAMAGED_RESULT = "{{\"error\":{{\"code\":\"other\",\"category\":\"system_error\",\"detail\":\"The stored copy of {s} is damaged ({s}), so none of it was returned. The artifact is stored, not missing, but its bytes cannot be trusted. Do not retry this ID; use the preview in the original result or run the tool that produced it again.\",\"recoverable\":true}}}}";

fn toolCallSse(allocator: std.mem.Allocator, tool_name: []const u8, input: []const u8) ![]u8 {
    const encoded_input = try std.json.Stringify.valueAlloc(allocator, input, .{});
    defer allocator.free(encoded_input);
    return std.fmt.allocPrint(
        allocator,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"tool\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"" ++ TOOL_USE_ID ++ "\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{ tool_name, encoded_input },
    );
}

const NullBackend = struct {
    fn emit(_: *anyopaque, _: cc.session_id.SessionId, _: cc.ui_event.CoreEvent) void {}
    fn poll(_: *anyopaque, _: cc.session_id.SessionId) ?cc.ui_event.UiEvent {
        return null;
    }
};

const ToolResult = struct {
    content: []u8,
    is_error: bool,

    fn deinit(self: ToolResult, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
    }
};

fn toolResultSentToProvider(allocator: std.mem.Allocator, artifact_root: []const u8, artifact_id: []const u8) !ToolResult {
    const input = try std.fmt.allocPrint(allocator, "{{\"artifact_id\":\"{s}\"}}", .{artifact_id});
    defer allocator.free(input);
    return toolResultOf(allocator, artifact_root, "ReadArtifact", input, null);
}

const GrepDispatcher = struct {
    fn dispatch(_: *const anyopaque, ctx: *const cc.tool_context.ToolContext, name: []const u8, args: []const u8) anyerror!cc.tool_context.ToolDispatchOutcome {
        if (std.mem.eql(u8, name, "Grep")) return .{ .ok = try cc.grep.executeBody(ctx, args) };
        return .{ .host_rejected = null };
    }
    fn metadata(_: *const anyopaque, _: []const u8) ?cc.tool_context.ToolMeta {
        return .{ .kind = .host, .category = .read, .replay = .never, .prefetch_safe = false };
    }
    fn nameAt(_: *const anyopaque, index: usize) ?[]const u8 {
        return if (index == 0) "Grep" else null;
    }
    fn asDispatcher(self: *const @This()) cc.tool_context.ToolDispatcher {
        return .{ .ctx = @ptrCast(self), .dispatchFn = dispatch, .metadataFn = metadata, .nameAtFn = nameAt };
    }
};

fn toolResultOf(
    allocator: std.mem.Allocator,
    artifact_root: []const u8,
    tool_name: []const u8,
    input: []const u8,
    dispatcher: ?cc.tool_context.ToolDispatcher,
) !ToolResult {
    const call = try toolCallSse(allocator, tool_name, input);
    defer allocator.free(call);
    const bodies = [_][]const u8{ call, FINAL_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const url = try server.urlOwned(allocator);
    defer allocator.free(url);

    var io_runtime = platform.signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(allocator, io_runtime.io(), "test-key", "claude-sonnet-4-20250514", url);
    defer client.deinit();
    var conversation = cc.conversation.Conversation.init(allocator);
    defer conversation.deinit();
    try conversation.appendText(.user, "recover the artifact");
    const permission = cc.permission.createContext(.bypass_permissions, allocator);
    const definitions = [_]cc.json_mod.ToolDefinition{
        .{ .name = "ReadArtifact", .description = "read a bounded artifact range", .input_schema = .{ .prop_specs = &.{.{ .name = "artifact_id", .type = "string" }}, .required = &.{"artifact_id"} } },
        .{ .name = "Grep", .description = "search a stored artifact", .input_schema = .{ .prop_specs = &.{ .{ .name = "pattern", .type = "string" }, .{ .name = "artifact_id", .type = "string" } }, .required = &.{"pattern"} } },
    };
    var backend_state: u8 = 0;
    const backend = cc.ui_backend.UiBackend{ .ctx = @ptrCast(&backend_state), .emit = NullBackend.emit, .poll = NullBackend.poll, .supports_async_wait_notice = false };
    const result = try cc.agent_loop.run(
        &conversation,
        client.provider(),
        &definitions,
        &permission,
        .{ .max_turns = 3, .tool_dispatcher = dispatcher, .artifact_root = artifact_root, .emit_tool_cards = true, .colorize = false },
        &backend,
        allocator,
    );
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());

    const follow_up = (server.requestAt(1) orelse return error.MissingFollowUpRequest).body();
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, follow_up, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    for (messages[messages.len - 1].object.get("content").?.array.items) |block| {
        const kind = block.object.get("type") orelse continue;
        if (!std.mem.eql(u8, kind.string, "tool_result")) continue;
        try std.testing.expectEqualStrings(TOOL_USE_ID, block.object.get("tool_use_id").?.string);
        const is_error = if (block.object.get("is_error")) |flag| flag == .bool and flag.bool else false;
        return .{ .content = try allocator.dupe(u8, block.object.get("content").?.string), .is_error = is_error };
    }
    return error.MissingToolResult;
}

fn expectFailure(allocator: std.mem.Allocator, artifact_root: []const u8, artifact_id: []const u8, expected: []const u8) !void {
    const result = try toolResultSentToProvider(allocator, artifact_root, artifact_id);
    defer result.deinit(allocator);
    try std.testing.expect(result.is_error);
    try std.testing.expectEqualStrings(expected, result.content);
}

const Store = struct {
    tmp: std.testing.TmpDir,
    root_buffer: [std.fs.max_path_bytes]u8 = undefined,
    root_len: usize = 0,
    artifact_id: [cc.tool_result_artifact.ID_BYTES]u8 = undefined,

    fn init(self: *Store, allocator: std.mem.Allocator) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}) };
        errdefer self.tmp.cleanup();
        self.root_len = try self.tmp.dir.realPath(std.testing.io, &self.root_buffer);
        const receipt = try cc.tool_result_artifact.persist(allocator, self.root(), PAYLOAD);
        @memcpy(&self.artifact_id, receipt.id());
    }

    fn deinit(self: *Store) void {
        self.tmp.cleanup();
    }

    fn root(self: *const Store) []const u8 {
        return self.root_buffer[0..self.root_len];
    }

    fn blobSubPath(self: *const Store, buffer: []u8) ![]const u8 {
        return std.fmt.bufPrint(buffer, "tool-results/sha256/{s}.blob", .{self.artifact_id[cc.tool_result_artifact.ID_PREFIX.len..]});
    }

    fn chmod(self: *const Store, allocator: std.mem.Allocator, sub_path: []const u8, mode: c_uint) !void {
        const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ self.root(), sub_path }, 0);
        defer allocator.free(path);
        try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(path.ptr, mode));
    }
};

fn chmodCanDeny() bool {
    return builtin.os.tag != .windows and platform.paths.uid() != 0;
}

test "L2 ReadArtifact: a stored artifact and an ID the store does not hold keep their provider-visible bytes" {
    const allocator = std.testing.allocator;
    var store: Store = undefined;
    try store.init(allocator);
    defer store.deinit();

    const served = try toolResultSentToProvider(allocator, store.root(), &store.artifact_id);
    defer served.deinit(allocator);
    try std.testing.expect(!served.is_error);
    const expected = try std.fmt.allocPrint(
        allocator,
        "{{\"schema_version\":\"metacodes.read-artifact.v1\",\"artifact_id\":\"{s}\",\"offset\":0,\"returned_bytes\":{d},\"total_bytes\":{d},\"next_offset\":null,\"truncated\":false,\"encoding\":\"utf-8\",\"data\":\"" ++ PAYLOAD ++ "\"}}",
        .{ &store.artifact_id, PAYLOAD.len, PAYLOAD.len },
    );
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, served.content);

    try expectFailure(allocator, store.root(), UNKNOWN_ID, NOT_STORED_RESULT);
}

test "L2 ReadArtifact: a session that has stored nothing yet reports an unknown ID as not stored" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];

    try expectFailure(allocator, root, UNKNOWN_ID, NOT_STORED_RESULT);

    const absent_root = try std.fmt.allocPrint(allocator, "{s}/session-not-created", .{root});
    defer allocator.free(absent_root);
    try expectFailure(allocator, absent_root, UNKNOWN_ID, NOT_STORED_RESULT);
}

test "L2 ReadArtifact: a store directory that denies access is a storage fault, not a missing artifact" {
    if (!chmodCanDeny()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var store: Store = undefined;
    try store.init(allocator);
    defer store.deinit();

    {
        try store.chmod(allocator, "tool-results/sha256", 0o000);
        defer store.chmod(allocator, "tool-results/sha256", 0o700) catch {};
        const expected = try std.fmt.allocPrint(allocator, UNREADABLE_RESULT, .{ "ArtifactOpenFailed", &store.artifact_id });
        defer allocator.free(expected);
        try expectFailure(allocator, store.root(), &store.artifact_id, expected);
        const unknown = try std.fmt.allocPrint(allocator, UNREADABLE_RESULT, .{ "ArtifactOpenFailed", UNKNOWN_ID });
        defer allocator.free(unknown);
        try expectFailure(allocator, store.root(), UNKNOWN_ID, unknown);
    }
    {
        try store.chmod(allocator, "tool-results", 0o000);
        defer store.chmod(allocator, "tool-results", 0o700) catch {};
        const expected = try std.fmt.allocPrint(allocator, UNREADABLE_RESULT, .{ "ArtifactDirectoryStatFailed", &store.artifact_id });
        defer allocator.free(expected);
        try expectFailure(allocator, store.root(), &store.artifact_id, expected);
    }

    const recovered = try toolResultSentToProvider(allocator, store.root(), &store.artifact_id);
    defer recovered.deinit(allocator);
    try std.testing.expect(!recovered.is_error);
}

test "L2 ReadArtifact: an entry replaced by a symlink is refused as unsafe, not reported as missing" {
    const allocator = std.testing.allocator;
    var store: Store = undefined;
    try store.init(allocator);
    defer store.deinit();

    var blob_buffer: [128]u8 = undefined;
    const blob = try store.blobSubPath(&blob_buffer);
    try store.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "decoy", .data = PAYLOAD });
    try store.tmp.dir.deleteFile(std.testing.io, blob);
    const decoy = try std.fmt.allocPrint(allocator, "{s}/decoy", .{store.root()});
    defer allocator.free(decoy);
    try cc.platform_test_support.symlinkOrSkip(store.tmp.dir, std.testing.io, decoy, blob, .{});

    const expected = try std.fmt.allocPrint(allocator, UNTRUSTED_RESULT, .{ "ArtifactUnsafeFile", &store.artifact_id });
    defer allocator.free(expected);
    try expectFailure(allocator, store.root(), &store.artifact_id, expected);
}

test "L2 ReadArtifact: a store path that is not a directory is refused as unsafe, not reported as missing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "tool-results", .data = "not a directory" });

    const expected = try std.fmt.allocPrint(allocator, UNTRUSTED_RESULT, .{ "ArtifactDirectoryUnsafe", UNKNOWN_ID });
    defer allocator.free(expected);
    try expectFailure(allocator, root, UNKNOWN_ID, expected);

    const file_root = try std.fmt.allocPrint(allocator, "{s}/tool-results", .{root});
    defer allocator.free(file_root);
    try expectFailure(allocator, file_root, UNKNOWN_ID, expected);
}

test "L2 ReadArtifact: stored bytes that no longer match the ID are reported as damaged and none are returned" {
    const allocator = std.testing.allocator;
    var store: Store = undefined;
    try store.init(allocator);
    defer store.deinit();

    var blob_buffer: [128]u8 = undefined;
    const blob = try store.blobSubPath(&blob_buffer);
    const expected = try std.fmt.allocPrint(allocator, DAMAGED_RESULT, .{ &store.artifact_id, "ArtifactHashMismatch" });
    defer allocator.free(expected);

    try store.tmp.dir.writeFile(std.testing.io, .{ .sub_path = blob, .data = "ALPHA-artifact-payload" });
    try expectFailure(allocator, store.root(), &store.artifact_id, expected);

    try store.tmp.dir.writeFile(std.testing.io, .{ .sub_path = blob, .data = PAYLOAD[0 .. PAYLOAD.len / 2] });
    try expectFailure(allocator, store.root(), &store.artifact_id, expected);
}

test "L2 Grep: an artifact whose bytes no longer match its ID is reported as damaged and is not searched" {
    const allocator = std.testing.allocator;
    var store: Store = undefined;
    try store.init(allocator);
    defer store.deinit();

    var blob_buffer: [128]u8 = undefined;
    const blob = try store.blobSubPath(&blob_buffer);
    try store.tmp.dir.writeFile(std.testing.io, .{ .sub_path = blob, .data = "ALPHA-artifact-payload" });

    const input = try std.fmt.allocPrint(allocator, "{{\"pattern\":\"artifact\",\"artifact_id\":\"{s}\"}}", .{&store.artifact_id});
    defer allocator.free(input);
    var grep = GrepDispatcher{};
    const result = try toolResultOf(allocator, store.root(), "Grep", input, grep.asDispatcher());
    defer result.deinit(allocator);
    const expected = try std.fmt.allocPrint(allocator, DAMAGED_RESULT, .{ &store.artifact_id, "ArtifactHashMismatch" });
    defer allocator.free(expected);
    try std.testing.expect(result.is_error);
    try std.testing.expectEqualStrings(expected, result.content);
}
