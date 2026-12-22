const std = @import("std");
const builtin = @import("builtin");
const core = @import("test_core");

const testing = std.testing;

const CODEX_ROLLOUT =
    \\{"type":"session_meta","payload":{"id":"x","cwd":"/elsewhere"}}
    \\{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"rename the flag"}]}}
    \\{"type":"response_item","payload":{"type":"function_call","name":"shell","arguments":"{\"command\":[\"rg\",\"--flag\"]}","call_id":"call_1"}}
    \\{"type":"response_item","payload":{"type":"function_call_output","call_id":"call_1","output":"main.zig:3"}}
    \\{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"renamed in main.zig"}]}}
;

const Case = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8,
    state: []const u8,
    work: []const u8,
    cli: []const u8,

    fn init(self: *Case) !bool {
        if (builtin.os.tag == .windows) return false;
        const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return false;
        self.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer self.arena_state.deinit();
        const a = self.arena_state.allocator();
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try a.dupe(u8, root_buf[0..try self.tmp.dir.realPath(testing.io, &root_buf)]);
        for ([_][]const u8{ "state", "work" }) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        self.state = try std.fs.path.join(a, &.{ self.root, "state" });
        self.work = try std.fs.path.join(a, &.{ self.root, "work" });
        self.cli = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.mem.span(raw_cli), a);
        return true;
    }

    fn deinit(self: *Case) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn run(self: *Case, args: []const []const u8) !core.tools_common.SpawnOut {
        return self.runAs(self.cli, args);
    }

    fn runAs(self: *Case, program: []const u8, args: []const []const u8) !core.tools_common.SpawnOut {
        const a = self.arena_state.allocator();
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        const base = [_][]const u8{
            "/usr/bin/env",
            "-i",
            try std.fmt.allocPrint(a, "HOME={s}", .{self.root}),
            "PATH=/usr/bin:/bin",
            "METACODES_KG_AUTOSTART=0",
            "METACODES_JEV_URL=off",
            "METACODES_NO_PROBE=1",
            program,
            "--state-dir",
            self.state,
        };
        for (base) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        for (args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        try argv.append(a, null);
        return core.tools_common.spawnCaptureWithStderrTimed(argv.items, a, null, 60_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, self.work);
    }
};

test "metacodes import codex <file> stores a session that /resume lists and loads in the current directory" {
    var case: Case = undefined;
    if (!try case.init()) return error.SkipZigTest;
    defer case.deinit();
    const a = case.arena_state.allocator();
    try case.tmp.dir.writeFile(testing.io, .{ .sub_path = "rollout.jsonl", .data = CODEX_ROLLOUT });
    const rollout = try std.fs.path.join(a, &.{ case.root, "rollout.jsonl" });

    const out = try case.run(&.{ "import", "codex", rollout });
    testing.expectEqual(@as(i32, 0), out.exit_code) catch |err| {
        std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ out.stdout, out.stderr });
        return err;
    };

    const list = try core.transcript.listSessions(case.work, .{ .path = case.state }, a);
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expect(std.mem.indexOf(u8, out.stdout, "imported 4 messages as 'rename the flag'\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.stdout, list[0].id) == null);
    try testing.expectEqualStrings("rename the flag", list[0].title);

    var conversation = core.conversation.Conversation.init(a);
    try core.transcript.loadTranscript(&conversation, list[0].path, a);
    const messages = conversation.messages.items;
    try testing.expectEqual(@as(usize, 4), messages.len);
    try testing.expectEqualStrings("shell", messages[1].blocks[0].tool_use.name);
    try testing.expectEqualStrings("call_1", messages[2].blocks[0].tool_result.tool_use_id);
    try testing.expectEqualStrings("main.zig:3", messages[2].blocks[0].tool_result.content);
    try testing.expectEqualStrings("renamed in main.zig", messages[3].blocks[0].text);
}

test "metacodes import refuses an unknown source and a file that is not a session, storing nothing" {
    var case: Case = undefined;
    if (!try case.init()) return error.SkipZigTest;
    defer case.deinit();
    const a = case.arena_state.allocator();
    try case.tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "not json\nat all\n" });
    const notes = try std.fs.path.join(a, &.{ case.root, "notes.txt" });

    const unknown = try case.run(&.{ "import", "cursor", notes });
    try testing.expectEqual(@as(i32, 2), unknown.exit_code);
    try testing.expect(std.mem.indexOf(u8, unknown.stderr, "unknown source 'cursor'") != null);

    const invalid = try case.run(&.{ "import", "claude-code", notes });
    try testing.expectEqual(@as(i32, 1), invalid.exit_code);
    try testing.expect(std.mem.indexOf(u8, invalid.stderr, "not a session file") != null);

    const list = try core.transcript.listSessions(case.work, .{ .path = case.state }, a);
    try testing.expectEqual(@as(usize, 0), list.len);
}

