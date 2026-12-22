const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const core = @import("test_core");
const startup = @import("metacodes-runner").startup;
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");

test "install names the next step while the state root has neither a sign-in nor a .env (#484)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const installation = startup.commands(std.testing.io).install;
    try cc.writeInstallNextStep(installation, &out.writer, root, "metacodes-dev");
    const env_path = try std.fs.path.join(a, &.{ root, ".env" });
    defer a.free(env_path);
    const expected = try std.fmt.allocPrint(a,
        \\  next: run `metacodes-dev` and type /login to sign in to Metask,
        \\        or put your provider key in {s} (template: .env.example), then run it
        \\
    , .{env_path});
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, out.written());

    // Signed in, or configured: nothing to say.
    for ([_][]const u8{ "auth.json", ".env" }) |name| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "{}" });
        var quiet: std.Io.Writer.Allocating = .init(a);
        defer quiet.deinit();
        try cc.writeInstallNextStep(installation, &quiet.writer, root, "metacodes");
        try std.testing.expectEqualStrings("", quiet.written());
        try tmp.dir.deleteFile(std.testing.io, name);
    }
}

test "--resume parses optional query, value-less latest, and A1-A14 vectors while keeping non-print exclusions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    {
        const c = cli_args.parse(&[_][*:0]const u8{ "metacodes", "--resume" }, a);
        try std.testing.expect(c.parse_error == null);
        try std.testing.expect(c.resume_session.? == .latest);
        try std.testing.expect(c.session_id == null);
    }

    {
        const c = cli_args.parse(&[_][*:0]const u8{ "metacodes", "--resume", "--model", "m" }, a);
        try std.testing.expect(c.parse_error == null);
        try std.testing.expect(c.resume_session.? == .latest);
        try std.testing.expectEqualStrings("m", c.model);
    }

    {
        const c = cli_args.parse(&[_][*:0]const u8{ "metacodes", "--resume", "-p", "hi" }, a);
        try std.testing.expect(c.parse_error == null);
        try std.testing.expect(c.resume_session.? == .latest);
        try std.testing.expectEqualStrings("hi", c.prompt.?);
    }

    {
        const c = cli_args.parseWithStdin(&[_][*:0]const u8{ "metacodes", "--resume", "-" }, a, "hello from stdin\n");
        try std.testing.expect(c.parse_error == null);
        try std.testing.expect(c.resume_session.? == .latest);
        try std.testing.expectEqualStrings("hello from stdin\n", c.prompt.?);
    }

    {
        const c = cli_args.parse(&[_][*:0]const u8{ "metacodes", "-p", "hi", "--resume" }, a);
        try std.testing.expect(c.parse_error == null);
        try std.testing.expect(c.resume_session.? == .latest);
        try std.testing.expectEqualStrings("hi", c.prompt.?);
    }

    {
        const c = cli_args.parse(&[_][*:0]const u8{ "metacodes", "--resume", "fix the build" }, a);
        try std.testing.expect(c.parse_error == null);
        try std.testing.expectEqualStrings("fix the build", c.resume_session.?.query);
    }

    {
        const c = cli_args.parse(&[_][*:0]const u8{ "metacodes", "--resume", "fix the build", "-p", "hi" }, a);
        try std.testing.expect(c.parse_error == null);
        try std.testing.expectEqualStrings("fix the build", c.resume_session.?.query);
        try std.testing.expectEqualStrings("hi", c.prompt.?);
    }

    {
        const c = cli_args.parse(&[_][*:0]const u8{ "metacodes", "--resume=-foo" }, a);
        try std.testing.expect(c.parse_error == null);
        try std.testing.expectEqualStrings("-foo", c.resume_session.?.query);
    }

    {
        const c = cli_args.parse(&[_][*:0]const u8{ "metacodes", "--resume=--model" }, a);
        try std.testing.expect(c.parse_error == null);
        try std.testing.expectEqualStrings("--model", c.resume_session.?.query);
    }

    {
        const c = cli_args.parse(&[_][*:0]const u8{ "metacodes", "--resume=\xe4\xbd\xa0\xe5\xa5\xbd \xc2\xb7 12-19 16:56:07" }, a);
        try std.testing.expect(c.parse_error == null);
        try std.testing.expectEqualStrings("\xe4\xbd\xa0\xe5\xa5\xbd \xc2\xb7 12-19 16:56:07", c.resume_session.?.query);
    }

    const empty_cases = [_][]const [*:0]const u8{
        &.{ "metacodes", "--resume", "" },
        &.{ "metacodes", "--resume=" },
    };
    for (empty_cases) |argv| {
        const c = cli_args.parse(argv, a);
        try std.testing.expectEqualStrings("empty value for --resume", c.parse_error.?);
    }

    {
        const c = cli_args.parse(&[_][*:0]const u8{ "metacodes", "--resume", "a", "--resume", "b" }, a);
        try std.testing.expect(c.parse_error == null);
        try std.testing.expectEqualStrings("b", c.resume_session.?.query);
    }

    {
        const c = cli_args.parse(&[_][*:0]const u8{ "metacodes", "--resume", "a", "--resume" }, a);
        try std.testing.expect(c.parse_error == null);
        try std.testing.expect(c.resume_session.? == .latest);
    }

    {
        const c = cli_args.parse(&[_][*:0]const u8{ "metacodes", "--resume", "foo", "bar" }, a);
        try std.testing.expectEqualStrings("unexpected positional argument 'bar' (metacodes takes no positionals)", c.parse_error.?);
    }

    {
        const c = cli_args.parse(&[_][*:0]const u8{ "metacodes", "--resume", "000001a25100000000000005" }, a);
        try std.testing.expect(c.parse_error == null);
        try std.testing.expectEqualStrings("000001a25100000000000005", c.resume_session.?.query);
    }

    const Conflict = struct { argv: []const [*:0]const u8, flag: []const u8 };
    const conflicts = [_]Conflict{
        .{ .argv = &.{ "metacodes", "serve", "--resume", "x" }, .flag = "serve" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--resume-response", "{}" }, .flag = "--resume-response" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--session", "0123456789abcdef01234567" }, .flag = "--session" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--agent-name", "w" }, .flag = "--agent-name" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--dump-prompt" }, .flag = "--dump-prompt" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--dump-plugins" }, .flag = "--dump-plugins" },
    };
    for (conflicts) |c| {
        const config = cli_args.parse(c.argv, a);
        const expected = try std.fmt.allocPrint(a, "--resume cannot be combined with {s}", .{c.flag});
        try std.testing.expectEqualStrings(expected, config.parse_error.?);
    }
}

