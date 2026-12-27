const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");

const is_windows = builtin.os.tag == .windows;
const PROBE = if (is_windows) "zig-out/bin/threaded_io_sigio_probe.exe" else "zig-out/bin/threaded_io_sigio_probe";

const WATCHDOG_HOLD_MS: u64 = 2_000;
const PROMPT_CANCEL_LIMIT_MS: i64 = 1_500;

const SilentPeer = struct {
    allocator: std.mem.Allocator,
    listener: platform.net.Listener,
    hold_ms: u64,
    stop: std.atomic.Value(bool) = .init(false),
    accepted: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(allocator: std.mem.Allocator, hold_ms: u64) !*SilentPeer {
        const listener = try platform.net.listenLoopback(0, 1);
        errdefer platform.net.closeSocket(listener.sock);
        const peer = try allocator.create(SilentPeer);
        errdefer allocator.destroy(peer);
        peer.* = .{
            .allocator = allocator,
            .listener = listener,
            .hold_ms = hold_ms,
        };
        peer.thread = try std.Thread.spawn(.{}, run, .{peer});
        return peer;
    }

    fn run(self: *SilentPeer) void {
        const conn = platform.net.acceptConn(self.listener.sock) orelse return;
        defer platform.net.closeSocket(conn);
        self.accepted.store(true, .release);
        var waited_ms: u64 = 0;
        while (!self.stop.load(.acquire) and waited_ms < self.hold_ms) : (waited_ms += 10) {
            platform.sync.sleepMs(10);
        }
    }

    fn deinit(self: *SilentPeer) void {
        self.stop.store(true, .release);
        if (!self.accepted.load(.acquire)) {
            if (platform.net.connectLoopback(self.listener.port)) |wake| {
                platform.net.closeSocket(wake);
            } else |_| {}
        }
        if (self.thread) |thread| thread.join();
        platform.net.closeSocket(self.listener.sock);
        self.allocator.destroy(self);
    }
};

fn field(output: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        if (std.mem.eql(u8, trimmed[0..eq], key)) return trimmed[eq + 1 ..];
    }
    return null;
}

fn expectCleanExitZero(result: std.process.RunResult) !void {
    switch (result.term) {
        .exited => |code| {
            if (code != 0) {
                std.debug.print("probe exited with code {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ code, result.stdout, result.stderr });
                return error.ProbeExitedNonZero;
            }
        },
        .signal => |sig| {
            if (builtin.os.tag == .linux and sig == std.posix.SIG.IO) {
                std.debug.print("probe terminated by SIGIO on Linux\nstdout:\n{s}\nstderr:\n{s}\n", .{ result.stdout, result.stderr });
                return error.ProbeKilledBySigio;
            }
            std.debug.print("probe terminated by signal {any}\nstdout:\n{s}\nstderr:\n{s}\n", .{ sig, result.stdout, result.stderr });
            return error.ProbeTerminatedBySignal;
        },
        else => {
            std.debug.print("probe ended abnormally: {any}\nstdout:\n{s}\nstderr:\n{s}\n", .{ result.term, result.stdout, result.stderr });
            return error.ProbeEndedAbnormally;
        },
    }
}

fn runCancelProbe(mode: []const u8) !void {
    const a = std.testing.allocator;
    const peer = try SilentPeer.start(a, WATCHDOG_HOLD_MS);
    defer peer.deinit();

    var port_buf: [16]u8 = undefined;
    const port_str = try std.fmt.bufPrint(&port_buf, "{d}", .{peer.listener.port});

    const result = try std.process.run(a, std.testing.io, .{
        .argv = &.{ PROBE, mode, port_str },
    });
    defer a.free(result.stdout);
    defer a.free(result.stderr);

    try expectCleanExitZero(result);
    if (builtin.os.tag == .linux) {
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    }

    const outcome = field(result.stdout, "outcome") orelse {
        std.debug.print("missing outcome in probe stdout:\n{s}\n", .{result.stdout});
        return error.MissingOutcome;
    };
    const elapsed_text = field(result.stdout, "elapsed_ms") orelse {
        std.debug.print("missing elapsed_ms in probe stdout:\n{s}\n", .{result.stdout});
        return error.MissingElapsed;
    };
    const elapsed_ms = try std.fmt.parseInt(i64, elapsed_text, 10);

    if (!std.mem.eql(u8, outcome, "canceled") or elapsed_ms >= PROMPT_CANCEL_LIMIT_MS) {
        std.debug.print(
            "expected prompt SIGIO cancellation (< {d} ms, outcome=canceled), got outcome={s}, elapsed_ms={d}\n",
            .{ PROMPT_CANCEL_LIMIT_MS, outcome, elapsed_ms },
        );
    }
    try std.testing.expectEqualStrings("canceled", outcome);
    try std.testing.expect(elapsed_ms < PROMPT_CANCEL_LIMIT_MS);
}

test "threadedIo keeps SIGIO cancelable in a non-test host without SIGPIPE policy after an earlier instance deinits" {
    try runCancelProbe("cancel");
}

test "threadedIo keeps SIGIO cancelable when host starts with SIGIO ignored after an earlier instance deinits" {
    if (is_windows) return error.SkipZigTest;
    try runCancelProbe("cancel-ignored");
}

test "threadedIo preserves a host custom SIGIO handler and leaves SIGPIPE behavior unchanged in a non-test process" {
    if (is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;

    const result = try std.process.run(a, std.testing.io, .{
        .argv = &.{ PROBE, "custom-handler" },
    });
    defer a.free(result.stdout);
    defer a.free(result.stderr);

    try expectCleanExitZero(result);
    try std.testing.expectEqualStrings("preserved", field(result.stdout, "custom_sigio") orelse return error.MissingCustomSigio);
    try std.testing.expectEqualStrings("unchanged", field(result.stdout, "sigpipe_policy") orelse return error.MissingSigpipePolicy);
}
