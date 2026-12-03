const std = @import("std");
const pfs = @import("platform").fs;
const builtin = @import("builtin");
const harness = @import("harness");
const cc = @import("test_runner");
const core = @import("test_core");
const tinykg_binary = @import("tinykg_binary.zig");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const FORMAL_TOOL_SSE_TEMPLATE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"formal-1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"formal-call\",\"name\":\"FormalAuditTask\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"root_task_id\\\":__ROOT_ID__}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const FORMAL_FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"formal-2\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"formal audit receipt observed\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

test "L2 headless formal tool crosses registry, TinyKG sensor, compiled Lean, and receipt" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const kernel = (try core.formal_test_kernel.resolve(std.testing.io, .formal)) orelse return error.SkipZigTest;
    // This L2 intentionally exercises the production host-config seam. Avoid
    // clobbering a caller's deployment pin inside the aggregate test process.
    if (std.c.getenv("METACODES_FORMAL_KERNEL_PATH") != null or
        std.c.getenv("METACODES_FORMAL_KERNEL_SHA256") != null)
        return error.SkipZigTest;
    const checker_path = kernel.path;
    const checker_hash: []const u8 = &kernel.expected_sha256;

    const allocator = std.testing.allocator;
    const checker_path_z = try allocator.dupeZ(u8, checker_path);
    defer allocator.free(checker_path_z);
    const checker_hash_z = try allocator.dupeZ(u8, checker_hash);
    defer allocator.free(checker_hash_z);
    if (setenv("METACODES_FORMAL_KERNEL_PATH", checker_path_z.ptr, 1) != 0)
        return error.SkipZigTest;
    defer _ = unsetenv("METACODES_FORMAL_KERNEL_PATH");
    if (setenv("METACODES_FORMAL_KERNEL_SHA256", checker_hash_z.ptr, 1) != 0)
        return error.SkipZigTest;
    defer _ = unsetenv("METACODES_FORMAL_KERNEL_SHA256");

    const tinykg_bin = findTinyKg(allocator) orelse return error.SkipZigTest;
    defer allocator.free(tinykg_bin);
    if (std.mem.indexOfScalar(u8, tinykg_bin, '"') != null) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const store_path = try std.fmt.allocPrint(allocator, "{s}/formal-headless.kg", .{root});
    defer allocator.free(store_path);
    var kg = try core.kg_client.KgClient.init(allocator, .{
        .state_root = root,
        .domain = "formal-headless-l2",
        .config_bin = tinykg_bin,
        .config_store = store_path,
        .env_bin = "",
        .env_store = "",
    });
    defer kg.deinit();
    kg.ensureReady();
    if (!kg.ready) return error.SkipZigTest;
    const root_task_id = try kg.createTask("headless formal audit root", "task");
    try std.testing.expectEqual(core.kg_client.TaskStatus.open, try kg.taskStatus(root_task_id));

    // The currently deployed TinyKG does not yet expose task-snapshot. Keep
    // that external dependency out of this metacodes mechanism L2 by wrapping
    // only this read command with a canonical fixture; every other command is
    // delegated to the real local TinyKG binary and isolated temp store.
    const wrapper = try installTaskSnapshotWrapper(allocator, root, tinykg_bin, root_task_id);
    allocator.free(kg.bin_path.?);
    kg.bin_path = wrapper; // KgClient owns the wrapper path from here.

    var id_buffer: [24]u8 = undefined;
    const root_id_text = try std.fmt.bufPrint(&id_buffer, "{d}", .{root_task_id});
    const tool_sse = try std.mem.replaceOwned(
        u8,
        allocator,
        FORMAL_TOOL_SSE_TEMPLATE,
        "__ROOT_ID__",
        root_id_text,
    );
    defer allocator.free(tool_sse);
    const responses = [_][]const u8{ tool_sse, FORMAL_FINAL_SSE };
    var server = try harness.MockServer.startCassette(&responses, 0);
    defer server.stop();
    const url = try server.urlOwned(allocator);
    defer allocator.free(url);

    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(
        allocator,
        io_runtime.io(),
        "test-key",
        "claude-sonnet-4-20250514",
        url,
    );
    defer client.deinit();

    var definition_arena = std.heap.ArenaAllocator.init(allocator);
    defer definition_arena.deinit();
    const prompt_ctx = core.tool_prompt_ctx.PromptContext{ .tinykg_enabled = true };
    const definitions = try core.tools.toToolDefinitionsFull(
        definition_arena.allocator(),
        null,
        &prompt_ctx,
    );

    var conversation = core.conversation.Conversation.init(allocator);
    defer conversation.deinit();
    try conversation.appendText(.user, "Audit the bounded task graph and report the formal receipt.");
    const permission = core.permission.createContext(.bypass_permissions, allocator);
    var writer = core.writer_backend.WriterBackend.initNull();
    const backend = writer.backend();
    const result = try core.agent_loop.run(
        &conversation,
        client.provider(),
        definitions,
        &permission,
        .{
            .max_turns = 2,
            .kg = &kg,
            .home_dir = root,
            .state_root = root,
            .hide_deferred_tools = true,
        },
        &backend,
        allocator,
    );
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, result.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());

    var receipt_bytes: ?[]const u8 = null;
    for (conversation.messages.items) |message| for (message.blocks) |block| switch (block) {
        .tool_result => |tool_result| if (std.mem.eql(u8, tool_result.tool_use_id, "formal-call")) {
            try std.testing.expect(!tool_result.is_error);
            receipt_bytes = tool_result.content;
        },
        else => {},
    };
    const receipt = receipt_bytes orelse return error.MissingFormalToolResult;
    const ReceiptProbe = struct {
        schema_version: []const u8,
        identity: ?struct { root_task_id: u64, snapshot_revision: []const u8 },
        work_cell: struct {
            schema_version: []const u8,
            controller: []const u8,
            formal_transition: []const u8,
            effect_class: []const u8,
            phase: []const u8,
            formal_gate_admitted: bool,
            pipeline_admitted: bool,
            mutation_authorized: bool,
            authorization_scope: []const u8,
            snapshot_revision: ?[]const u8,
            verdict_sha256: ?[]const u8,
            andon: struct {
                tripped: bool,
                reason_code: ?[]const u8,
                permitted_recovery: []const []const u8,
            },
        },
        checker: ?struct {
            expected_version: []const u8,
            actual_sha256: ?[]const u8,
            runtime_failure_kind: ?[]const u8,
        },
        verdict: ?struct { checker_admitted: bool, reason_codes: []const []const u8 },
        pipeline: struct { admitted: bool, failure_kind: []const u8, telemetry_persisted: bool },
        transaction: struct { commit: []const u8 },
    };
    var parsed = try std.json.parseFromSlice(
        ReceiptProbe,
        allocator,
        receipt,
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings(core.formal_task_audit.RECEIPT_SCHEMA, parsed.value.schema_version);
    const identity = parsed.value.identity orelse return error.MissingFormalIdentity;
    const checker = parsed.value.checker orelse return error.MissingFormalChecker;
    const verdict = parsed.value.verdict orelse return error.MissingFormalVerdict;
    try std.testing.expectEqual(root_task_id, identity.root_task_id);
    try std.testing.expectEqual(@as(usize, 64), identity.snapshot_revision.len);
    try std.testing.expectEqualStrings(core.formal_runtime.CHECKER_VERSION, checker.expected_version);
    try std.testing.expectEqualStrings(checker_hash, checker.actual_sha256 orelse return error.MissingFormalCheckerHash);
    try std.testing.expectEqualStrings("none", checker.runtime_failure_kind orelse return error.MissingFormalFailureKind);
    try std.testing.expect(verdict.checker_admitted);
    try std.testing.expectEqual(@as(usize, 0), verdict.reason_codes.len);
    try std.testing.expectEqualStrings(
        core.formal_task_audit.WORK_CELL_RECEIPT_SCHEMA,
        parsed.value.work_cell.schema_version,
    );
    try std.testing.expectEqualStrings("zig_operation_specific", parsed.value.work_cell.controller);
    try std.testing.expectEqualStrings(
        "task_audit_observed_to_verified_or_blocked",
        parsed.value.work_cell.formal_transition,
    );
    try std.testing.expectEqualStrings("read_only", parsed.value.work_cell.effect_class);
    try std.testing.expectEqualStrings("verified", parsed.value.work_cell.phase);
    try std.testing.expect(parsed.value.work_cell.formal_gate_admitted);
    try std.testing.expect(parsed.value.work_cell.pipeline_admitted);
    try std.testing.expect(!parsed.value.work_cell.mutation_authorized);
    try std.testing.expectEqualStrings("audit_result_only", parsed.value.work_cell.authorization_scope);
    try std.testing.expectEqualStrings(
        identity.snapshot_revision,
        parsed.value.work_cell.snapshot_revision orelse return error.MissingWorkCellRevision,
    );
    try std.testing.expect(parsed.value.work_cell.verdict_sha256 != null);
    try std.testing.expect(!parsed.value.work_cell.andon.tripped);
    try std.testing.expect(parsed.value.work_cell.andon.reason_code == null);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.work_cell.andon.permitted_recovery.len);
    if (!parsed.value.pipeline.admitted) std.debug.print("headless formal receipt: {s}\n", .{receipt});
    try std.testing.expect(parsed.value.pipeline.admitted);
    try std.testing.expectEqualStrings("none", parsed.value.pipeline.failure_kind);
    try std.testing.expect(parsed.value.pipeline.telemetry_persisted);
    try std.testing.expectEqualStrings("not_applicable_read_only", parsed.value.transaction.commit);

    // The formal tool is a read-only gate: invoking it through the real agent
    // path must not advance the canonical task lifecycle.
    try std.testing.expectEqual(core.kg_client.TaskStatus.open, try kg.taskStatus(root_task_id));

    const final_text = try cc.repl_headless.lastAssistantText(&conversation, allocator);
    defer allocator.free(final_text);
    try std.testing.expectEqualStrings("formal audit receipt observed", final_text);
    const result_line = try cc.repl_headless.buildResultLine(
        allocator,
        final_text,
        "final",
        null,
        null,
        &.{},
        result,
        &cc.app_module.UsageTotals{},
        "fixture-model",
    );
    defer allocator.free(result_line);
    try std.testing.expect(std.mem.indexOf(u8, result_line, "formal audit receipt observed") != null);
    try std.testing.expectEqual(@as(u8, 0), cc.repl_headless.exitCodeFor(result.stop_reason));

    // The same registry entry must fail closed before checker execution when
    // the host pin is tampered. This is not a model-visible override: only the
    // process owner can configure it, and the tool schema exposes no path/hash.
    var tampered_hash = try allocator.dupeZ(u8, checker_hash);
    defer allocator.free(tampered_hash);
    tampered_hash[0] = if (tampered_hash[0] == '0') '1' else '0';
    try std.testing.expectEqual(@as(c_int, 0), setenv(
        "METACODES_FORMAL_KERNEL_SHA256",
        tampered_hash.ptr,
        1,
    ));
    const formal_tool = core.tools.getTool("FormalAuditTask") orelse return error.MissingFormalAuditTask;
    const args = try std.fmt.allocPrint(allocator, "{{\"root_task_id\":{d}}}", .{root_task_id});
    defer allocator.free(args);
    const tool_ctx = core.tool_context.ToolContext{
        .allocator = allocator,
        .home_dir = root,
        .state_root = root,
        .kg = &kg,
    };
    const blocked_receipt = try core.tools.executeTool(formal_tool, &tool_ctx, args);
    defer allocator.free(blocked_receipt);
    const BlockedProbe = struct {
        checker: ?struct { runtime_failure_kind: ?[]const u8 },
        work_cell: struct {
            phase: []const u8,
            formal_gate_admitted: bool,
            pipeline_admitted: bool,
            mutation_authorized: bool,
            authorization_scope: []const u8,
            andon: struct {
                tripped: bool,
                reason_code: []const u8,
                permitted_recovery: []const []const u8,
            },
        },
        pipeline: struct { admitted: bool, failure_kind: []const u8, telemetry_persisted: bool },
    };
    var blocked = try std.json.parseFromSlice(
        BlockedProbe,
        allocator,
        blocked_receipt,
        .{ .ignore_unknown_fields = true },
    );
    defer blocked.deinit();
    const blocked_checker = blocked.value.checker orelse return error.MissingFormalChecker;
    try std.testing.expect(!blocked.value.pipeline.admitted);
    try std.testing.expectEqualStrings("runtime_failure", blocked.value.pipeline.failure_kind);
    try std.testing.expectEqualStrings(
        "checker_hash_mismatch",
        blocked_checker.runtime_failure_kind orelse return error.MissingFormalFailureKind,
    );
    try std.testing.expectEqualStrings("blocked", blocked.value.work_cell.phase);
    try std.testing.expect(!blocked.value.work_cell.formal_gate_admitted);
    try std.testing.expect(!blocked.value.work_cell.pipeline_admitted);
    try std.testing.expect(!blocked.value.work_cell.mutation_authorized);
    try std.testing.expectEqualStrings("audit_result_only", blocked.value.work_cell.authorization_scope);
    try std.testing.expect(blocked.value.work_cell.andon.tripped);
    try std.testing.expectEqualStrings(
        "formal_runtime_unavailable",
        blocked.value.work_cell.andon.reason_code,
    );
    try std.testing.expectEqual(@as(usize, 1), blocked.value.work_cell.andon.permitted_recovery.len);
    try std.testing.expectEqualStrings(
        "inspect_formal_runtime_and_provenance",
        blocked.value.work_cell.andon.permitted_recovery[0],
    );
    try std.testing.expect(blocked.value.pipeline.telemetry_persisted);
    try std.testing.expectEqual(core.kg_client.TaskStatus.open, try kg.taskStatus(root_task_id));
}

