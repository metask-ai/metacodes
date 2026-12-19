//! L2: the end-of-run learning turn (doc/LEARNING_TURN_DESIGN.md §2.1, step 5)
//! and the CLI wiring of both forms (step 6). After the headless host check,
//! one bounded no-tools provider request turns the verdict into lessons the
//! host writes through `KgClient.remember` under the bound header; observe
//! mode, a tainted verdict and broken caps spend nothing or store nothing.
//! The flags and METACODES_LEARNING_TURN change the real run options; a
//! learning turn with no verdict source is refused. Real TinyKG where a lesson
//! is written; a mock provider for the request.

const std = @import("std");
const cli_args = @import("cli_arguments.zig");
const startup = @import("metacodes-runner").startup;
const core = @import("test_core");
const learning = core.learning_turn;
fn parse(arena: std.mem.Allocator, argv: []const [*:0]const u8) core.types_mod.Config {
    return cli_args.parse(argv, arena);
}

test "L2 learning-turn flags: no verdict source is refused, like --check-gate without --host-check" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const resolve = startup.resolveLearningTurn;
    // Alone, in either mode, --dump-prompt or print mode: refused.
    for ([_][]const [*:0]const u8{
        &.{ "metacodes", "--dump-prompt", "--learning-turn" },
        &.{ "metacodes", "--dump-prompt", "--learning-turn-observe" },
        &.{ "metacodes", "-p", "hi", "--learning-turn" },
        // --host-check without the gate gives the in-run turn no verdict.
        &.{ "metacodes", "--dump-prompt", "--host-check", "make check", "--learning-turn" },
    }) |argv| {
        var config = parse(arena, argv);
        try std.testing.expect(config.parse_error == null);
        const refusal = resolve(&config, .{}, arena) orelse return error.TestExpectedRefusal;
        try std.testing.expect(std.mem.indexOf(u8, refusal, "needs a verdict source") != null);
    }
    // The env source counts only in print mode.
    {
        var config = parse(arena, &.{ "metacodes", "--dump-prompt", "--learning-turn" });
        try std.testing.expect(resolve(&config, .{ .host_check_armed = true }, arena) != null);
    }
    // The check gate is a source anywhere; the env host check in print mode.
    {
        var config = parse(arena, &.{ "metacodes", "--dump-prompt", "--host-check", "make check", "--check-gate-observe", "--learning-turn" });
        try std.testing.expect(resolve(&config, .{}, arena) == null);
        try std.testing.expect(config.learning_turn);
    }
    {
        var config = parse(arena, &.{ "metacodes", "-p", "hi", "--learning-turn-observe" });
        try std.testing.expect(resolve(&config, .{ .host_check_armed = true }, arena) == null);
        try std.testing.expect(config.learning_turn_observe and !config.learning_turn);
    }
    // Nothing asked for: nothing refused, whatever the environment holds.
    {
        var config = parse(arena, &.{"metacodes"});
        try std.testing.expect(resolve(&config, .{ .mode = "enforce" }, arena) == null);
        try std.testing.expect(!config.learning_turn and !config.learning_turn_observe);
    }
}

test "L2 learning-turn flags: METACODES_LEARNING_TURN arms print mode only; a flag wins; a bad value is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const resolve = startup.resolveLearningTurn;
    {
        var config = parse(arena, &.{ "metacodes", "-p", "hi" });
        try std.testing.expect(resolve(&config, .{ .mode = "enforce", .host_check_armed = true }, arena) == null);
        try std.testing.expect(config.learning_turn);
    }
    {
        var config = parse(arena, &.{ "metacodes", "-p", "hi" });
        try std.testing.expect(resolve(&config, .{ .mode = "observe", .host_check_armed = true }, arena) == null);
        try std.testing.expect(config.learning_turn_observe and !config.learning_turn);
    }
    {
        // A flag wins over the environment.
        var config = parse(arena, &.{ "metacodes", "-p", "hi", "--learning-turn-observe" });
        try std.testing.expect(resolve(&config, .{ .mode = "enforce", .host_check_armed = true }, arena) == null);
        try std.testing.expect(!config.learning_turn);
    }
    {
        // Print mode with the variable but no verdict source: refused.
        var config = parse(arena, &.{ "metacodes", "-p", "hi" });
        try std.testing.expect(resolve(&config, .{ .mode = "enforce" }, arena) != null);
    }
    {
        var config = parse(arena, &.{ "metacodes", "-p", "hi" });
        const refusal = resolve(&config, .{ .mode = "on" }, arena) orelse return error.TestExpectedRefusal;
        try std.testing.expect(std.mem.indexOf(u8, refusal, learning.MODE_ENV) != null);
    }
}
