const std = @import("std");
const builtin = @import("builtin");
const platform = @import("metacodes-internal").platform;
const pfs = platform.fs;
const platform_term = platform.terminal;
const util_time = @import("metacodes-internal").util.time;

const signals = builtin.os.tag != .windows;

var pending: std.atomic.Value(bool) = .init(false);
var wake_read: std.atomic.Value(c_int) = .init(-1);
var wake_write: std.atomic.Value(c_int) = .init(-1);

pub const Wake = enum { input, resized, timeout, interrupted };

pub fn install() void {
    if (comptime !signals) return;
    if (wake_read.load(.acquire) < 0) openPipe();
    platform.signal.installResize(onResize);
}

fn openPipe() void {
    var fds: [2]std.c.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return;
    if (!keepToProcess(fds[0]) or !keepToProcess(fds[1])) {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
        return;
    }
    wake_write.store(fds[1], .release);
    wake_read.store(fds[0], .release);
}

fn keepToProcess(fd: std.c.fd_t) bool {
    const fd_flags = std.c.fcntl(fd, std.c.F.GETFD);
    if (fd_flags < 0 or std.c.fcntl(fd, std.c.F.SETFD, fd_flags | std.c.FD_CLOEXEC) < 0) return false;
    const status = std.c.fcntl(fd, std.c.F.GETFL);
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
    return status >= 0 and std.c.fcntl(fd, std.c.F.SETFL, status | nonblock) >= 0;
}

fn onResize() void {
    pending.store(true, .release);
    const fd = wake_write.load(.acquire);
    if (fd < 0) return;
    const errno = std.c._errno();
    const interrupted_errno = errno.*;
    _ = pfs.write(fd, "w"); // no EINTR: the wake pipe is non-blocking, and a byte already in it wakes the reader just as well
    errno.* = interrupted_errno;
}

pub fn take() bool {
    return pending.swap(false, .acq_rel);
}

pub fn post() void {
    pending.store(true, .release);
}

pub fn discard() void {
    pending.store(false, .release);
}

pub fn wait(fd: c_int, timeout_ms: i32) Wake {
    if (comptime !signals) return classify(platform_term.waitReadable(fd, timeout_ms));
    const wake_fd = wake_read.load(.acquire);
    if (wake_fd < 0) return classify(platform_term.waitReadable(fd, timeout_ms));
    const ready = platform_term.waitReadable(fd, 0);
    if (ready != 0) return classify(ready);
    var fds = [_]std.c.pollfd{
        .{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 },
        .{ .fd = wake_fd, .events = std.c.POLL.IN, .revents = 0 },
    };
    const rc = std.c.poll(&fds, fds.len, timeout_ms);
    if (rc < 0) return .interrupted;
    if (rc == 0) return .timeout;
    if (fds[1].revents & std.c.POLL.NVAL != 0) {
        wake_read.store(-1, .release);
        return .interrupted;
    }
    if (fds[1].revents != 0) {
        drain(wake_fd);
        return .resized;
    }
    return .input;
}

fn drain(wake_fd: c_int) void {
    var buf: [64]u8 = undefined;
    while (pfs.read(wake_fd, &buf) > 0) {} // no EINTR: the wake pipe is non-blocking, not the terminal; a byte it keeps wakes the next wait
}

fn classify(rc: i32) Wake {
    if (rc > 0) return .input;
    if (rc == 0) return .timeout;
    return .interrupted;
}

const testing = std.testing;

const SigwinchGuard = struct {
    saved: std.posix.Sigaction,

    fn begin() SigwinchGuard {
        var saved: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.WINCH, null, &saved);
        install();
        drain(wake_read.load(.acquire));
        discard();
        return .{ .saved = saved };
    }

    fn end(self: SigwinchGuard) void {
        std.posix.sigaction(std.posix.SIG.WINCH, &self.saved, null);
    }
};

test "a resize delivered to a thread that is not waiting wakes the wait well within 200 ms" {
    if (comptime !signals) return error.SkipZigTest;
    const guard = SigwinchGuard.begin();
    defer guard.end();
    try testing.expect(wake_read.load(.acquire) >= 0);

    var keys: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&keys));
    defer _ = std.c.close(keys[0]);
    defer _ = std.c.close(keys[1]);

    const Waiter = struct {
        fd: c_int,
        woke: Wake = .timeout,
        woke_ms: i64 = 0,
        waiting: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            self.waiting.store(true, .release);
            self.woke = wait(self.fd, 10_000);
            self.woke_ms = util_time.nowMs();
        }
    };
    var waiter: Waiter = .{ .fd = keys[0] };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    while (!waiter.waiting.load(.acquire)) std.Thread.yield() catch {};
    platform.sync.sleepMs(20);
    const sent_ms = util_time.nowMs();
    _ = std.c.pthread_kill(std.c.pthread_self(), std.posix.SIG.WINCH);
    thread.join();

    try testing.expectEqual(Wake.resized, waiter.woke);
    try testing.expect(waiter.woke_ms - sent_ms < 200);
    try testing.expect(take());
    try testing.expect(!take());
    try testing.expectEqual(Wake.timeout, wait(keys[0], 0));
}

test "wait tells terminal input, a resize and a quiet terminal apart, and the handler keeps errno" {
    if (comptime !signals) return error.SkipZigTest;
    const guard = SigwinchGuard.begin();
    defer guard.end();

    var keys: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&keys));
    defer _ = std.c.close(keys[0]);
    defer _ = std.c.close(keys[1]);

    try testing.expect(pfs.writeAll(keys[1], "k"));
    try testing.expectEqual(Wake.input, wait(keys[0], 1000));
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), pfs.read(keys[0], &byte));

    std.c._errno().* = @intFromEnum(std.c.E.IO);
    onResize();
    try testing.expectEqual(@as(c_int, @intFromEnum(std.c.E.IO)), std.c._errno().*);
    onResize();
    try testing.expectEqual(Wake.resized, wait(keys[0], 1000));
    try testing.expect(take());
    try testing.expectEqual(Wake.timeout, wait(keys[0], 0));
}
