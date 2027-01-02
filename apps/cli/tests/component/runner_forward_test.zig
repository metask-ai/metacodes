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

fn doctorJson(a: std.mem.Allocator, program: [:0]const u8, state: [:0]const u8, as_subcommand: bool) !pprocess.Captured {
    if (as_subcommand) {
        return pprocess.capture(&.{ program.ptr, "--state-dir", state.ptr, "runner", "doctor", "--json", null }, a, .{ .timeout_ms = 60_000, .inherit_env = true });
    }
    return pprocess.capture(&.{ program.ptr, "--state-dir", state.ptr, "doctor", "--json", null }, a, .{ .timeout_ms = 60_000, .inherit_env = true });
}

test "metacodes doctor --json matches metacodes runner and standalone metacodes-runner" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const paths = try bins(a);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state = try std.fs.path.joinZ(a, &.{ try tmpRoot(a, &tmp), "state" });

    const direct_cli = try doctorJson(a, paths.cli, state, false);
    const merged_runner = try doctorJson(a, paths.cli, state, true);
    const standalone = try doctorJson(a, paths.runner, state, false);
    try testing.expectEqual(standalone.exit_code, direct_cli.exit_code);
    try testing.expectEqualStrings(standalone.stdout, direct_cli.stdout);
    try testing.expectEqualStrings(standalone.stderr, direct_cli.stderr);
    try testing.expectEqual(direct_cli.exit_code, merged_runner.exit_code);
    try testing.expectEqualStrings(direct_cli.stdout, merged_runner.stdout);
    try testing.expectEqualStrings(direct_cli.stderr, merged_runner.stderr);
    const report = try std.json.parseFromSliceLeaky(std.json.Value, a, direct_cli.stdout, .{});
    try testing.expect(report.object.get("checks").?.array.items.len > 0);
}

test "ending metacodes ends a long-running kernel subcommand" {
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

    var child = try pprocess.spawnPipesWith(
        &.{ paths.cli.ptr, "--state-dir", state.ptr, "sealed", "serve", "--skills", skills.ptr, "--listen", "0", null },
        .{ .inherit_env = true, .stderr_fd = log_fd },
    );
    pfs.close(log_fd);
    defer child.terminate();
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

test "metacodes runner --help and standalone metacodes-runner --help show unified metacodes runner usage lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const paths = try bins(a);
    const merged_help = try pprocess.capture(&.{ paths.cli.ptr, "runner", "--help", null }, a, .{ .timeout_ms = 60_000, .inherit_env = true });
    const standalone_help = try pprocess.capture(&.{ paths.runner.ptr, "--help", null }, a, .{ .timeout_ms = 60_000, .inherit_env = true });
    try testing.expectEqual(@as(i32, 0), merged_help.exit_code);
    try testing.expectEqual(@as(i32, 0), standalone_help.exit_code);
    try testing.expectEqualStrings(standalone_help.stdout, merged_help.stdout);
    try testing.expect(std.mem.indexOf(u8, merged_help.stdout, "metacodes-runner") == null);
    for (std.enums.values(@import("metacodes-base").kernel_command.KernelCommand)) |command| {
        const usage = try std.fmt.allocPrint(a, "metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] {s} ", .{@tagName(command)});
        testing.expect(std.mem.indexOf(u8, merged_help.stdout, usage) != null) catch |err| {
            std.debug.print("no usage line for {s} in:\n{s}\n", .{ @tagName(command), merged_help.stdout });
            return err;
        };
    }
}

test "metacodes runner strips the subcommand after leading --state-dir and handles --help and --help-all" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const paths = try bins(a);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state = try std.fs.path.joinZ(a, &.{ try tmpRoot(a, &tmp), "state" });

    const base_help = try pprocess.capture(&.{ paths.cli.ptr, "runner", "--help", null }, a, .{ .timeout_ms = 60_000, .inherit_env = true });
    const help_all = try pprocess.capture(&.{ paths.cli.ptr, "runner", "--help-all", null }, a, .{ .timeout_ms = 60_000, .inherit_env = true });
    const after_dir = try pprocess.capture(&.{ paths.cli.ptr, "--state-dir", state.ptr, "runner", "--help", null }, a, .{ .timeout_ms = 60_000, .inherit_env = true });
    const before_dir = try pprocess.capture(&.{ paths.cli.ptr, "runner", "--state-dir", state.ptr, "--help", null }, a, .{ .timeout_ms = 60_000, .inherit_env = true });
    for ([_]pprocess.Captured{ base_help, help_all, after_dir, before_dir }) |out| {
        try testing.expectEqual(@as(i32, 0), out.exit_code);
        try testing.expectEqualStrings(base_help.stdout, out.stdout);
        try testing.expect(std.mem.indexOf(u8, out.stdout, "unexpected positional argument") == null);
    }

    const serve = try pprocess.capture(&.{ paths.cli.ptr, "--state-dir", state.ptr, "runner", "serve", "0", null }, a, .{ .timeout_ms = 60_000, .inherit_env = true });
    try testing.expectEqual(@as(i32, 2), serve.exit_code);
    try testing.expect(std.mem.indexOf(u8, serve.stderr, "metacodes runner runs one prompt") != null);

    const no_prompt = try pprocess.capture(&.{ paths.cli.ptr, "--state-dir", state.ptr, "runner", null }, a, .{ .timeout_ms = 60_000, .inherit_env = true });
    try testing.expectEqual(@as(i32, 2), no_prompt.exit_code);
    try testing.expect(std.mem.indexOf(u8, no_prompt.stderr, "no prompt:") != null);
}

