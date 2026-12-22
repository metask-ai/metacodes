//! Unknown CLI arguments and out-of-vocabulary flag VALUES must be rejected,
//! never silently ignored or silently defaulted.
//!
//! Harness review 2026-08-17 finding #1 (and re-review #3): the arg loop had
//! no terminal else, so `metacodes --definitely-not-a-real-flag --help`
//! exited 0, and value flags swallowed bad values (`--permission BOGUS`
//! silently landed in .default) — either way a paid evaluation arm degrades
//! to control while the launch contract records configured:true. The flag
//! surface is an external contract; skew must fail closed (声明=接线=测试).

const std = @import("std");
const cli_args = @import("cli_arguments.zig");
const core = @import("test_core");

fn parseErr(config: anytype, needle: []const u8) !void {
    try std.testing.expect(config.parse_error != null);
    try std.testing.expect(std.mem.indexOf(u8, config.parse_error.?, needle) != null);
}

fn freeErr(a: std.mem.Allocator, config: anytype) void {
    if (config.parse_error) |e| a.free(e);
}

test "unknown --flag is rejected with a message naming it" {
    const a = std.testing.allocator;
    const argv = [_][*:0]const u8{ "metacodes", "--definitely-not-a-real-flag" };
    const config = cli_args.parse(&argv, a);
    defer freeErr(a, config);
    try parseErr(config, "unknown flag '--definitely-not-a-real-flag'");
}

test "--max-tokens 0 is rejected with the values it takes" {
    const a = std.testing.allocator;
    for ([_][*:0]const u8{ "0", "000" }) |zero| {
        const argv = [_][*:0]const u8{ "metacodes", "--max-tokens", zero };
        const config = cli_args.parse(&argv, a);
        defer freeErr(a, config);
        try parseErr(config, "for --max-tokens: use 1 or more, or leave the flag out");
    }
    const argv = [_][*:0]const u8{ "metacodes", "--max-tokens", "1" };
    const config = cli_args.parse(&argv, a);
    defer freeErr(a, config);
    try std.testing.expect(config.parse_error == null);
    try std.testing.expectEqual(@as(?u32, 1), config.max_tokens);
}

test "unknown positional word is rejected too" {
    const a = std.testing.allocator;
    const argv = [_][*:0]const u8{ "metacodes", "strayword" };
    const config = cli_args.parse(&argv, a);
    defer freeErr(a, config);
    try parseErr(config, "unexpected positional argument 'strayword'");
}

test "parse stops at the first unknown argument" {
    const a = std.testing.allocator;
    // --verbose comes AFTER the bad flag: parsing must have stopped, so it
    // stays false and the recorded offender is the first unknown arg.
    const argv = [_][*:0]const u8{ "metacodes", "--bogus", "--verbose" };
    const config = cli_args.parse(&argv, a);
    defer freeErr(a, config);
    try parseErr(config, "'--bogus'");
    try std.testing.expect(!config.verbose);
}

test "--version parses cleanly and requests the version exit path" {
    const a = std.testing.allocator;
    const argv = [_][*:0]const u8{ "metacodes", "--version" };
    const config = cli_args.parse(&argv, a);
    defer freeErr(a, config);
    try std.testing.expect(config.parse_error == null);
    try std.testing.expect(config.show_version);
    try std.testing.expect(!config.verbose);
    try std.testing.expect(!config.json_output);
}

