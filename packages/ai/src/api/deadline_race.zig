const std = @import("std");
const util_time = @import("metacodes-base").util.time;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;

pub const Error = error{
    TimedOut,
    Unavailable,
};

pub const AbortableError = error{
    TimedOut,
    Aborted,
    Unavailable,
};

const ABORT_POLL_MS: i64 = 20;

const WaitOutcome = enum { aborted, timed_out };

pub const CancelCheck = struct {
    ctx: *const anyopaque,
    isCanceledFn: *const fn (ctx: *const anyopaque) bool,

    pub fn isCanceled(self: CancelCheck) bool {
        return self.isCanceledFn(self.ctx);
    }
};

fn abortSignalIsCanceled(ctx: *const anyopaque) bool {
    const signal: *const AbortSignal = @ptrCast(@alignCast(ctx));
    return signal.isAborted();
}

pub fn Answer(comptime task: anytype) type {
    return @typeInfo(@TypeOf(task)).@"fn".return_type.?;
}

pub fn Args(comptime task: anytype) type {
    return std.meta.ArgsTuple(@TypeOf(task));
}

pub fn run(
    io: std.Io,
    limit_ms: u32,
    comptime task: anytype,
    args: Args(task),
    comptime discard: fn (Args(task), Answer(task)) void,
) Error!Answer(task) {
    const Race = union(enum) {
        answer: Answer(task),
        deadline: std.Io.Cancelable!void,
    };
    const Drain = struct {
        fn all(race: *std.Io.Select(Race), task_args: Args(task)) void {
            while (race.cancel()) |late| switch (late) {
                .answer => |answer| discard(task_args, answer),
                .deadline => {},
            };
        }
    };
    var results: [2]Race = undefined;
    var race = std.Io.Select(Race).init(io, &results);
    race.concurrent(.answer, task, args) catch return error.Unavailable;
    race.concurrent(.deadline, sleep, .{ io, limit_ms }) catch {
        Drain.all(&race, args);
        return error.Unavailable;
    };
    const first = race.await() catch {
        Drain.all(&race, args);
        return error.Unavailable;
    };
    switch (first) {
        .answer => |answer| {
            race.cancelDiscard();
            return answer;
        },
        .deadline => {
            Drain.all(&race, args);
            return error.TimedOut;
        },
    }
}

pub fn runAbortable(
    io: std.Io,
    limit_ms: u32,
    abort: ?*const AbortSignal,
    comptime task: anytype,
    args: Args(task),
    comptime discard: fn (Args(task), Answer(task)) void,
) AbortableError!Answer(task) {
    const cancel: ?CancelCheck = if (abort) |signal| .{
        .ctx = @ptrCast(signal),
        .isCanceledFn = abortSignalIsCanceled,
    } else null;
    return runCancelable(io, limit_ms, cancel, task, args, discard);
}

pub fn runCancelable(
    io: std.Io,
    limit_ms: u32,
    cancel: ?CancelCheck,
    comptime task: anytype,
    args: Args(task),
    comptime discard: fn (Args(task), Answer(task)) void,
) AbortableError!Answer(task) {
    const check = cancel orelse return run(io, limit_ms, task, args, discard);
    if (check.isCanceled()) return error.Aborted;

    const Race = union(enum) {
        answer: Answer(task),
        stopped: std.Io.Cancelable!WaitOutcome,
    };
    const Drain = struct {
        fn all(race: *std.Io.Select(Race), task_args: Args(task)) void {
            while (race.cancel()) |late| switch (late) {
                .answer => |answer| discard(task_args, answer),
                .stopped => {},
            };
        }
    };
    var results: [2]Race = undefined;
    var race = std.Io.Select(Race).init(io, &results);
    race.concurrent(.answer, task, args) catch return error.Unavailable;
    race.concurrent(.stopped, waitDeadlineOrCancel, .{ io, limit_ms, check }) catch {
        Drain.all(&race, args);
        if (check.isCanceled()) return error.Aborted;
        return error.Unavailable;
    };
    const first = race.await() catch {
        Drain.all(&race, args);
        if (check.isCanceled()) return error.Aborted;
        return error.Unavailable;
    };
    switch (first) {
        .answer => |answer| {
            race.cancelDiscard();
            return answer;
        },
        .stopped => |stopped_res| {
            Drain.all(&race, args);
            if (check.isCanceled()) return error.Aborted;
            const outcome = stopped_res catch return error.Unavailable;
            return switch (outcome) {
                .aborted => error.Aborted,
                .timed_out => error.TimedOut,
            };
        },
    }
}