fn installTaskSnapshotWrapper(
    allocator: std.mem.Allocator,
    root: []const u8,
    real_tinykg: []const u8,
    root_task_id: u64,
) ![]u8 {
    const task_text = "headless formal audit root";
    const revision = "abababababababababababababababababababababababababababababababab";
    const snapshot = try std.fmt.allocPrint(
        allocator,
        "{{\"schema_version\":\"tinykg-task-snapshot-v1\",\"root_id\":{d},\"revision\":\"{s}\",\"summary\":{{\"task_count\":1,\"hierarchy_edge_count\":0,\"dependency_edge_count\":0,\"evidence_count\":0,\"verified_by_edge_count\":0,\"used_text_bytes\":{d},\"truncated\":false,\"truncate_reason\":null,\"max_tasks\":256,\"max_edges\":1024,\"max_chars\":200000}},\"tasks\":[{{\"id\":{d},\"status\":\"open\",\"claimed_by\":null,\"text\":\"{s}\"}}],\"hierarchy\":[],\"dependencies\":[],\"evidence\":[],\"verified_by\":[]}}",
        .{ root_task_id, revision, task_text.len, root_task_id, task_text },
    );
    defer allocator.free(snapshot);
    const wrapper = try std.fmt.allocPrint(allocator, "{s}/tinykg-formal-snapshot", .{root});
    errdefer allocator.free(wrapper);
    const script = try std.fmt.allocPrint(
        allocator,
        "#!/bin/sh\nif [ \"$1\" = \"task-snapshot\" ]; then printf '%s\\n' '{s}'; exit 0; fi\nexec \"{s}\" \"$@\"\n",
        .{ snapshot, real_tinykg },
    );
    defer allocator.free(script);
    try overwriteFile(allocator, wrapper, script);
    const wrapper_z = try allocator.dupeZ(u8, wrapper);
    defer allocator.free(wrapper_z);
    if (pfs.chmod(wrapper_z.ptr, 0o700) != 0) return error.SkipZigTest;
    return wrapper;
}

fn overwriteFile(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const file = std.c.fopen(path_z.ptr, "w") orelse return error.WriteFailed;
    defer _ = std.c.fclose(file);
    if (bytes.len > 0 and std.c.fwrite(bytes.ptr, 1, bytes.len, file) != bytes.len)
        return error.WriteFailed;
}

fn findTinyKg(allocator: std.mem.Allocator) ?[]u8 {
    return tinykg_binary.find(allocator);
}
