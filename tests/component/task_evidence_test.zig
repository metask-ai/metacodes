const std = @import("std");
const harness = @import("harness");
const core = @import("test_core");
const tinykg_binary = @import("tinykg_binary.zig");

const Features = core.types_mod.PreviewFeatures;
const ToolContext = core.tool_context.ToolContext;
const TaskStore = core.core_task_store.TaskStore;

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

fn expectUpdate(ctx: *const ToolContext, args: []const u8, needle: []const u8) !void {
    const out = try core.task_tools.executeUpdate(ctx, args);
    defer std.testing.allocator.free(out);
    try std.testing.expect(has(out, needle));
}

fn expectRefused(ctx: *const ToolContext, args: []const u8, reason: []const u8) !void {
    var detail: ?[]const u8 = null;
    defer if (detail) |text| std.testing.allocator.free(text);
    var observed = ctx.*;
    observed.error_detail = &detail;
    try std.testing.expectError(error.TaskEvidenceRequired, core.task_tools.executeUpdate(&observed, args));
    try std.testing.expect(has(detail.?, reason));
}

test "L2 task evidence: an in-session task closes with its basis and reopens with a reason" {
    const a = std.testing.allocator;
    var tasks = TaskStore.init(a);
    defer tasks.deinit();
    const ctx = ToolContext{ .allocator = a, .tasks = &tasks, .preview = .{ .task_evidence = true } };
    a.free(try core.task_tools.executeCreate(&ctx, "{\"subject\":\"Decide A\",\"description\":\"d\"}"));

    try expectRefused(&ctx, "{\"taskId\":\"1\",\"status\":\"completed\"}", "needs conclusion");
    try expectRefused(&ctx, "{\"taskId\":\"1\",\"status\":\"completed\",\"conclusion\":\"hold\",\"evidence\":\"e\"}", "needs basis");
    try expectRefused(&ctx, "{\"taskId\":\"1\",\"status\":\"completed\",\"conclusion\":\"hold\",\"basis\":\"b\",\"evidence\":\"  \"}", "needs evidence");
    try expectRefused(&ctx, "{\"taskId\":\"1\",\"status\":\"deleted\"}", "why it is dropped");
    try expectRefused(&ctx, "{\"taskId\":\"1\",\"basis\":\"b\"}", "only when the task is closed");
    try expectRefused(&ctx, "{\"taskId\":\"1\",\"status\":\"in_progress\",\"overturned_by\":\"x\"}", "this task is open");
    try std.testing.expectError(error.TaskEvidenceRequired, core.task_tools.executeStop(&ctx, "{\"taskId\":\"1\"}"));
    try std.testing.expectEqual(.pending, tasks.get("1").?.status);

    try expectUpdate(&ctx, "{\"taskId\":\"1\",\"status\":\"completed\",\"conclusion\":\"hold\",\"basis\":\"policy 3: \\\"hold\\\"\",\"evidence\":\"claim.pdf p1\"}", "\"ok\":true");
    const closed = try core.task_tools.executeGet(&ctx, "{\"taskId\":\"1\"}");
    defer a.free(closed);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, closed, .{});
    defer parsed.deinit();
    const closure = parsed.value.object.get("closure").?.object;
    try std.testing.expectEqualStrings("hold", closure.get("conclusion").?.string);
    try std.testing.expectEqualStrings("policy 3: \"hold\"", closure.get("support").?.object.get("basis").?.string);

    try expectRefused(&ctx, "{\"taskId\":\"1\",\"status\":\"completed\",\"conclusion\":\"pay\",\"basis\":\"b\",\"evidence\":\"e\"}", "already closed");
    try expectRefused(&ctx, "{\"taskId\":\"1\",\"status\":\"in_progress\"}", "needs overturned_by");
    try expectRefused(&ctx, "{\"taskId\":\"1\",\"overturned_by\":\"policy 4\"}", "send it with status=in_progress");
    try expectRefused(&ctx, "{\"taskId\":\"1\",\"basis\":\"policy 4\"}", "only when the task is closed");
    try std.testing.expectEqual(.completed, tasks.get("1").?.status);
    try expectUpdate(&ctx, "{\"taskId\":\"1\",\"status\":\"in_progress\",\"overturned_by\":\"policy 4 exempts A\"}", "\"ok\":true");
    try std.testing.expect(try tasks.renderClosureReview(a, 0) == null);
    try expectUpdate(&ctx, "{\"taskId\":\"1\",\"status\":\"completed\",\"conclusion\":\"pay\",\"basis\":\"policy 4\",\"evidence\":\"claim.pdf p2\"}", "\"ok\":true");

    const review = (try tasks.renderClosureReview(a, 0)).?;
    defer a.free(review);
    try std.testing.expect(has(review, "1 (overturned): Decide A\n  Conclusion: hold\n  Basis: policy 3: \"hold\"\n  Evidence: claim.pdf p1\n  Overturned by: policy 4 exempts A\n"));
    try std.testing.expect(has(review, "1: Decide A\n  Conclusion: pay\n  Basis: policy 4\n"));
    try std.testing.expect(try tasks.renderClosureReview(a, 2) == null);
}