pub fn runCancelablePreferSuccess(
    io: std.Io,
    limit_ms: u32,
    cancel: ?CancelCheck,
    comptime task: anytype,
    args: Args(task),
    comptime discard: fn (Args(task), Answer(task)) void,
) AbortableError!Answer(task) {
    const check = cancel orelse return run(io, limit_ms, task, args, discard);
    if (check.isCanceled()) return error.Aborted;

    const Race = union(enum) {
        answer: Answer(task),
        stopped: std.Io.Cancelable!WaitOutcome,
    };
    const Drain = struct {
        fn allPreferSuccess(race: *std.Io.Select(Race), task_args: Args(task)) ?Answer(task) {
            var rescued: ?Answer(task) = null;
            while (race.cancel()) |late| switch (late) {
                .answer => |answer| {
                    if (isUsableSuccess(Answer(task), answer) and rescued == null) {
                        rescued = answer;
                    } else {
                        discard(task_args, answer);
                    }
                },
                .stopped => {},
            };
            return rescued;
        }
    };
    var results: [2]Race = undefined;
    var race = std.Io.Select(Race).init(io, &results);
    race.concurrent(.answer, task, args) catch return error.Unavailable;
    race.concurrent(.stopped, waitDeadlineOrCancel, .{ io, limit_ms, check }) catch {
        if (Drain.allPreferSuccess(&race, args)) |rescued| return rescued;
        if (check.isCanceled()) return error.Aborted;
        return error.Unavailable;
    };
    const first = race.await() catch {
        if (Drain.allPreferSuccess(&race, args)) |rescued| return rescued;
        if (check.isCanceled()) return error.Aborted;
        return error.Unavailable;
    };
    switch (first) {
        .answer => |answer| {
            race.cancelDiscard();
            return answer;
        },
        .stopped => |stopped_res| {
            if (Drain.allPreferSuccess(&race, args)) |rescued| return rescued;
            if (check.isCanceled()) return error.Aborted;
            const outcome = stopped_res catch return error.Unavailable;
            return switch (outcome) {
                .aborted => error.Aborted,
                .timed_out => error.TimedOut,
            };
        },
    }
}

fn isUsableSuccess(comptime T: type, value: T) bool {
    return switch (@typeInfo(T)) {
        .error_union => if (value) |_| true else |_| false,
        else => true,
    };
}

fn sleep(io: std.Io, limit_ms: u32) std.Io.Cancelable!void {
    return util_time.sleepAtLeast(io, .{ .raw = .fromMilliseconds(@as(i64, limit_ms)), .clock = .awake });
}

fn waitDeadlineOrCancel(io: std.Io, limit_ms: u32, check: CancelCheck) std.Io.Cancelable!WaitOutcome {
    if (check.isCanceled()) return .aborted;
    const deadline_ns = util_time.awakeNowNs() + @as(i128, limit_ms) * std.time.ns_per_ms;
    while (!check.isCanceled()) {
        const remaining_ns = deadline_ns - util_time.awakeNowNs();
        if (remaining_ns <= 0) return .timed_out;
        const remaining_ms: i64 = @intCast(@min(
            @as(i128, ABORT_POLL_MS),
            @divTrunc(remaining_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms),
        ));
        try util_time.sleepAtLeast(io, .{ .raw = .fromMilliseconds(remaining_ms), .clock = .awake });
    }
    return .aborted;
}

const testing = std.testing;