test "L2 feedback export embeds the same commit and dirty fields as --version --json" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const paths = try bins(a);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(a, &tmp);
    const state = try std.fs.path.joinZ(a, &.{ root, "state" });

    const version_out = try captureVersion(a, paths.cli, &.{ "--version", "--json" });
    try testing.expectEqual(@as(i32, 0), version_out.exit_code);
    const version_doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, version_out.stdout, .{})).object;
    const expected_commit = version_doc.get("commit").?.string;
    const expected_dirty = version_doc.get("dirty").?.bool;

    const export_out = try pprocess.capture(&.{
        paths.cli.ptr,
        "--state-dir",
        state.ptr,
        "feedback",
        "export",
        "--key",
        "0123456789abcdef0123456789abcdef",
        "--kind",
        "bug",
        "--description",
        "build identity check",
        null,
    }, a, .{ .timeout_ms = 60_000, .inherit_env = true });
    try testing.expectEqual(@as(i32, 0), export_out.exit_code);
    const export_doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, std.mem.trim(u8, export_out.stdout, " \r\n"), .{})).object;
    const bundle_path = export_doc.get("path").?.string;

    const extracted_rel = "extracted";
    try tmp.dir.createDirPath(testing.io, extracted_rel);
    const extracted = try tmp.dir.openDir(testing.io, extracted_rel, .{});
    defer extracted.close(testing.io);
    const zip_file = try std.Io.Dir.cwd().openFile(testing.io, bundle_path, .{});
    defer zip_file.close(testing.io);
    var read_buf: [8192]u8 = undefined;
    var reader = zip_file.reader(testing.io, &read_buf);
    try std.zip.extract(extracted, &reader, .{});
    const report_bytes = try extracted.readFileAlloc(testing.io, "report.json", a, .limited(1 << 20));
    const report_doc = (try std.json.parseFromSliceLeaky(std.json.Value, a, report_bytes, .{})).object;
    const client = report_doc.get("client").?.object;
    try testing.expectEqualStrings(expected_commit, client.get("commit").?.string);
    try testing.expectEqual(expected_dirty, client.get("dirty").?.bool);
}

fn captureVersion(a: std.mem.Allocator, program: [:0]const u8, extra: []const [:0]const u8) !pprocess.Captured {
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    try argv.append(a, program.ptr);
    for (extra) |arg| try argv.append(a, arg.ptr);
    try argv.append(a, null);
    return pprocess.capture(argv.items, a, .{ .timeout_ms = 60_000, .inherit_env = true });
}

