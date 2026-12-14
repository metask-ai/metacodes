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

fn captureVersion(a: std.mem.Allocator, program: [:0]const u8, extra: []const [:0]const u8) !pprocess.Captured {
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    try argv.append(a, program.ptr);
    for (extra) |arg| try argv.append(a, arg.ptr);
    try argv.append(a, null);
    return pprocess.capture(argv.items, a, .{ .timeout_ms = 60_000, .inherit_env = true });
}

fn expectVersionModes(a: std.mem.Allocator, program: [:0]const u8) !struct { short: []const u8, verbose: []const u8, json: []const u8 } {
    const semver = @import("metacodes-base").version.semver;
    const expected_prefix = try std.fmt.allocPrint(a, "metacodes {s}", .{semver});

    const short = try captureVersion(a, program, &.{"--version"});
    try testing.expectEqual(@as(i32, 0), short.exit_code);
    try testing.expectEqual(@as(usize, 0), short.stderr.len);
    try testing.expect(std.mem.endsWith(u8, short.stdout, "\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, short.stdout, "\n"));
    try testing.expect(std.mem.startsWith(u8, short.stdout, expected_prefix));

    const verbose = try captureVersion(a, program, &.{ "--version", "--verbose" });
    try testing.expectEqual(@as(i32, 0), verbose.exit_code);
    try testing.expectEqual(@as(usize, 0), verbose.stderr.len);
    try testing.expect(std.mem.endsWith(u8, verbose.stdout, "\n"));
    try testing.expectEqual(@as(usize, 9), std.mem.count(u8, verbose.stdout, "\n"));
    try testing.expect(std.mem.startsWith(u8, verbose.stdout, short.stdout));
    for ([_][]const u8{ "\ncommit ", "\nzig ", "\ntarget ", "\nagentcore-abi ", "\nconfig-schema ", "\nripgrep ", "\ntinykg ", "\nlayout " }) |needle| {
        try testing.expect(std.mem.indexOf(u8, verbose.stdout, needle) != null);
    }

    const verbose_first = try captureVersion(a, program, &.{ "--verbose", "--version" });
    try testing.expectEqual(@as(i32, 0), verbose_first.exit_code);
    try testing.expectEqual(@as(usize, 0), verbose_first.stderr.len);
    try testing.expectEqualStrings(verbose.stdout, verbose_first.stdout);

    const json_out = try captureVersion(a, program, &.{ "--version", "--json" });
    try testing.expectEqual(@as(i32, 0), json_out.exit_code);
    try testing.expectEqual(@as(usize, 0), json_out.stderr.len);
    try testing.expect(std.mem.endsWith(u8, json_out.stdout, "\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, json_out.stdout, "\n"));
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, json_out.stdout, .{})).object;
    try testing.expectEqualStrings("metacodes", doc.get("name").?.string);
    const expected_short = try std.fmt.allocPrint(a, "metacodes {s}", .{doc.get("version").?.string});
    try testing.expectEqualStrings(expected_short, std.mem.trimEnd(u8, short.stdout, "\r\n"));
    try testing.expect(doc.get("contract") != null);
    try testing.expect(doc.get("expected_runtime_assets") != null);

    const json_with_verbose = try captureVersion(a, program, &.{ "--version", "--verbose", "--json" });
    try testing.expectEqual(@as(i32, 0), json_with_verbose.exit_code);
    try testing.expectEqual(@as(usize, 0), json_with_verbose.stderr.len);
    try testing.expectEqualStrings(json_out.stdout, json_with_verbose.stdout);

    return .{ .short = short.stdout, .verbose = verbose.stdout, .json = json_out.stdout };
}

test "L2 version: metacodes and metacodes-runner print one line by default, 9-line identity with --verbose, and unchanged JSON with --json" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const paths = try bins(a);

    const cli = try expectVersionModes(a, paths.cli);
    const runner = try expectVersionModes(a, paths.runner);
    try testing.expectEqualStrings(cli.short, runner.short);
    try testing.expectEqualStrings(cli.verbose, runner.verbose);
    try testing.expectEqualStrings(cli.json, runner.json);
}
