//! The CLI's help is data for the next command, so it must be written to
//! stdout. Keep this process-level check separate from parser tests: a
//! `--help` argument exits before the in-process test root can inspect it.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("test_core");

fn runCli(a: std.mem.Allocator, args: []const []const u8) !core.tools_common.SpawnOut {
    const raw_path = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
    const path = try a.dupeZ(u8, std.mem.span(raw_path));

    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    defer {
        for (argv.items) |item| if (item) |z| a.free(std.mem.span(z));
        argv.deinit(a);
    }
    try argv.append(a, path.ptr);
    for (args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    try argv.append(a, null);

    return core.tools_common.spawnCaptureWithStderrTimed(
        argv.items,
        a,
        null,
        10_000,
        null,
        core.tools_common.MAX_SPAWN_CAPTURE_BYTES,
        null,
    );
}

fn expectHelp(args: []const []const u8, marker: []const u8) !void {
    const a = std.testing.allocator;
    const result = try runCli(a, args);
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    try std.testing.expectEqual(@as(i32, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, marker) != null);
    try std.testing.expect(result.stderr.len == 0);
}

test "top-level help writes to stdout" {
    try expectHelp(&.{"--help"}, "metacodes — embeddable agent core and coding CLI");
    try expectHelp(&.{"-h"}, "metacodes — embeddable agent core and coding CLI");
}

test "top-level help wins over the arguments after it, and is found after others" {
    // argv[1] answered before the rest of startup: what follows it was never
    // parsed, so an unknown flag there is not an error.
    try expectHelp(&.{ "--help", "--no-such-flag" }, "metacodes — embeddable agent core and coding CLI");
    try expectHelp(&.{ "-h", "--no-such-flag" }, "metacodes — embeddable agent core and coding CLI");
    // In a later position the argument parser answers it, so an unknown flag
    // before it is still an error.
    try expectHelp(&.{ "--model", "help-test-model", "--help" }, "metacodes — embeddable agent core and coding CLI");
    const a = std.testing.allocator;
    const refused = try runCli(a, &.{ "--no-such-flag", "--help" });
    defer a.free(refused.stdout);
    defer a.free(refused.stderr);
    try std.testing.expectEqual(@as(i32, 2), refused.exit_code);
    try std.testing.expectEqual(@as(usize, 0), refused.stdout.len);
    try std.testing.expect(std.mem.indexOf(u8, refused.stderr, "unknown flag '--no-such-flag'") != null);
}

test "subcommand help writes to stdout" {
    const cases = [_]struct { command: []const u8, marker: []const u8 }{
        .{ .command = "login", .marker = "metacodes login" },
        .{ .command = "doctor", .marker = "usage: metacodes doctor" },
        .{ .command = "lean", .marker = "usage: metacodes lean" },
        .{ .command = "install", .marker = "usage: metacodes install" },
        .{ .command = "uninstall", .marker = "usage: metacodes uninstall" },
        .{ .command = "sealed", .marker = "usage: metacodes sealed" },
    };
    for (cases) |case| {
        try expectHelp(&.{ case.command, "--help" }, case.marker);
        try expectHelp(&.{ case.command, "-h" }, case.marker);
    }
}

test "top-level --help-all names no built-in terminal interface and marks the flags an interactive session refuses" {
    const a = std.testing.allocator;
    const full = try runCli(a, &.{"--help-all"});
    defer a.free(full.stdout);
    defer a.free(full.stderr);
    try std.testing.expectEqual(@as(i32, 0), full.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, full.stdout, "--zig-tui") == null);
    try std.testing.expect(std.mem.indexOf(u8, full.stdout, "METACODES_TUI") == null);
    for ([_][]const u8{ "--prompt-cache-key", "--parallel-tool-calls", "--response-format", "--plugin-dir", "--record", "--session", "--agent-teams", "--teammate-mode" }) |flag| {
        var needle_buf: [64]u8 = undefined;
        const at = std.mem.indexOf(u8, full.stdout, try std.fmt.bufPrint(&needle_buf, "  {s} ", .{flag})) orelse return error.TestUnexpectedResult;
        const line_end = std.mem.indexOfScalarPos(u8, full.stdout, at, '\n') orelse full.stdout.len;
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, full.stdout[at..line_end], "\r"), "not interactive)"));
    }
    try expectHelp(&.{"--help-all"}, "Evaluation & harness gates (headless -p):");
}