test "--version combines cleanly with --verbose and --json in either order" {
    const a = std.testing.allocator;
    const verbose_after = [_][*:0]const u8{ "metacodes", "--version", "--verbose" };
    const c1 = cli_args.parse(&verbose_after, a);
    defer freeErr(a, c1);
    try std.testing.expect(c1.parse_error == null);
    try std.testing.expect(c1.show_version);
    try std.testing.expect(c1.verbose);
    try std.testing.expect(!c1.json_output);

    const verbose_before = [_][*:0]const u8{ "metacodes", "--verbose", "--version" };
    const c2 = cli_args.parse(&verbose_before, a);
    defer freeErr(a, c2);
    try std.testing.expect(c2.parse_error == null);
    try std.testing.expect(c2.show_version);
    try std.testing.expect(c2.verbose);
    try std.testing.expect(!c2.json_output);

    const json_after = [_][*:0]const u8{ "metacodes", "--version", "--json" };
    const c3 = cli_args.parse(&json_after, a);
    defer freeErr(a, c3);
    try std.testing.expect(c3.parse_error == null);
    try std.testing.expect(c3.show_version);
    try std.testing.expect(c3.json_output);

    const both = [_][*:0]const u8{ "metacodes", "--verbose", "--version", "--json" };
    const c4 = cli_args.parse(&both, a);
    defer freeErr(a, c4);
    try std.testing.expect(c4.parse_error == null);
    try std.testing.expect(c4.show_version);
    try std.testing.expect(c4.verbose);
    try std.testing.expect(c4.json_output);
}

test "every known evaluation treatment flag still parses cleanly" {
    const a = std.testing.allocator;
    // The exact boolean flag set the WorkBuddy overlay passes
    // (metacodes_agent.py). A Zig-side rename fails here, not in a paid run.
    const argv = [_][*:0]const u8{
        "metacodes",
        "-p",
        "hi",
        "--verification-checkpoint",
        "--verification-final-gate",
        "--verification-final-observe",
        "--requirement-ledger",
        "--requirement-ledger-observe",
        "--no-theme",
    };
    const config = cli_args.parse(&argv, a);
    defer freeErr(a, config);
    defer if (config.prompt) |p| a.free(p);
    try std.testing.expect(config.parse_error == null);
    try std.testing.expect(config.verification_final_gate);
    try std.testing.expect(config.requirement_ledger);
}

test "every overlay VALUE flag parses with a legitimate value" {
    const a = std.testing.allocator;
    // The value flags metacodes_agent.py emits: --model, --model-display-name,
    // --permission, --disallowed-tools, --max-tokens, --reasoning-effort. Pins
    // vocabulary AND that the strict value parsing accepts the exact values the
    // overlay sends. (`-`, the stdin prompt, is read during parsing; the
    // adapter's L2 runs it against the installed binary instead.)
    const argv = [_][*:0]const u8{
        "metacodes",
        "-p",
        "hi",
        "--model",
        "glm-5.2",
        "--model-display-name",
        "glm-5.2",
        "--permission",
        "bypassPermissions",
        "--disallowed-tools",
        "WebFetch,WebSearch",
        "--max-tokens",
        "32768",
        "--reasoning-effort",
        "high",
    };
    const config = cli_args.parse(&argv, a);
    try std.testing.expect(config.parse_error == null);
    try std.testing.expectEqual(@as(?u32, 32768), config.max_tokens);
    try std.testing.expectEqual(@as(?core.types_mod.ReasoningEffort, .high), config.reasoning_effort);
    try std.testing.expectEqual(core.types_mod.PermissionMode.bypass_permissions, config.permission_mode);
    a.free(config.prompt.?);
    a.free(config.model);
    a.free(config.model_display_name.?);
    a.free(config.disallowed_tools.?);
}

test "out-of-vocabulary flag values fail closed" {
    const a = std.testing.allocator;
    const cases = [_]struct { argv: [3][*:0]const u8, needle: []const u8 }{
        .{ .argv = .{ "metacodes", "--permission", "TOTALLY-BOGUS" }, .needle = "invalid permission mode 'TOTALLY-BOGUS'" },
        .{ .argv = .{ "metacodes", "--max-tokens", "notanumber" }, .needle = "invalid value 'notanumber' for --max-tokens" },
        .{ .argv = .{ "metacodes", "--reasoning-effort", "bogus" }, .needle = "invalid value 'bogus'" },
        .{ .argv = .{ "metacodes", "--teammate-mode", "bogus" }, .needle = "invalid value 'bogus' for --teammate-mode" },
        .{ .argv = .{ "metacodes", "--temperature", "warm" }, .needle = "invalid value 'warm' for --temperature" },
        .{ .argv = .{ "metacodes", "serve", "70000" }, .needle = "invalid port '70000'" },
    };
    for (cases) |case| {
        const config = cli_args.parse(&case.argv, a);
        defer freeErr(a, config);
        try parseErr(config, case.needle);
    }
}