const RESUME_TURN1_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"alpha-reply-marker\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const RESUME_TURN2_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":20,\"output_tokens\":2}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"beta-reply-marker\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn containsAnyHex24Id(text: []const u8) bool {
    var run_len: usize = 0;
    for (text, 0..) |c, i| {
        const is_hex = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
        if (is_hex) {
            run_len += 1;
            if (run_len == 24) {
                const before_ok = (i + 1 == 24) or !std.ascii.isAlphanumeric(text[i + 1 - 25]);
                const after_ok = (i + 1 == text.len) or !std.ascii.isAlphanumeric(text[i + 1]);
                if (before_ok and after_ok) return true;
            }
        } else {
            run_len = 0;
        }
    }
    return false;
}

fn seedHeadlessSession(
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    cwd: []const u8,
    id: []const u8,
    title: []const u8,
    user_marker: []const u8,
    created_at_ms: i64,
    last_modified_ns: i64,
    creator_product: []const u8,
    writer_product: []const u8,
) !void {
    const sid = core.session_id.SessionId.fromSlice(id) orelse return error.InvalidSessionId;
    const canon_cwd = try core.transcript.canonicalSessionCwd(allocator, cwd);
    defer allocator.free(canon_cwd);
    const dir = try core.transcript.sessionDir(allocator, .{ .path = state_dir }, canon_cwd, sid);
    defer allocator.free(dir);
    try core.util_fs.mkdirParents(dir);

    const meta = try std.json.Stringify.valueAlloc(allocator, .{
        .format_version = @as(u32, 1),
        .writer_product = writer_product,
        .creator_product = creator_product,
        .kernel_version = "0.23.0",
        .model = "claude-sonnet-4-6",
        .created_at_ms = created_at_ms,
        .last_modified_ns = last_modified_ns,
        .message_count = @as(usize, 2),
        .title_guess = title,
        .custom_title = "",
        .archived = false,
        .compact_boundary = @as(usize, 0),
        .compact_summary = @as(?[]const u8, null),
    }, .{});
    defer allocator.free(meta);
    const meta_path = try std.fs.path.join(allocator, &.{ dir, "meta.json" });
    defer allocator.free(meta_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = meta_path, .data = meta });

    const body = try std.fmt.allocPrint(
        allocator,
        "{{\"role\":\"user\",\"blocks\":[{{\"type\":\"text\",\"text\":{f}}}]}}\n{{\"role\":\"assistant\",\"blocks\":[{{\"type\":\"text\",\"text\":\"ack-{s}\"}}]}}\n",
        .{ std.json.fmt(title, .{}), user_marker },
    );
    defer allocator.free(body);
    const transcript_path = try std.fs.path.join(allocator, &.{ dir, "transcript.jsonl" });
    defer allocator.free(transcript_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = transcript_path, .data = body });
}