test "L2 task evidence: objects create one task each, and nothing changes while the feature is off" {
    const a = std.testing.allocator;
    const batch = "{\"subject\":\"Decide\",\"description\":\"d\",\"objects\":[\"A\",\"B\"]}";
    var tasks = TaskStore.init(a);
    defer tasks.deinit();
    const ctx = ToolContext{ .allocator = a, .tasks = &tasks, .preview = .{ .task_evidence = true } };
    const created = try core.task_tools.executeCreate(&ctx, batch);
    defer a.free(created);
    try std.testing.expectEqualStrings("{\"tasks\":[{\"id\":\"1\",\"subject\":\"Decide: A\"},{\"id\":\"2\",\"subject\":\"Decide: B\"}]}", created);
    for ([_][]const u8{ "[]", "[\"A\",\"A\"]", "[\"A\",\" \"]" }) |objects| {
        const args = try std.fmt.allocPrint(a, "{{\"subject\":\"Decide\",\"description\":\"d\",\"objects\":{s}}}", .{objects});
        defer a.free(args);
        try std.testing.expectError(error.InvalidTaskObjects, core.task_tools.executeCreate(&ctx, args));
    }
    try std.testing.expectEqual(@as(usize, 2), tasks.tasks.items.len);

    var plain_tasks = TaskStore.init(a);
    defer plain_tasks.deinit();
    const plain = ToolContext{ .allocator = a, .tasks = &plain_tasks, .preview = Features.all.with(.task_evidence, false) };
    const single = try core.task_tools.executeCreate(&plain, batch);
    defer a.free(single);
    try std.testing.expectEqualStrings("{\"task\":{\"id\":\"1\",\"subject\":\"Decide\"}}", single);
    try expectUpdate(&plain, "{\"taskId\":\"1\",\"status\":\"completed\"}", "\"ok\":true");
    try std.testing.expectEqual(@as(usize, 0), plain_tasks.closureCount());
}

