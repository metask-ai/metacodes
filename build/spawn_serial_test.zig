const builtin = @import("builtin");
const std = @import("std");
const spawn_serial = @import("spawn_serial.zig");
const fixture = @import("spawn_serial_fixture");

const pairs = 8;
const rounds = if (builtin.os.tag.isDarwin()) 200 else 10;
const answer_limit_ms = 30_000;

const Held = struct {
    child: std.process.Child = undefined,
    state: std.atomic.Value(State) = .init(.spawning),

    const State = enum(u8) { spawning, running, failed };
};

const Round = struct {
    io: std.Io,
    released: std.atomic.Value(bool) = .init(false),
    answered: std.atomic.Value(u32) = .init(0),
    held: [pairs]Held = @splat(.{}),

    fn spawnChild(round: *Round) !std.process.Child {
        while (!round.released.load(.acquire)) std.atomic.spinLoopHint();
        return std.process.spawn(round.io, .{
            .argv = &.{fixture.child},
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
    }

    fn holdOpen(round: *Round, held: *Held) void {
        held.child = round.spawnChild() catch return held.state.store(.failed, .release);
        held.state.store(.running, .release);
    }

    fn runToEnd(round: *Round) void {
        var child = round.spawnChild() catch return;
        child.stdin.?.close(round.io);
        child.stdin = null;
        const ended = outputEnds(round.io, child.stdout.?) and outputEnds(round.io, child.stderr.?);
        _ = child.wait(round.io) catch return;
        if (ended) _ = round.answered.fetchAdd(1, .release);
    }

    fn outputEnds(io: std.Io, output: std.Io.File) bool {
        var buffer: [64]u8 = undefined;
        var reader = output.reader(io, &buffer);
        _ = reader.interface.discardRemaining() catch return false;
        return true;
    }

    fn heldIn(round: *Round, state: Held.State) u32 {
        var count: u32 = 0;
        for (&round.held) |*held| count += @intFromBool(held.state.load(.acquire) == state);
        return count;
    }

    fn settled(round: *Round) bool {
        return round.answered.load(.acquire) == pairs and round.heldIn(.running) == pairs;
    }

    fn stopHeld(round: *Round) void {
        while (true) {
            for (&round.held) |*held| if (held.state.load(.acquire) == .running) held.child.kill(round.io);
            if (round.heldIn(.spawning) == 0) return;
            std.Io.sleep(round.io, .fromMilliseconds(1), .awake) catch {};
        }
    }
};

fn everyFinishedChildAnswers(io: std.Io) !bool {
    var round: Round = .{ .io = io };
    var threads: [2 * pairs]?std.Thread = @splat(null);
    defer {
        round.released.store(true, .release);
        for (threads[0..pairs], &round.held) |thread, *held| if (thread == null) held.state.store(.failed, .release);
        round.stopHeld();
        for (threads) |started| if (started) |thread| thread.join();
    }
    for (threads[0..pairs], threads[pairs..], &round.held) |*holder, *finisher, *held| {
        holder.* = try std.Thread.spawn(.{}, Round.holdOpen, .{ &round, held });
        finisher.* = try std.Thread.spawn(.{}, Round.runToEnd, .{&round});
    }
    round.released.store(true, .release);
    var waited_ms: u32 = 0;
    while (!round.settled() and round.heldIn(.failed) == 0 and waited_ms < answer_limit_ms) : (waited_ms += 1) {
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    return round.settled();
}

test "serialized returns the same wrapper for an io it already wrapped" {
    const io = spawn_serial.serialized(std.testing.io);
    try std.testing.expect(spawn_serial.isSerialized(io));
    try std.testing.expect(!spawn_serial.isSerialized(std.testing.io));
    try std.testing.expectEqual(io.vtable, spawn_serial.serialized(io).vtable);
    try std.testing.expectEqual(std.testing.io.userdata, io.userdata);
}

test "a finished child's output ends while children spawned beside it still run" {
    const io = spawn_serial.serialized(std.testing.io);
    for (0..rounds) |_| try std.testing.expect(try everyFinishedChildAnswers(io));
}