fn runCliHeadless(
    allocator: std.mem.Allocator,
    cli: []const u8,
    root: []const u8,
    state: []const u8,
    work: []const u8,
    base_url: []const u8,
    args: []const []const u8,
    stdin_payload: ?[]const u8,
) !core.tools_common.SpawnOut {
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    if (stdin_payload) |payload| {
        const stdin_file = try std.fs.path.join(allocator, &.{ root, "stdin_prompt.txt" });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = stdin_file, .data = payload });
        for ([_][]const u8{ "/bin/sh", "-c", "exec \"$@\" < \"$0\"", stdin_file }) |arg| {
            try argv.append(allocator, (try allocator.dupeZ(u8, arg)).ptr);
        }
    }
    const base = [_][]const u8{
        "/usr/bin/env",
        "-i",
        try std.fmt.allocPrint(allocator, "HOME={s}", .{root}),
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
        base_url,
        "--api-key",
        "sk-ant-test-local",
        "--model",
        "claude-sonnet-4-6",
        "--no-lsp",
    };
    for (base) |arg| try argv.append(allocator, (try allocator.dupeZ(u8, arg)).ptr);
    for (args) |arg| try argv.append(allocator, (try allocator.dupeZ(u8, arg)).ptr);
    try argv.append(allocator, null);
    return core.tools_common.spawnCaptureWithStderrTimed(
        argv.items,
        allocator,
        null,
        60_000,
        null,
        core.tools_common.MAX_SPAWN_CAPTURE_BYTES,
        work,
    );
}