test "L2 task evidence: a persistent task stores its basis and reopens as a linked successor" {
    const a = std.testing.allocator;
    const bin = tinykg_binary.find(a) orelse return error.SkipZigTest;
    defer a.free(bin);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    _ = harness.normalizeSlashes(path_buffer[0..path_len]);
    const project_dir = path_buffer[0..path_len];
    const store_path = try std.fmt.allocPrint(a, "{s}/task-evidence.kg", .{project_dir});
    defer a.free(store_path);
    var kg = try core.kg_client.KgClient.init(a, .{ .state_root = "/tmp", .domain = "proj-task-evidence", .config_bin = bin, .config_store = store_path, .env_bin = "", .env_store = "" });
    defer kg.deinit();
    kg.ensureReady();
    if (!kg.ready) return error.SkipZigTest;

    var tasks = TaskStore.init(a);
    defer tasks.deinit();
    const ctx = ToolContext{ .allocator = a, .tasks = &tasks, .kg = &kg, .kg_projects_dir = project_dir, .preview = .{ .task_evidence = true, .task_verification = true } };
    const created = try core.task_tools.executeCreate(&ctx, "{\"subject\":\"Decide A\",\"description\":\"d\",\"verification\":{\"criteria\":\"A decided\",\"command\":\"test -f a.txt\"}}");
    defer a.free(created);
    const first = try kgId(created, "\"id\":\"kg-");

    var args_buffer: [512]u8 = undefined;
    try expectRefused(&ctx, try std.fmt.bufPrint(&args_buffer, "{{\"taskId\":\"kg-{d}\",\"status\":\"completed\",\"conclusion\":\"hold\"}}", .{first}), "needs basis");
    try std.testing.expectEqual(.open, try kg.taskStatus(first));
    try expectUpdate(&ctx, try std.fmt.bufPrint(&args_buffer, "{{\"taskId\":\"kg-{d}\",\"status\":\"completed\",\"conclusion\":\"hold\",\"basis\":\"policy 3\",\"evidence\":\"claim p1\"}}", .{first}), "\"closed\":true");
    try std.testing.expect(try storedBeside(&kg, first, "hold\nBasis: policy 3\nEvidence: claim p1"));

    try expectRefused(&ctx, try std.fmt.bufPrint(&args_buffer, "{{\"taskId\":\"kg-{d}\",\"status\":\"in_progress\"}}", .{first}), "needs overturned_by");
    const reopen = "{{\"taskId\":\"kg-{d}\",\"status\":\"in_progress\",\"overturned_by\":\"policy 4 exempts A\"}}";
    const reopened = try core.task_tools.executeUpdate(&ctx, try std.fmt.bufPrint(&args_buffer, reopen, .{first}));
    defer a.free(reopened);
    const successor = try kgId(reopened, "\"reopened_as\":\"kg-");
    try std.testing.expect(successor != first);
    const text = try kg.fetchNodeText(successor);
    defer kg.allocator.free(text);
    const expected = try std.fmt.allocPrint(a, "Decide A\nd\n\nReopens kg-{d}.\nPrevious conclusion: hold\nOverturned by: policy 4 exempts A\n[verification] {{\"criteria\":\"A decided\",\"command\":\"test -f a.txt\"}}", .{first});
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, text);
    try std.testing.expect(try storedBeside(&kg, successor, "Decide A\nd"));
    try std.testing.expectError(error.TaskAlreadyClosed, core.task_tools.executeUpdate(&ctx, try std.fmt.bufPrint(&args_buffer, reopen, .{first})));

    try expectUpdate(&ctx, try std.fmt.bufPrint(&args_buffer, "{{\"taskId\":\"kg-{d}\",\"status\":\"in_progress\"}}", .{successor}), "\"claimed\":true");
    try expectUpdate(&ctx, try std.fmt.bufPrint(&args_buffer, "{{\"taskId\":\"kg-{d}\",\"status\":\"failed\",\"conclusion\":\"not needed\"}}", .{successor}), "\"failed\":true");
    try std.testing.expect(try tasks.renderClosureReview(a, 0) == null);
}