const Probe = struct {
    fn quick(value: u32) error{Failed}!u32 {
        return value;
    }

    fn stuck(io: std.Io) error{Canceled}!u32 {
        while (true) try std.Io.Timeout.sleep(.{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }, io);
    }

    fn ignoreQuick(_: Args(quick), _: Answer(quick)) void {}
    fn ignoreStuck(_: Args(stuck), _: Answer(stuck)) void {}
};

test "deadline race: an answer before the deadline comes back as it is" {
    try testing.expectEqual(@as(u32, 7), try (try run(testing.io, 5_000, Probe.quick, .{7}, Probe.ignoreQuick)));
}

test "deadline race: an exchange that never answers ends at the deadline" {
    const started = util_time.nowMs();
    try testing.expectError(error.TimedOut, run(testing.io, 100, Probe.stuck, .{testing.io}, Probe.ignoreStuck));
    const waited = util_time.nowMs() - started;
    try testing.expect(waited >= 90);
    try testing.expect(waited < 5_000);
}

test "deadline race: pre-aborted signal returns Aborted immediately" {
    var signal = AbortSignal.init();
    signal.abort(.user_interrupt);
    try testing.expectError(error.Aborted, runAbortable(testing.io, 30_000, &signal, Probe.quick, .{7}, Probe.ignoreQuick));
}

test "deadline race: abort interrupts a stuck task promptly before the deadline" {
    var signal = AbortSignal.init();
    const Aborter = struct {
        signal: *AbortSignal,
        sent_ms: std.atomic.Value(i64) = .init(0),

        fn run(self: *@This()) void {
            util_time.sleepMs(60);
            self.sent_ms.store(util_time.nowMs(), .release);
            self.signal.abort(.user_interrupt);
        }
    };
    var aborter = Aborter{ .signal = &signal };
    const thread = try std.Thread.spawn(.{}, Aborter.run, .{&aborter});
    defer thread.join();

    try testing.expectError(error.Aborted, runAbortable(testing.io, 30_000, &signal, Probe.stuck, .{testing.io}, Probe.ignoreStuck));
    const elapsed = util_time.nowMs() - aborter.sent_ms.load(.acquire);
    try testing.expect(elapsed < 500);
}

test "deadline race: runCancelablePreferSuccess rescues a late successful answer when stop wins select" {
    const LateSuccess = struct {
        fn produce() error{Failed}!u32 {
            @import("platform").sync.sleepMs(60);
            return 42;
        }
        fn discard(_: Args(produce), _: Answer(produce)) void {}
    };
    const Flag = struct {
        canceled: std.atomic.Value(bool) = .init(false),
        fn check(self: *const @This()) CancelCheck {
            return .{ .ctx = @ptrCast(self), .isCanceledFn = isCanceled };
        }
        fn isCanceled(ctx: *const anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.canceled.load(.acquire);
        }
    };
    var flag: Flag = .{};
    const res = try runCancelablePreferSuccess(testing.io, 10, flag.check(), LateSuccess.produce, .{}, LateSuccess.discard);
    try testing.expectEqual(@as(u32, 42), try res);

    var aborter_flag: Flag = .{};
    const Aborter = struct {
        flag: *Flag,
        fn fire(self: *@This()) void {
            util_time.sleepMs(20);
            self.flag.canceled.store(true, .release);
        }
    };
    var aborter = Aborter{ .flag = &aborter_flag };
    var t: ?std.Thread = try std.Thread.spawn(.{}, Aborter.fire, .{&aborter});
    defer if (t) |th| {
        t = null;
        th.join();
    };
    const res_cancel = try runCancelablePreferSuccess(testing.io, 5_000, aborter_flag.check(), LateSuccess.produce, .{}, LateSuccess.discard);
    if (t) |th| {
        t = null;
        th.join();
    }
    try testing.expectEqual(@as(u32, 42), try res_cancel);

    var err_flag: Flag = .{};
    err_flag.canceled.store(true, .release);
    try testing.expectError(error.Aborted, runCancelablePreferSuccess(testing.io, 5_000, err_flag.check(), Probe.stuck, .{testing.io}, Probe.ignoreStuck));
}