test "L2 -p --resume: value-less latest, stdin A4, exact title, cross-source D20, same-second, silent 24-hex ID, and empty directory" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)]);
    for ([_][]const u8{ "state", "empty_state", "work" }) |dir| try tmp.dir.createDirPath(std.testing.io, dir);
    const state = try std.fs.path.join(a, &.{ root, "state" });
    const empty_state = try std.fs.path.join(a, &.{ root, "empty_state" });
    const work = try std.fs.path.join(a, &.{ root, "work" });
    const cli = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, std.mem.span(raw_cli), a);

    var server = try harness.MockServer.startCassette(&.{
        RESUME_TURN1_SSE,
        RESUME_TURN2_SSE,
        RESUME_TURN2_SSE,
        RESUME_TURN2_SSE,
        RESUME_TURN2_SSE,
        RESUME_TURN2_SSE,
    }, 0);
    defer server.stop();
    const base_url = try server.urlOwned(a);

    const no_sess = try runCliHeadless(a, cli, root, empty_state, work, base_url, &.{ "-p", "hi", "--resume" }, null);
    try std.testing.expectEqual(@as(i32, 1), no_sess.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, no_sess.stderr, "error: --resume: no saved sessions in this directory.") != null);
    try std.testing.expect(!containsAnyHex24Id(no_sess.stderr));
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());

    const turn1 = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "-p", "first-turn-alpha" }, null);
    try std.testing.expectEqual(@as(i32, 0), turn1.exit_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());

    const turn2 = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "--resume", "-p", "second-turn-beta" }, null);
    try std.testing.expectEqual(@as(i32, 0), turn2.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, turn2.stderr, "Resuming: first-turn-alpha") != null);
    try std.testing.expect(!containsAnyHex24Id(turn2.stderr));
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    const req2 = server.requestAt(1).?.body();
    try std.testing.expect(std.mem.indexOf(u8, req2, "first-turn-alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "alpha-reply-marker") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "second-turn-beta") != null);

    const turn3_stdin = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "--resume", "-" }, "third-turn-stdin\n");
    try std.testing.expectEqual(@as(i32, 0), turn3_stdin.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, turn3_stdin.stderr, "Resuming: first-turn-alpha") != null);
    try std.testing.expect(!containsAnyHex24Id(turn3_stdin.stderr));
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    const req3 = server.requestAt(2).?.body();
    try std.testing.expect(std.mem.indexOf(u8, req3, "second-turn-beta") != null);
    try std.testing.expect(std.mem.indexOf(u8, req3, "third-turn-stdin") != null);

    const list_after_latest = try core.transcript.listSessions(work, .{ .path = state }, a);
    try std.testing.expectEqual(@as(usize, 1), list_after_latest.len);

    try seedHeadlessSession(a, state, work, "000001a251000000000000a1", "shared title", "mc-shared-marker", 1_797_760_800_000, 900, "metacodes", "metacodes");
    try seedHeadlessSession(a, state, work, "000001a251000000000000a2", "shared title", "mw-shared-marker", 1_797_768_000_000, 800, "metawork", "metawork");
    try seedHeadlessSession(a, state, work, "000001a251000000000000b1", "same sec", "sec-one-marker", 1_797_784_200_000, 700, "metacodes", "metacodes");
    try seedHeadlessSession(a, state, work, "000001a251000000000000b2", "same sec", "sec-two-marker", 1_797_784_200_000, 600, "metacodes", "metacodes");
    try seedHeadlessSession(a, state, work, "000001a251000000000000c1", "exact target", "exact-target-marker", 1_797_700_000_000, 500, "metacodes", "metacodes");

    const amb_cross = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "-p", "ping", "--resume", "shared title" }, null);
    try std.testing.expectEqual(@as(i32, 1), amb_cross.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, amb_cross.stderr, "shared title [metacodes]") != null);
    try std.testing.expect(std.mem.indexOf(u8, amb_cross.stderr, "shared title [metawork]") != null);
    try std.testing.expect(!containsAnyHex24Id(amb_cross.stderr));
    try std.testing.expect(std.mem.indexOf(u8, amb_cross.stderr, "1)") == null);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());

    const amb_sec = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "-p", "ping", "--resume", "same sec" }, null);
    try std.testing.expectEqual(@as(i32, 1), amb_sec.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, amb_sec.stderr, "same second") != null);
    try std.testing.expect(std.mem.indexOf(u8, amb_sec.stderr, "Copy one line above") == null);
    try std.testing.expect(!containsAnyHex24Id(amb_sec.stderr));
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());

    const bad_num = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "-p", "ping", "--resume", "1" }, null);
    try std.testing.expectEqual(@as(i32, 1), bad_num.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, bad_num.stderr, "no session matching") != null);
    try std.testing.expect(!containsAnyHex24Id(bad_num.stderr));
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());

    const bad_prefix = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "-p", "ping", "--resume", "000001a25100" }, null);
    try std.testing.expectEqual(@as(i32, 1), bad_prefix.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, bad_prefix.stderr, "no session matching") != null);
    try std.testing.expect(!containsAnyHex24Id(bad_prefix.stderr));
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());

    const exact_run = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "-p", "follow-exact", "--resume", "exact target" }, null);
    try std.testing.expectEqual(@as(i32, 0), exact_run.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, exact_run.stderr, "Resuming: exact target") != null);
    try std.testing.expect(!containsAnyHex24Id(exact_run.stderr));
    try std.testing.expectEqual(@as(usize, 4), server.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(3).?.body(), "exact-target-marker") != null);

    const scoped_run = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "-p", "follow-mw", "--resume", "shared title [metawork]" }, null);
    try std.testing.expectEqual(@as(i32, 0), scoped_run.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, scoped_run.stderr, "Resuming: shared title") != null);
    try std.testing.expect(!containsAnyHex24Id(scoped_run.stderr));
    try std.testing.expectEqual(@as(usize, 5), server.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(4).?.body(), "mw-shared-marker") != null);

    const silent_id_run = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "-p", "follow-id", "--resume", "000001a251000000000000a1" }, null);
    try std.testing.expectEqual(@as(i32, 0), silent_id_run.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, silent_id_run.stderr, "Resuming: shared title") != null);
    try std.testing.expect(!containsAnyHex24Id(silent_id_run.stderr));
    try std.testing.expectEqual(@as(usize, 6), server.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(5).?.body(), "mc-shared-marker") != null);
}

