const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const core = @import("test_core");

const testing = std.testing;

const FIRST_REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_s1\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":50,\"output_tokens\":20}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Noted codeword MANGO-4721. " ++ ("alpha " ** 1000) ++ "\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":20}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const SUMMARY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_sum\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":100,\"output_tokens\":40}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Summary: earlier turn stored codeword MANGO-4721.\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":40}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const SECOND_REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_s2\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":60,\"output_tokens\":15}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"The codeword is MANGO-4721.\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":15}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn runCliTurn(
    a: std.mem.Allocator,
    cli: []const u8,
    root: []const u8,
    state: []const u8,
    work: []const u8,
    base_url: []const u8,
    session_id: []const u8,
    prompt: []const u8,
    extra_env: []const []const u8,
) !core.tools_common.SpawnOut {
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
    };
    for (base) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    for (extra_env) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    const tail = [_][]const u8{
        cli,
        "--state-dir",
        state,
        "--sessions-dir",
        state,
        "--base-url",
        base_url,
        "--api-key",
        "sk-ant-test-local",
        "--model",
        "claude-sonnet-4-6",
        "--permission",
        "bypassPermissions",
        "--no-lsp",
        "--session",
        session_id,
        "-p",
        prompt,
    };
    for (tail) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    try argv.append(a, null);
    return core.tools_common.spawnCaptureWithStderrTimed(
        argv.items,
        a,
        null,
        60_000,
        null,
        core.tools_common.MAX_SPAWN_CAPTURE_BYTES,
        work,
    );
}

test "L2 metacodes -p --session resumes prior conversation and triggers auto-compaction" {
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
    try tmp.dir.createDirPath(testing.io, "work");
    const state = try std.fs.path.join(a, &.{ root, "state" });
    const work = try std.fs.path.join(a, &.{ root, "work" });
    const session_id = "0123456789abcdef01234567";

    var server = try harness.MockServer.startCassette(&.{ FIRST_REPLY_SSE, SUMMARY_SSE, SECOND_REPLY_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(a);

    const first = try runCliTurn(a, cli, root, state, work, url, session_id, "Remember codeword MANGO-4721. " ++ ("beta " ** 1000), &.{});
    errdefer std.debug.print("first exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ first.exit_code, first.stdout, first.stderr });
    try testing.expectEqual(@as(i32, 0), first.exit_code);
    try testing.expectEqual(@as(usize, 1), server.requestCount());

    const second = try runCliTurn(
        a,
        cli,
        root,
        state,
        work,
        url,
        session_id,
        "What was the codeword?",
        &.{ "METACODES_FORCE_COMPACT_AT=100", "METACODES_FORCE_COMPACT_KEEP=1" },
    );
    errdefer std.debug.print("second exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ second.exit_code, second.stdout, second.stderr });
    try testing.expectEqual(@as(i32, 0), second.exit_code);
    try testing.expectEqual(@as(usize, 3), server.requestCount());

    const summary_req = server.requestAt(1) orelse return error.NoSummaryRequest;
    try testing.expect(std.mem.indexOf(u8, summary_req.body(), "MANGO-4721") != null);

    const follow_req = server.requestAt(2) orelse return error.NoFollowRequest;
    try testing.expect(std.mem.indexOf(u8, follow_req.body(), "MANGO-4721") != null);
    try testing.expect(std.mem.indexOf(u8, follow_req.body(), "What was the codeword?") != null);
}