test "metacodes import run under another command name names that command in the resume hint" {
    var case: Case = undefined;
    if (!try case.init()) return error.SkipZigTest;
    defer case.deinit();
    const a = case.arena_state.allocator();
    try case.tmp.dir.writeFile(testing.io, .{ .sub_path = "rollout.jsonl", .data = CODEX_ROLLOUT });
    const rollout = try std.fs.path.join(a, &.{ case.root, "rollout.jsonl" });
    try case.tmp.dir.symLink(testing.io, case.cli, "mc", .{});
    const renamed = try std.fs.path.join(a, &.{ case.root, "mc" });

    const out = try case.runAs(renamed, &.{ "import", "codex", rollout });
    testing.expectEqual(@as(i32, 0), out.exit_code) catch |err| {
        std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ out.stdout, out.stderr });
        return err;
    };
    const list = try core.transcript.listSessions(case.work, .{ .path = case.state }, a);
    try testing.expectEqual(@as(usize, 1), list.len);
    const hint = try std.fmt.allocPrint(a, "resume it here with: mc --state-dir {s} --resume 'rename the flag'\n", .{case.state});
    try testing.expect(std.mem.indexOf(u8, out.stdout, hint) != null);
    try testing.expect(std.mem.indexOf(u8, out.stdout, list[0].id) == null);
}

test "metacodes --sessions-dir import writes to sessions dir and prints shell-quoted resume hint" {
    var case: Case = undefined;
    if (!try case.init()) return error.SkipZigTest;
    defer case.deinit();
    const a = case.arena_state.allocator();
    try case.tmp.dir.writeFile(testing.io, .{ .sub_path = "rollout.jsonl", .data = CODEX_ROLLOUT });
    const rollout = try std.fs.path.join(a, &.{ case.root, "rollout.jsonl" });
    try case.tmp.dir.createDirPath(testing.io, "shared sessions");
    const sessions = try std.fs.path.join(a, &.{ case.root, "shared sessions" });

    const out = try case.run(&.{ "--sessions-dir", sessions, "import", "codex", rollout });
    testing.expectEqual(@as(i32, 0), out.exit_code) catch |err| {
        std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ out.stdout, out.stderr });
        return err;
    };
    const in_sessions = try core.transcript.listSessions(case.work, .{ .path = sessions }, a);
    try testing.expectEqual(@as(usize, 1), in_sessions.len);
    const in_state = try core.transcript.listSessions(case.work, .{ .path = case.state }, a);
    try testing.expectEqual(@as(usize, 0), in_state.len);
    const hint = try std.fmt.allocPrint(
        a,
        "resume it here with: metacodes --state-dir {s} --sessions-dir '{s}' --resume 'rename the flag'\n",
        .{ case.state, sessions },
    );
    try testing.expect(std.mem.indexOf(u8, out.stdout, hint) != null);
    try testing.expect(std.mem.indexOf(u8, out.stdout, in_sessions[0].id) == null);
}

test "metacodes doctor runs standalone without metacodes-runner beside it" {
    var case: Case = undefined;
    if (!try case.init()) return error.SkipZigTest;
    defer case.deinit();
    const a = case.arena_state.allocator();
    try case.tmp.dir.createDirPath(testing.io, "lonely");
    const lonely_name = if (@import("builtin").os.tag == .windows) "metacodes.exe" else "metacodes";
    const lonely_rel = try std.fs.path.join(a, &.{ "lonely", lonely_name });
    try std.Io.Dir.cwd().copyFile(case.cli, case.tmp.dir, lonely_rel, testing.io, .{});
    const lonely = try std.fs.path.join(a, &.{ case.root, lonely_rel });

    const out = try case.runAs(lonely, &.{ "doctor", "--json" });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    const report = try std.json.parseFromSliceLeaky(std.json.Value, a, out.stdout, .{});
    try testing.expect(report.object.get("checks").?.array.items.len > 0);
}

test "L2 B1: metacodes import codex strips ESC/OSC/CSI/BEL from stdout and sanitized resume hint round-trips to the imported session" {
    var case: Case = undefined;
    if (!try case.init()) return error.SkipZigTest;
    defer case.deinit();
    const a = case.arena_state.allocator();
    const malicious_rollout =
        "{\"type\":\"session_meta\",\"payload\":{\"id\":\"x\",\"cwd\":\"/elsewhere\"}}\n" ++
        "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"fix\\u001b]0;pwn\\u0007 \\u001b[2J\\u001b[31mthe\\u001b[0m build\"}]}}\n" ++
        "{\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}}\n";
    try case.tmp.dir.writeFile(testing.io, .{ .sub_path = "malicious.jsonl", .data = malicious_rollout });
    const rollout = try std.fs.path.join(a, &.{ case.root, "malicious.jsonl" });

    const out = try case.run(&.{ "import", "codex", rollout });
    testing.expectEqual(@as(i32, 0), out.exit_code) catch |err| {
        std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ out.stdout, out.stderr });
        return err;
    };

    try testing.expect(std.mem.indexOfScalar(u8, out.stdout, 0x1b) == null);
    try testing.expect(std.mem.indexOfScalar(u8, out.stdout, 0x07) == null);
    try testing.expect(std.mem.indexOf(u8, out.stdout, "imported 2 messages as 'fix the build'\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.stdout, "--resume 'fix the build'\n") != null);

    const list = try core.transcript.listSessions(case.work, .{ .path = case.state }, a);
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expect(std.mem.indexOf(u8, out.stdout, list[0].id) == null);

    var resolved = try core.session_query.resolve(a, list, .{ .query = "fix the build" });
    defer resolved.deinit(a);
    try testing.expect(resolved == .one);
    try testing.expectEqualStrings(list[0].id, resolved.one.entry.id);
}
