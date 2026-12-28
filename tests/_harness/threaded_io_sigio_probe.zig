const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");

comptime {
    if (builtin.is_test) @compileError("threaded_io_sigio_probe must compile as a standalone executable");
}

const Mode = enum { cancel, @"cancel-ignored", @"custom-handler" };

const ReadOutcome = enum {
    canceled,
    eof,
    received,
    read_error,
    not_completed,
};

const ReadRace = union(enum) {
    read: ReadOutcome,
    timeout: std.Io.Cancelable!void,
};

const CANCEL_AFTER_MS: i64 = 150;
const READY_POLL_MS: i64 = 2;

pub fn main(init: std.process.Init.Minimal) !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    const run_err = run(gpa_state.allocator(), init.args);
    const leak = gpa_state.deinit();
    try run_err;
    if (leak != .ok) return error.MemoryLeak;
}

fn run(gpa: std.mem.Allocator, raw_args: std.process.Args) !void {
    if (platform.signal.keepsBrokenPipeIgnored()) return error.SigpipePolicyUnexpectedlyDeclared;

    var args = try std.process.Args.iterateAllocator(raw_args, gpa);
    defer args.deinit();
    _ = args.next();
    const mode_text = args.next() orelse return error.MissingMode;
    const mode = std.meta.stringToEnum(Mode, mode_text) orelse return error.UnknownMode;

    switch (mode) {
        .cancel => {
            const port_text = args.next() orelse return error.MissingPort;
            const port = try std.fmt.parseInt(u16, port_text, 10);
            try runCancel(gpa, port, false);
        },
        .@"cancel-ignored" => {
            const port_text = args.next() orelse return error.MissingPort;
            const port = try std.fmt.parseInt(u16, port_text, 10);
            try runCancel(gpa, port, true);
        },
        .@"custom-handler" => try runCustomHandler(gpa),
    }
}

fn runCancel(gpa: std.mem.Allocator, port: u16, ignore_initial_sigio: bool) !void {
    if (builtin.os.tag != .windows) {
        if (ignore_initial_sigio) {
            const ignore_io: std.posix.Sigaction = .{
                .handler = .{ .handler = std.posix.SIG.IGN },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            std.posix.sigaction(std.posix.SIG.IO, &ignore_io, null);
            if (currentSigioHandler() != std.posix.SIG.IGN) return error.InitialSigioNotIgnored;
        } else {
            if (currentSigioHandler() != std.posix.SIG.DFL) return error.InitialSigioNotDefault;
        }
    }

    var first = platform.signal.threadedIo(gpa, .{});
    var second = platform.signal.threadedIo(gpa, .{});
    defer second.deinit();
    first.deinit();

    const io = second.io();
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try std.Io.net.IpAddress.connect(&addr, io, .{ .mode = .stream });
    defer stream.close(io);

    const begun = std.Io.Timestamp.now(io, .awake);
    var read_started = std.atomic.Value(bool).init(false);
    var results: [2]ReadRace = undefined;
    var race = std.Io.Select(ReadRace).init(io, &results);
    try race.concurrent(.read, blockingReadTask, .{ io, stream, &read_started });
    try race.concurrent(.timeout, waitAndExpireTask, .{ io, &read_started });

    var read_outcome: ReadOutcome = .not_completed;
    const winner = try race.await();
    switch (winner) {
        .timeout => |timeout_res| {
            while (race.cancel()) |late| switch (late) {
                .read => |outcome| read_outcome = outcome,
                .timeout => {},
            };
            try timeout_res;
        },
        .read => |outcome| {
            read_outcome = outcome;
            race.cancelDiscard();
        },
    }

    const elapsed_ms = begun.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
    var out_buf: [256]u8 = undefined;
    const text = try std.fmt.bufPrint(&out_buf, "outcome={s}\nelapsed_ms={d}\n", .{ @tagName(read_outcome), elapsed_ms });
    if (!platform.fs.writeAll(1, text)) return error.WriteFailed;
}

fn blockingReadTask(io: std.Io, stream: std.Io.net.Stream, started: *std.atomic.Value(bool)) ReadOutcome {
    var buf: [16]u8 = undefined;
    var reader = stream.reader(io, &buf);
    started.store(true, .release);
    if (reader.interface.takeByte()) |_| {
        return .received;
    } else |err| switch (err) {
        error.EndOfStream => return .eof,
        error.ReadFailed => {
            if (reader.err) |io_err| {
                if (io_err == error.Canceled) return .canceled;
            }
            return .read_error;
        },
    }
}

fn waitAndExpireTask(io: std.Io, started: *const std.atomic.Value(bool)) std.Io.Cancelable!void {
    while (!started.load(.acquire)) {
        try std.Io.sleep(io, .fromMilliseconds(READY_POLL_MS), .awake);
    }
    try std.Io.sleep(io, .fromMilliseconds(CANCEL_AFTER_MS), .awake);
}

fn runCustomHandler(gpa: std.mem.Allocator) !void {
    if (builtin.os.tag == .windows) {
        if (!platform.fs.writeAll(1, "status=skipped-windows\n")) return error.WriteFailed;
        return;
    }

    const custom_act: std.posix.Sigaction = .{
        .handler = .{ .handler = customSigioHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    const ignore_pipe: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };

    std.posix.sigaction(std.posix.SIG.PIPE, &ignore_pipe, null);
    std.posix.sigaction(std.posix.SIG.IO, &custom_act, null);

    var first = platform.signal.threadedIo(gpa, .{});
    if (brokenPipeIgnored()) return error.SigpipePolicyChangedDuringFirst;
    if (!platform.signal.ioRestoresBrokenPipe()) return error.IoRestoresBrokenPipeNotRecorded;
    if (platform.signal.keepsBrokenPipeIgnored()) return error.SigpipePolicyUnexpectedlyDeclared;
    var second = platform.signal.threadedIo(gpa, .{});
    first.deinit();
    if (currentSigioHandler() != custom_act.handler.handler) return error.CustomSigioClobberedAfterInterleavedDeinit;
    second.deinit();

    std.posix.sigaction(std.posix.SIG.PIPE, &ignore_pipe, null);
    std.posix.sigaction(std.posix.SIG.IO, &custom_act, null);
    var only = platform.signal.threadedIo(gpa, .{});
    if (brokenPipeIgnored()) return error.SigpipePolicyChangedDuringSingle;
    only.deinit();
    if (currentSigioHandler() != custom_act.handler.handler) return error.CustomSigioClobberedAfterSingleDeinit;
    if (!brokenPipeIgnored()) return error.SigpipeNotRestoredAfterSingleDeinit;

    if (!platform.fs.writeAll(1, "custom_sigio=preserved\nsigpipe_policy=unchanged\n")) return error.WriteFailed;
}

fn customSigioHandler(_: std.posix.SIG) callconv(.c) void {}

fn currentSigioHandler() @FieldType(@FieldType(std.posix.Sigaction, "handler"), "handler") {
    var current: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.IO, null, &current);
    return current.handler.handler;
}

fn brokenPipeIgnored() bool {
    var current: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.PIPE, null, &current);
    return current.handler.handler == std.posix.SIG.IGN;
}
