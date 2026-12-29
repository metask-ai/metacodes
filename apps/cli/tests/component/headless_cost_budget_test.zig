const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const core = @import("test_core");

const testing = std.testing;

const TOOL_CALL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10000,\"output_tokens\":200}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_budget_1\",\"name\":\"Glob\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"pattern\\\":\\\"*.zig\\\"}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":200}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const SECOND_REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":50,\"output_tokens\":10}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"should-not-run\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":10}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

test "L2 metacodes -p honors METACODES_COST_BUDGET and stops before sending a second request" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)]);
    const cli = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.mem.span(raw_cli), a);

    for ([_]bool{ false, true }, 0..) |json, idx| {
        const state_name = try std.fmt.allocPrint(a, "state{d}", .{idx});
        const work_name = try std.fmt.allocPrint(a, "work{d}", .{idx});
        try tmp.dir.createDirPath(testing.io, state_name);
        try tmp.dir.createDirPath(testing.io, work_name);
        const state = try std.fs.path.join(a, &.{ root, state_name });
        const work = try std.fs.path.join(a, &.{ root, work_name });

        var server = try harness.MockServer.startCassette(&.{ TOOL_CALL_SSE, SECOND_REPLY_SSE }, 0);
        defer server.stop();

        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        const base = [_][]const u8{
            "/usr/bin/env",
            "-i",
            try std.fmt.allocPrint(a, "HOME={s}", .{root}),
            "PATH=/usr/bin:/bin",
            "TZ=UTC",
            "METACODES_KG_AUTOSTART=0",
            "METACODES_JEV_URL=off",
            "METACODES_NO_PROBE=1",
            "METACODES_NO_UPDATE_CHECK=1",
            "TTY_SKIP_MODEL=1",
            "METACODES_COST_BUDGET=0.000001",
            cli,
            "--state-dir",
            state,
            "--sessions-dir",
            state,
            "--base-url",
            try server.urlOwned(a),
            "--api-key",
            "sk-ant-test-local",
            "--model",
            "claude-sonnet-4-6",
            "--permission",
            "bypassPermissions",
            "--no-lsp",
            "-p",
            "list zig files",
        };
        for (base) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        if (json) try argv.append(a, (try a.dupeZ(u8, "--json")).ptr);
        try argv.append(a, null);

        const out = try core.tools_common.spawnCaptureWithStderrTimed(
            argv.items,
            a,
            null,
            60_000,
            null,
            core.tools_common.MAX_SPAWN_CAPTURE_BYTES,
            work,
        );
        errdefer std.debug.print("json {any} exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ json, out.exit_code, out.stdout, out.stderr });
        try testing.expectEqual(@as(i32, 0), out.exit_code);
        try testing.expectEqual(@as(usize, 1), server.requestCount());
        try testing.expect(std.mem.indexOf(u8, out.stdout, "should-not-run") == null);
        if (json) {
            const parsed = try std.json.parseFromSlice(std.json.Value, a, std.mem.trim(u8, out.stdout, " \t\r\n"), .{});
            defer parsed.deinit();
            const obj = parsed.value.object;
            try testing.expectEqualStrings("budget", obj.get("stop_reason").?.string);
        }
    }
}

const TASK_CALL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_t1\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":10}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_task_1\",\"name\":\"Task\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"description\\\":\\\"cool\\\",\\\"prompt\\\":\\\"hi\\\",\\\"subagent_type\\\":\\\"cool\\\"}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":10}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const TASK_CHILD_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_c1\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"child-done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const TASK_PARENT_FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_p2\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"parent-done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

test "L2 metacodes -p --json prints a stderr warning when a Task agent definition has unsent temperature override" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)]);
    const cli = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.mem.span(raw_cli), a);
    try tmp.dir.createDirPath(testing.io, "state");
    try tmp.dir.createDirPath(testing.io, "work/.claude/agents");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "work/.claude/agents/cool.md",
        .data = "---\nname: cool\ndescription: Fixture agent.\ntemperature: 0.5\n---\nAnswer briefly.\n",
    });
    const state = try std.fs.path.join(a, &.{ root, "state" });
    const work = try std.fs.path.join(a, &.{ root, "work" });

    var server = try harness.MockServer.startCassette(&.{ TASK_CALL_SSE, TASK_CHILD_SSE, TASK_PARENT_FINAL_SSE }, 0);
    defer server.stop();

    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    const base = [_][]const u8{
        "/usr/bin/env",
        "-i",
        try std.fmt.allocPrint(a, "HOME={s}", .{root}),
        "PATH=/usr/bin:/bin",
        "TZ=UTC",
        "METACODES_KG_AUTOSTART=0",
        "METACODES_JEV_URL=off",
        "METACODES_NO_PROBE=1",
        "METACODES_NO_UPDATE_CHECK=1",
        "TTY_SKIP_MODEL=1",
        cli,
        "--state-dir",
        state,
        "--sessions-dir",
        state,
        "--base-url",
        try server.urlOwned(a),
        "--api-key",
        "sk-ant-test-local",
        "--model",
        "claude-sonnet-4-6",
        "--permission",
        "bypassPermissions",
        "--no-lsp",
        "--json",
        "-p",
        "delegate to cool agent",
    };
    for (base) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    try argv.append(a, null);

    const out = try core.tools_common.spawnCaptureWithStderrTimed(
        argv.items,
        a,
        null,
        60_000,
        null,
        core.tools_common.MAX_SPAWN_CAPTURE_BYTES,
        work,
    );
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.exit_code, out.stdout, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, out.stderr, "subagent request overrides not sent on this provider/model: temperature"),
    );
    try testing.expect(std.mem.indexOf(u8, out.stderr, "warning: warning:") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, std.mem.trim(u8, out.stdout, " \t\r\n"), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("end_turn", parsed.value.object.get("stop_reason").?.string);
}