test "missing value for a value-required flag fails closed" {
    const a = std.testing.allocator;
    const argv = [_][*:0]const u8{ "metacodes", "--max-tokens" };
    const config = cli_args.parse(&argv, a);
    defer freeErr(a, config);
    try parseErr(config, "missing value for --max-tokens");
}

fn expectMissingValue(flags: []const [*:0]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (flags) |flag| {
        const leading = [_][]const [*:0]const u8{
            &.{ "metacodes", flag },
            &.{ "metacodes", "--verbose", flag },
        };
        for (leading) |argv| {
            const config = cli_args.parse(argv, a);
            const expected = try std.fmt.allocPrint(a, "missing value for {s}", .{std.mem.span(flag)});
            std.testing.expectEqualStrings(expected, config.parse_error orelse "") catch |err| {
                std.debug.print("argv ends with {s}\n", .{std.mem.span(flag)});
                return err;
            };
        }
    }
}

test "route flags without a value fail closed instead of starting without them" {
    try expectMissingValue(&.{ "--model", "--base-url", "--api-key" });
}

test "permission rule flags without a value fail closed instead of starting without them" {
    try expectMissingValue(&.{
        "--settings",
        "--allowedTools",
        "--allowed-tools",
        "--disallowedTools",
        "--disallowed-tools",
    });
}

test "--add-dir without a value fails closed instead of starting without it" {
    try expectMissingValue(&.{"--add-dir"});
}

test "teammate-mode accepts its documented vocabulary" {
    const a = std.testing.allocator;
    const process_argv = [_][*:0]const u8{ "metacodes", "--dump-prompt", "--teammate-mode", "process" };
    var config = cli_args.parse(&process_argv, a);
    try std.testing.expect(config.parse_error == null);
    try std.testing.expect(config.teammate_out_of_process);
    // "thread" is the in-process name documented in --help.
    const thread_argv = [_][*:0]const u8{ "metacodes", "--dump-prompt", "--teammate-mode", "thread" };
    config = cli_args.parse(&thread_argv, a);
    try std.testing.expect(config.parse_error == null);
    try std.testing.expect(!config.teammate_out_of_process);
}

test "in-range optional serve port still parses" {
    const a = std.testing.allocator;
    const argv = [_][*:0]const u8{ "metacodes", "serve", "8080" };
    const config = cli_args.parse(&argv, a);
    try std.testing.expect(config.parse_error == null);
    try std.testing.expectEqual(@as(?u16, 8080), config.serve_port);
}

test "argv0 alone yields a clean default config" {
    const a = std.testing.allocator;
    const argv = [_][*:0]const u8{"metacodes"};
    const config = cli_args.parse(&argv, a);
    try std.testing.expect(config.parse_error == null);
}

test "--image collects repeatable paths with -p (issue #10 flag wiring)" {
    // arena:appendNulList 累加时丢弃旧串不回收(parse 是进程一次性路径),
    // 逐项 free 抓不全,用 arena 整体回收。
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = [_][*:0]const u8{ "metacodes", "--image", "a.png", "--image", "b.jpg", "-p", "hi" };
    const config = cli_args.parse(&argv, a);
    try std.testing.expect(config.parse_error == null);
    // \x00 分隔累加(appendNulList 约定),顺序保持。
    try std.testing.expectEqualStrings("a.png\x00b.jpg", config.images.?);
    try std.testing.expectEqualStrings("hi", config.prompt.?);
}

test "--image without a value is rejected" {
    const a = std.testing.allocator;
    const argv = [_][*:0]const u8{ "metacodes", "--image" };
    const config = cli_args.parse(&argv, a);
    defer freeErr(a, config);
    try parseErr(config, "missing value for --image");
}

