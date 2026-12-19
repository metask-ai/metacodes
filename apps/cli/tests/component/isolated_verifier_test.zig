//! L2: the isolated verifier (doc/ISOLATED_VERIFIER_DESIGN.md). After the
//! check gate's pinned check passes, the host spawns a fresh verifier on a
//! git snapshot of the workspace: its own system prompt (the frozen charter),
//! a packet that never carries the actor's transcript or handoff, and only
//! Bash/Read/Grep/Glob. A FAIL whose probe the verifier really ran turns the
//! green check into a failed verdict (enforce) and a contested outcome row;
//! PASS changes nothing; an infrastructure error is `unavailable` and falls
//! back to the pinned verdict; a probe the verifier never ran is no evidence;
//! a project agent with the verifier's name cannot replace it. The mock
//! provider plays both the actor and the verifier, in request order.

const std = @import("std");
const cli_args = @import("cli_arguments.zig");
const startup = @import("metacodes-runner").startup;
const core = @import("test_core");

const iv = core.isolated_verifier;
fn parse(arena: std.mem.Allocator, argv: []const [*:0]const u8) core.types_mod.Config {
    return cli_args.parse(argv, arena);
}

test "L2 isolated verifier flags: a pinned check is required, the model needs a verifier, the learning turn is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const resolve = startup.resolveVerifier;
    for ([_][]const [*:0]const u8{
        &.{ "metacodes", "--dump-prompt", "--verifier" },
        &.{ "metacodes", "--dump-prompt", "--verifier-observe" },
        &.{ "metacodes", "-p", "hi", "--verifier" },
        &.{ "metacodes", "--dump-prompt", "--host-check", "make check", "--verifier" },
    }) |argv| {
        var config = parse(arena, argv);
        try std.testing.expect(config.parse_error == null);
        const refusal = resolve(&config, .{}, arena) orelse return error.TestExpectedRefusal;
        try std.testing.expect(std.mem.indexOf(u8, refusal, "needs a pinned check") != null);
    }
    {
        var config = parse(arena, &.{ "metacodes", "--dump-prompt", "--host-check", "make check", "--check-gate", "--verifier", "--verifier-model", "high" });
        try std.testing.expect(resolve(&config, .{}, arena) == null);
        try std.testing.expect(config.verifier);
        try std.testing.expectEqualStrings("high", config.verifier_model.?);
        // The flag reaches the run options the hosts build.
        const options = iv.optionsFromFlags(config.verifier, config.verifier_observe, config.verifier_model).?;
        try std.testing.expectEqual(iv.Mode.enforce, options.mode);
        try std.testing.expectEqualStrings("high", options.model.?);
    }
    {
        var config = parse(arena, &.{ "metacodes", "--dump-prompt", "--verifier-model", "x" });
        const refusal = resolve(&config, .{}, arena) orelse return error.TestExpectedRefusal;
        try std.testing.expect(std.mem.indexOf(u8, refusal, "--verifier-model requires") != null);
    }
    {
        var config = parse(arena, &.{ "metacodes", "--dump-prompt", "--host-check", "make check", "--check-gate", "--verifier", "--learning-turn" });
        const refusal = resolve(&config, .{}, arena) orelse return error.TestExpectedRefusal;
        try std.testing.expect(std.mem.indexOf(u8, refusal, "--learning-turn") != null);
    }
    {
        // Print mode: METACODES_VERIFIER arms it over the end-of-run host check; a flag wins.
        var config = parse(arena, &.{ "metacodes", "-p", "hi" });
        try std.testing.expect(resolve(&config, .{ .mode = "observe", .host_check_armed = true }, arena) == null);
        try std.testing.expect(config.verifier_observe and !config.verifier);
        var flagged = parse(arena, &.{ "metacodes", "-p", "hi", "--verifier-observe" });
        try std.testing.expect(resolve(&flagged, .{ .mode = "enforce", .host_check_armed = true }, arena) == null);
        try std.testing.expect(!flagged.verifier);
        var bad = parse(arena, &.{ "metacodes", "-p", "hi" });
        const refusal = resolve(&bad, .{ .mode = "on", .host_check_armed = true }, arena) orelse return error.TestExpectedRefusal;
        try std.testing.expect(std.mem.indexOf(u8, refusal, iv.MODE_ENV) != null);
    }
}