fn expectVersionModes(a: std.mem.Allocator, program: [:0]const u8, prefix: []const [:0]const u8) !struct { short: []const u8, verbose: []const u8, json: []const u8 } {
    const semver = @import("metacodes-base").version.semver;
    const expected_prefix = try std.fmt.allocPrint(a, "metacodes {s}", .{semver});

    var with_arg: std.ArrayList([:0]const u8) = .empty;
    try with_arg.appendSlice(a, prefix);
    try with_arg.append(a, "--version");
    const short = try captureVersion(a, program, with_arg.items);
    try testing.expectEqual(@as(i32, 0), short.exit_code);
    try testing.expectEqual(@as(usize, 0), short.stderr.len);
    try testing.expect(std.mem.endsWith(u8, short.stdout, "\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, short.stdout, "\n"));
    try testing.expect(std.mem.startsWith(u8, short.stdout, expected_prefix));

    with_arg.clearRetainingCapacity();
    try with_arg.appendSlice(a, prefix);
    try with_arg.appendSlice(a, &.{ "--version", "--verbose" });
    const verbose = try captureVersion(a, program, with_arg.items);
    try testing.expectEqual(@as(i32, 0), verbose.exit_code);
    try testing.expectEqual(@as(usize, 0), verbose.stderr.len);
    try testing.expect(std.mem.endsWith(u8, verbose.stdout, "\n"));
    try testing.expectEqual(@as(usize, 9), std.mem.count(u8, verbose.stdout, "\n"));
    try testing.expect(std.mem.startsWith(u8, verbose.stdout, short.stdout));
    for ([_][]const u8{ "\ncommit ", "\nzig ", "\ntarget ", "\nagentcore-abi ", "\nconfig-schema ", "\nripgrep ", "\ntinykg ", "\nlayout " }) |needle| {
        try testing.expect(std.mem.indexOf(u8, verbose.stdout, needle) != null);
    }

    with_arg.clearRetainingCapacity();
    try with_arg.appendSlice(a, prefix);
    try with_arg.appendSlice(a, &.{ "--verbose", "--version" });
    const verbose_first = try captureVersion(a, program, with_arg.items);
    try testing.expectEqual(@as(i32, 0), verbose_first.exit_code);
    try testing.expectEqual(@as(usize, 0), verbose_first.stderr.len);
    try testing.expectEqualStrings(verbose.stdout, verbose_first.stdout);

    with_arg.clearRetainingCapacity();
    try with_arg.appendSlice(a, prefix);
    try with_arg.appendSlice(a, &.{ "--version", "--json" });
    const json_out = try captureVersion(a, program, with_arg.items);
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

    with_arg.clearRetainingCapacity();
    try with_arg.appendSlice(a, prefix);
    try with_arg.appendSlice(a, &.{ "--version", "--verbose", "--json" });
    const json_with_verbose = try captureVersion(a, program, with_arg.items);
    try testing.expectEqual(@as(i32, 0), json_with_verbose.exit_code);
    try testing.expectEqual(@as(usize, 0), json_with_verbose.stderr.len);
    try testing.expectEqualStrings(json_out.stdout, json_with_verbose.stdout);

    return .{ .short = short.stdout, .verbose = verbose.stdout, .json = json_out.stdout };
}

test "L2 version: metacodes, metacodes runner, and metacodes-runner print identical output in all modes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const paths = try bins(a);

    const cli = try expectVersionModes(a, paths.cli, &.{});
    const merged_runner = try expectVersionModes(a, paths.cli, &.{"runner"});
    const runner = try expectVersionModes(a, paths.runner, &.{});
    try testing.expectEqualStrings(cli.short, merged_runner.short);
    try testing.expectEqualStrings(cli.verbose, merged_runner.verbose);
    try testing.expectEqualStrings(cli.json, merged_runner.json);
    try testing.expectEqualStrings(cli.short, runner.short);
    try testing.expectEqualStrings(cli.verbose, runner.verbose);
    try testing.expectEqualStrings(cli.json, runner.json);
}

test "L2 release_layout: doctor --json follows toolchain layout order for adjacent vs PATH ripgrep" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const paths = try bins(a);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(a, &tmp);
    const exe_name = if (@import("builtin").os.tag == .windows) "metacodes.exe" else "metacodes";
    const rg_name = if (@import("builtin").os.tag == .windows) "rg.exe" else "rg";

    try tmp.dir.createDirPath(testing.io, "adj");
    try tmp.dir.createDirPath(testing.io, "pathbin");
    const adj_exe_rel = try std.fs.path.join(a, &.{ "adj", exe_name });
    const adj_rg_rel = try std.fs.path.join(a, &.{ "adj", rg_name });
    const path_rg_rel = try std.fs.path.join(a, &.{ "pathbin", rg_name });
    try std.Io.Dir.cwd().copyFile(paths.cli, tmp.dir, adj_exe_rel, testing.io, .{});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = adj_rg_rel, .data = "#!/bin/sh\nexit 0\n", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = path_rg_rel, .data = "#!/bin/sh\nexit 0\n", .flags = .{ .permissions = .executable_file } });

    const adj_exe = try std.fs.path.join(a, &.{ root, adj_exe_rel });
    const adj_rg = try std.fs.path.join(a, &.{ root, adj_rg_rel });
    const path_dir = try std.fs.path.join(a, &.{ root, "pathbin" });
    const path_rg = try std.fs.path.join(a, &.{ root, path_rg_rel });
    const state = try std.fs.path.join(a, &.{ root, "state" });

    var env_map = std.process.Environ.Map.init(a);
    defer env_map.deinit();
    try env_map.put("HOME", root);
    try env_map.put("PATH", path_dir);
    try env_map.put("TTY_SKIP_MODEL", "1");

    const ver = try std.process.run(a, testing.io, .{ .argv = &.{ adj_exe, "--version", "--json" }, .environ_map = &env_map });
    try testing.expect(ver.term == .exited and ver.term.exited == 0);
    const cli_layout = (try std.json.parseFromSliceLeaky(std.json.Value, a, ver.stdout, .{})).object.get("release_layout").?.bool;
    const expected_source = if (cli_layout) "adjacent" else "path";
    const expected_rg = if (cli_layout) adj_rg else path_rg;

    for ([_][]const []const u8{
        &.{ adj_exe, "--state-dir", state, "doctor", "--json" },
        &.{ adj_exe, "--state-dir", state, "runner", "doctor", "--json" },
    }) |argv| {
        const res = try std.process.run(a, testing.io, .{ .argv = argv, .environ_map = &env_map });
        try testing.expect(res.term == .exited and res.term.exited == 0);
        const doc = try std.json.parseFromSliceLeaky(std.json.Value, a, res.stdout, .{});
        var found: ?std.json.ObjectMap = null;
        for (doc.object.get("checks").?.array.items) |item| {
            if (std.mem.eql(u8, item.object.get("name").?.string, "ripgrep")) {
                found = item.object;
                break;
            }
        }
        const rg = found orelse return error.MissingRipgrepCheck;
        try testing.expectEqualStrings(expected_source, rg.get("source").?.string);
        try testing.expectEqualStrings(expected_rg, rg.get("resolved_path").?.string);
    }
}
