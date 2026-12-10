const std = @import("std");
const platform = @import("platform");
const pprocess = platform.process;
const pfs = platform.fs;

const testing = std.testing;

const Bins = struct { cli: [:0]const u8, runner: [:0]const u8 };

fn bins(a: std.mem.Allocator) !Bins {
    const cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
    const runner = std.c.getenv("METACODES_TEST_RUNNER_BIN") orelse return error.SkipZigTest;
    return .{ .cli = try a.dupeZ(u8, std.mem.span(cli)), .runner = try a.dupeZ(u8, std.mem.span(runner)) };
}

fn tmpRoot(a: std.mem.Allocator, tmp: *testing.TmpDir) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return a.dupe(u8, buf[0..try tmp.dir.realPath(testing.io, &buf)]);
}

fn doctorJson(a: std.mem.Allocator, program: [:0]const u8, state: [:0]const u8) !pprocess.Captured {
    return pprocess.capture(&.{ program.ptr, "--state-dir", state.ptr, "doctor", "--json", null }, a, .{ .timeout_ms = 60_000, .inherit_env = true });
}

test "metacodes doctor --json hands the runner's stdout, stderr and exit code back through pipes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const paths = try bins(a);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state = try std.fs.path.joinZ(a, &.{ try tmpRoot(a, &tmp), "state" });

    const forwarded = try doctorJson(a, paths.cli, state);
    const direct = try doctorJson(a, paths.runner, state);
    try testing.expectEqual(direct.exit_code, forwarded.exit_code);
    try testing.expectEqualStrings(direct.stdout, forwarded.stdout);
    try testing.expectEqualStrings(direct.stderr, forwarded.stderr);
    const report = try std.json.parseFromSliceLeaky(std.json.Value, a, forwarded.stdout, .{});
    try testing.expect(report.object.get("checks").?.array.items.len > 0);
}

test "ending metacodes ends the runner it handed a long-running subcommand to" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const paths = try bins(a);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(a, &tmp);
    try tmp.dir.createDirPath(testing.io, "skills");
    const state = try std.fs.path.joinZ(a, &.{ root, "state" });
    const skills = try std.fs.path.joinZ(a, &.{ root, "skills" });
    const log_path = try std.fs.path.joinZ(a, &.{ root, "serve.log" });
    const log_fd = pfs.open(log_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    try testing.expect(log_fd >= 0);

    const child = try pprocess.spawnPipesWith(
        &.{ paths.cli.ptr, "--state-dir", state.ptr, "sealed", "serve", "--skills", skills.ptr, "--listen", "0", null },
        .{ .inherit_env = true, .stderr_fd = log_fd },
    );
    pfs.close(log_fd);
    defer child.closeStdout();
    defer child.closeStdin();

    var listening = false;
    for (0..600) |_| {
        const log = std.Io.Dir.cwd().readFileAlloc(testing.io, log_path, a, .limited(1 << 20)) catch "";
        if (std.mem.indexOf(u8, log, "listening on http://127.0.0.1:") != null) {
            listening = true;
            break;
        }
        platform.sync.sleepMs(50);
    }
    if (!listening) {
        child.terminate();
        return error.RunnerNeverListened;
    }

    child.terminate();
    var buf: [256]u8 = undefined;
    const closed = for (0..200) |_| {
        if (!child.pollReadable(50)) continue;
        if (child.read(&buf) <= 0) break true;
    } else false;
    try testing.expect(closed);
}

test "metacodes-runner --help shows a usage line for every kernel subcommand metacodes hands it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const paths = try bins(a);
    const help = try pprocess.capture(&.{ paths.runner.ptr, "--help", null }, a, .{ .timeout_ms = 60_000, .inherit_env = true });
    try testing.expectEqual(@as(i32, 0), help.exit_code);
    for (std.enums.values(@import("metacodes-base").kernel_command.KernelCommand)) |command| {
        const usage = try std.fmt.allocPrint(a, "metacodes-runner [--state-dir <dir>] [--sessions-dir <dir>] {s} ", .{@tagName(command)});
        testing.expect(std.mem.indexOf(u8, help.stdout, usage) != null) catch |err| {
            std.debug.print("no usage line for {s} in:\n{s}\n", .{ @tagName(command), help.stdout });
            return err;
        };
    }
}