fn storedBeside(kg: *core.kg_client.KgClient, task: u64, needle: []const u8) !bool {
    const a = std.testing.allocator;
    const payload = try kg.neighborsJson(task, 100);
    defer kg.allocator.free(payload);
    const Envelope = struct { edges: []const struct { dst: u64 } };
    const parsed = try std.json.parseFromSlice(Envelope, a, payload, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    for (parsed.value.edges) |edge| {
        const text = kg.fetchNodeText(edge.dst) catch continue;
        defer kg.allocator.free(text);
        if (has(text, needle)) return true;
    }
    return false;
}

fn kgId(text: []const u8, prefix: []const u8) !u64 {
    const start = (std.mem.indexOf(u8, text, prefix) orelse return error.NotPersisted) + prefix.len;
    const end = std.mem.indexOfScalarPos(u8, text, start, '"') orelse return error.NotPersisted;
    return std.fmt.parseInt(u64, text[start..end], 10);
}

const FINAL_ANSWER =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"done\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn toolCall(comptime id: []const u8, comptime name: []const u8, comptime escaped_input: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_" ++ id ++ "\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"" ++ id ++ "\",\"name\":\"" ++ name ++ "\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"" ++ escaped_input ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

test "L2 task evidence: a run lists the conclusions it closed once before its final answer" {
    const a = std.testing.allocator;
    const closing = [_][]const u8{
        toolCall("create", "TaskCreate", "{\\\"subject\\\":\\\"Decide A\\\",\\\"description\\\":\\\"d\\\"}"),
        toolCall("close", "TaskUpdate", "{\\\"taskId\\\":\\\"2\\\",\\\"status\\\":\\\"completed\\\",\\\"conclusion\\\":\\\"hold\\\",\\\"basis\\\":\\\"policy 3\\\",\\\"evidence\\\":\\\"claim p1\\\"}"),
        FINAL_ANSWER,
        FINAL_ANSWER,
    };
    const answering = [_][]const u8{FINAL_ANSWER};
    for ([_]struct { preview: Features, responses: []const []const u8, requests: usize, reviewed: bool }{
        .{ .preview = .{ .task_evidence = true }, .responses = &closing, .requests = 4, .reviewed = true },
        .{ .preview = Features.all.with(.task_evidence, false), .responses = &closing, .requests = 3, .reviewed = false },
        .{ .preview = .{ .task_evidence = true }, .responses = &answering, .requests = 1, .reviewed = false },
    }) |case| {
        var server = try harness.MockServer.startCassette(case.responses, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var io_runtime = @import("platform").signal.threadedIo(a, .{});
        defer io_runtime.deinit();
        var client = core.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "key", "model", url);
        defer client.deinit();
        var conversation = core.conversation.Conversation.init(a);
        defer conversation.deinit();
        try conversation.appendText(.user, "decide A");
        var permission = core.permission.createContext(.bypass_permissions, a);
        permission.no_interactive_prompt = true;
        const defs = try core.tools.toToolDefinitions(a);
        defer a.free(defs);
        var writer = core.writer_backend.WriterBackend.initNull();
        const backend = writer.backend();
        var tasks = TaskStore.init(a);
        defer tasks.deinit();
        const earlier = ToolContext{ .allocator = a, .tasks = &tasks, .preview = .{ .task_evidence = true } };
        a.free(try core.task_tools.executeCreate(&earlier, "{\"subject\":\"Earlier\",\"description\":\"d\"}"));
        try expectUpdate(&earlier, "{\"taskId\":\"1\",\"status\":\"completed\",\"conclusion\":\"from an earlier run\",\"basis\":\"b\",\"evidence\":\"e\"}", "\"ok\":true");

        const result = try core.agent_loop.run(&conversation, client.provider(), defs, &permission, .{
            .max_turns = 8,
            .preview = case.preview,
            .tasks = &tasks,
            .colorize = false,
        }, &backend, a);
        try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, result.stop_reason);
        try std.testing.expectEqual(case.requests, server.requestCount());
        const body = server.lastRequest().?.body();
        try std.testing.expectEqual(case.reviewed, has(body, "[task review]"));
        try std.testing.expectEqual(case.reviewed, has(body, "2: Decide A\\n  Conclusion: hold\\n  Basis: policy 3\\n  Evidence: claim p1"));
        try std.testing.expect(!has(body, "from an earlier run"));
    }
}