test "L2 B1 -p --resume: strips ESC/OSC/CSI/BEL in Resuming:, ambiguity errors, and round-trips sanitized title" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)]);
    for ([_][]const u8{ "state", "work" }) |dir| try tmp.dir.createDirPath(std.testing.io, dir);
    const state = try std.fs.path.join(a, &.{ root, "state" });
    const work = try std.fs.path.join(a, &.{ root, "work" });
    const cli = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, std.mem.span(raw_cli), a);

    var server = try harness.MockServer.startCassette(&.{
        RESUME_TURN2_SSE,
        RESUME_TURN2_SSE,
    }, 0);
    defer server.stop();
    const base_url = try server.urlOwned(a);

    try seedHeadlessSession(a, state, work, "000001a251000000000000d1", "fix\x1b]0;pwn\x07\x1b[2J the build", "sanitized-unique-marker", 1_797_760_800_000, 900, "metacodes", "metacodes");
    try seedHeadlessSession(a, state, work, "000001a251000000000000d2", "esc\x1b]0;pwn\x07dup", "esc-mc-marker", 1_797_760_900_000, 800, "metacodes", "metacodes");
    try seedHeadlessSession(a, state, work, "000001a251000000000000d3", "esc\x1b[31mdup", "esc-mw-marker", 1_797_761_000_000, 700, "metawork", "metawork");

    const latest_run = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "--resume", "-p", "via-latest" }, null);
    try std.testing.expectEqual(@as(i32, 0), latest_run.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, latest_run.stderr, "Resuming: fix the build") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, latest_run.stderr, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, latest_run.stderr, 0x07) == null);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(0).?.body(), "sanitized-unique-marker") != null);

    const roundtrip_run = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "--resume", "fix the build", "-p", "via-sanitized" }, null);
    try std.testing.expectEqual(@as(i32, 0), roundtrip_run.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, roundtrip_run.stderr, "Resuming: fix the build") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, roundtrip_run.stderr, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, roundtrip_run.stderr, 0x07) == null);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(1).?.body(), "sanitized-unique-marker") != null);

    const amb_run = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "--resume", "escdup", "-p", "ping" }, null);
    try std.testing.expectEqual(@as(i32, 1), amb_run.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, amb_run.stderr, "escdup [metacodes]") != null);
    try std.testing.expect(std.mem.indexOf(u8, amb_run.stderr, "escdup [metawork]") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, amb_run.stderr, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, amb_run.stderr, 0x07) == null);
    try std.testing.expect(!containsAnyHex24Id(amb_run.stderr));
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
}

test "L2 U5 -p --session: fresh session starts clean and subsequent -p --session resumes prior conversation without creating a second session" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try a.dupe(u8, root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)]);
    for ([_][]const u8{ "state", "work" }) |dir| try tmp.dir.createDirPath(std.testing.io, dir);
    const state = try std.fs.path.join(a, &.{ root, "state" });
    const work = try std.fs.path.join(a, &.{ root, "work" });
    const cli = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, std.mem.span(raw_cli), a);

    var server = try harness.MockServer.startCassette(&.{
        RESUME_TURN1_SSE,
        RESUME_TURN2_SSE,
    }, 0);
    defer server.stop();
    const base_url = try server.urlOwned(a);
    const sid = "000001a251000000000000e5";

    const turn1 = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "--session", sid, "-p", "u5-turn-one-prompt" }, null);
    try std.testing.expectEqual(@as(i32, 0), turn1.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, turn1.stderr, "Resuming:") == null);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(0).?.body(), "u5-turn-one-prompt") != null);

    const turn2 = try runCliHeadless(a, cli, root, state, work, base_url, &.{ "--session", sid, "-p", "u5-turn-two-prompt" }, null);
    try std.testing.expectEqual(@as(i32, 0), turn2.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, turn2.stderr, "Resuming:") == null);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    const req2 = server.requestAt(1).?.body();
    try std.testing.expect(std.mem.indexOf(u8, req2, "u5-turn-one-prompt") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "alpha-reply-marker") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "u5-turn-two-prompt") != null);

    const list = try core.transcript.listSessions(work, .{ .path = state }, a);
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqualStrings(sid, list[0].id);
}