test "--image without -p/--print fails closed (no silent drop into TUI/serve)" {
    const a = std.testing.allocator;
    const argv = [_][*:0]const u8{ "metacodes", "--image", "a.png" };
    const config = cli_args.parse(&argv, a);
    defer freeErr(a, config);
    defer if (config.images) |imgs| a.free(imgs);
    try parseErr(config, "--image requires -p/--print");
}

fn runCliProcess(a: std.mem.Allocator, args: []const []const u8) !core.tools_common.SpawnOut {
    const raw_path = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    defer {
        for (argv.items) |item| if (item) |z| a.free(std.mem.span(z));
        argv.deinit(a);
    }
    try argv.append(a, (try a.dupeZ(u8, std.mem.span(raw_path))).ptr);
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

test "L2 pruned flags, non-headless flags, and bad values exit 2 cleanly without falling back to TUI" {
    const a = std.testing.allocator;
    const cases = [_]struct { args: []const []const u8, needle: []const u8 }{
        .{ .args = &.{"--no-lsp"}, .needle = "--no-lsp requires -p/--print (headless mode)" },
        .{ .args = &.{"--json"}, .needle = "--json requires -p/--print" },
        .{ .args = &.{"--teammate"}, .needle = "unknown flag '--teammate'" },
        .{ .args = &.{ "update", "--pull" }, .needle = "unknown update argument '--pull'" },
        .{ .args = &.{"bench"}, .needle = "unexpected positional argument 'bench'" },
        .{ .args = &.{ "--parallel-tool-calls", "maybe" }, .needle = "invalid value 'maybe' for --parallel-tool-calls" },
        .{ .args = &.{"-p"}, .needle = "missing value for -p" },
        .{ .args = &.{ "serve", "--check-gate" }, .needle = "--check-gate is not supported in serve mode" },
        .{ .args = &.{ "--web", "0" }, .needle = "--web was removed; use `metacodes serve [port]`, which serves the same HTTP routes" },
    };
    for (cases) |c| {
        const result = try runCliProcess(a, c.args);
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        errdefer std.debug.print("args={s} exit={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ c.args[0], result.exit_code, result.stdout, result.stderr });
        try std.testing.expectEqual(@as(i32, 2), result.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, c.needle) != null);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "using the built-in interface") == null);
    }
}

test "L2 --version flag probes accept bench feature flags and reject unknown or invalid flags" {
    const a = std.testing.allocator;
    const valid_flags = [_][]const u8{
        "--verification-final-gate",
        "--requirement-ledger",
        "--test-integrity",
        "--delivery-cadence",
        "--stall-gate",
        "--preview=execute_code",
        "--preview=comment_guard",
        "--harnessmm",
        "--preview=teamwork",
        "--learning-turn",
        "--verifier",
        "--check-gate",
    };
    for (valid_flags) |flag| {
        const result = try runCliProcess(a, &.{ flag, "--version" });
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        errdefer std.debug.print("flag={s} exit={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ flag, result.exit_code, result.stdout, result.stderr });
        try std.testing.expectEqual(@as(i32, 0), result.exit_code);
        try std.testing.expectEqual(@as(usize, 0), result.stderr.len);
        try std.testing.expect(std.mem.startsWith(u8, result.stdout, "metacodes "));
    }

    const bad_cases = [_][]const []const u8{
        &.{ "--not-a-real-bench-feature", "--version" },
        &.{ "--version", "--not-a-real-bench-feature" },
        &.{ "--preview=not_a_real_bench_feature", "--version" },
        &.{ "--version", "--max-tokens" },
        &.{ "--max-tokens", "bogus", "--version" },
    };
    for (bad_cases) |args| {
        const result = try runCliProcess(a, args);
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        errdefer std.debug.print("arg0={s} exit={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ args[0], result.exit_code, result.stdout, result.stderr });
        try std.testing.expectEqual(@as(i32, 2), result.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "using the built-in interface") == null);
    }
}