fn runCliInEmptyHome(a: std.mem.Allocator, home: []const u8, args: []const []const u8) !core.tools_common.SpawnOut {
    const raw_path = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    defer {
        for (argv.items) |item| if (item) |z| a.free(std.mem.span(z));
        argv.deinit(a);
    }
    const home_assignment = try std.fmt.allocPrint(a, "HOME={s}", .{home});
    defer a.free(home_assignment);
    for ([_][]const u8{ "/usr/bin/env", "-i", home_assignment, "TTY_SKIP_MODEL=1", "METACODES_NO_PROBE=1", "METACODES_KG_AUTOSTART=0", std.mem.span(raw_path) }) |arg|
        try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    for (args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
    try argv.append(a, null);
    return core.tools_common.spawnCaptureWithStderrTimed(argv.items, a, null, 10_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, home);
}

test "L2 subcommand help leaves an empty HOME without a state root" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const cases = [_]struct { args: []const []const u8, marker: []const u8 }{
        .{ .args = &.{ "login", "--help" }, .marker = "  metacodes login --no-browser\n" },
        .{ .args = &.{ "login", "-h" }, .marker = "  metacodes login --no-browser\n" },
        .{ .args = &.{ "login", "--provider", "openrouter", "--help" }, .marker = "  metacodes login --no-browser\n" },
        .{ .args = &.{ "mcp", "--help" }, .marker = "usage: metacodes mcp add <name>" },
        .{ .args = &.{ "mcp", "add", "--help" }, .marker = "usage: metacodes mcp add <name>" },
        .{ .args = &.{ "mcp", "list", "--no-check", "--help" }, .marker = "usage: metacodes mcp add <name>" },
        .{ .args = &.{ "providers", "--help" }, .marker = "usage: metacodes providers add <id>" },
        .{ .args = &.{ "providers", "help" }, .marker = "usage: metacodes providers add <id>" },
        .{ .args = &.{ "providers", "add", "relay", "--help" }, .marker = "usage: metacodes providers add <id>" },
        .{ .args = &.{ "terminal-setup", "--help" }, .marker = "usage: metacodes terminal-setup" },
        .{ .args = &.{ "terminal-setup", "--dry-run", "-h" }, .marker = "usage: metacodes terminal-setup" },
        .{ .args = &.{ "install", "--help" }, .marker = "usage: metacodes install" },
        .{ .args = &.{ "update", "--help" }, .marker = "usage: metacodes [--state-dir <dir>] update" },
        .{ .args = &.{ "uninstall", "--help" }, .marker = "usage: metacodes uninstall" },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const home = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
        const result = try runCliInEmptyHome(a, home, case.args);
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        errdefer std.debug.print("metacodes {s} {s}: exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ case.args[0], case.args[case.args.len - 1], result.exit_code, result.stdout, result.stderr });
        try std.testing.expectEqual(@as(i32, 0), result.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, result.stdout, case.marker) != null);
        try std.testing.expectEqual(@as(usize, 0), result.stderr.len);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, ".metacodes", .{}));
    }
}

test "top-level --help is concise, grouped, and omits internal evaluation flags" {
    const a = std.testing.allocator;
    const result = try runCli(a, &.{"--help"});
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    try std.testing.expectEqual(@as(i32, 0), result.exit_code);
    try std.testing.expectEqual(@as(usize, 0), result.stderr.len);

    const line_count = std.mem.count(u8, result.stdout, "\n");
    try std.testing.expect(line_count > 0 and line_count < 60);

    for ([_][]const u8{
        "metacodes — embeddable agent core and coding CLI",
        "Commands:",
        "Options:",
        "Headless:",
        "  login ",
        "  logout ",
        "  --help-all ",
    }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, result.stdout, needle) != null);
    }

    for ([_][]const u8{
        "--zig-tui",
        "--verification-final-gate",
        "--delivery-cadence",
        "--harnessmm",
        "claude-sonnet-4-20250514",
    }) |omitted| {
        try std.testing.expect(std.mem.indexOf(u8, result.stdout, omitted) == null);
    }
}

test "top-level --help-all prints full reference, works after valid flags, refuses earlier unknown flags, and leaves HOME untouched" {
    const a = std.testing.allocator;
    const full = try runCli(a, &.{"--help-all"});
    defer a.free(full.stdout);
    defer a.free(full.stderr);
    try std.testing.expectEqual(@as(i32, 0), full.exit_code);
    try std.testing.expectEqual(@as(usize, 0), full.stderr.len);
    for ([_][]const u8{
        "metacodes — embeddable agent core and coding CLI",
        "Commands:",
        "Options:",
        "Headless:",
        "Routing, sampling & protocol:",
        "Web & daemon server:",
        "Plugins, debugging & headless tools:",
        "Evaluation & harness gates (headless -p):",
        "--web-bind ",
        "--verification-final-gate",
        "--delivery-cadence",
        "--harnessmm",
    }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, full.stdout, needle) != null);
    }

    const after_valid = try runCli(a, &.{ "--model", "x", "--help-all" });
    defer a.free(after_valid.stdout);
    defer a.free(after_valid.stderr);
    try std.testing.expectEqual(@as(i32, 0), after_valid.exit_code);
    try std.testing.expectEqual(@as(usize, 0), after_valid.stderr.len);
    try std.testing.expectEqualStrings(full.stdout, after_valid.stdout);

    const first_wins = try runCli(a, &.{ "--help-all", "--no-such-flag" });
    defer a.free(first_wins.stdout);
    defer a.free(first_wins.stderr);
    try std.testing.expectEqual(@as(i32, 0), first_wins.exit_code);
    try std.testing.expectEqual(@as(usize, 0), first_wins.stderr.len);
    try std.testing.expectEqualStrings(full.stdout, first_wins.stdout);

    const refused = try runCli(a, &.{ "--no-such-flag", "--help-all" });
    defer a.free(refused.stdout);
    defer a.free(refused.stderr);
    try std.testing.expectEqual(@as(i32, 2), refused.exit_code);
    try std.testing.expectEqual(@as(usize, 0), refused.stdout.len);
    try std.testing.expect(std.mem.indexOf(u8, refused.stderr, "unknown flag '--no-such-flag'") != null);

    if (builtin.os.tag != .windows) {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const home = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
        for ([_][]const []const u8{
            &.{"--help-all"},
            &.{ "--model", "x", "--help-all" },
        }) |args| {
            const clean = try runCliInEmptyHome(a, home, args);
            defer a.free(clean.stdout);
            defer a.free(clean.stderr);
            try std.testing.expectEqual(@as(i32, 0), clean.exit_code);
            try std.testing.expectEqual(@as(usize, 0), clean.stderr.len);
            try std.testing.expectEqualStrings(full.stdout, clean.stdout);
            try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, ".metacodes", .{}));
        }
    }
}
