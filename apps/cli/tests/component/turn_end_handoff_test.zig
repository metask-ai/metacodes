const std = @import("std");
const cc = @import("cc");
const AppFixture = @import("region_harness.zig").AppFixture;
const pfs = @import("platform").fs;
const platform_term = @import("platform").terminal;
const util_time = @import("metacodes-base").util.time;

test "turn-end handoff preserves text+Enter and gives Esc and Ctrl+C prompt semantics without cancelling agents (#1364)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const Pty = struct {
        master: c_int,
        slave: c_int,
        done: std.atomic.Value(bool) = .init(false),
        drainer: ?std.Thread = null,

        extern "c" fn posix_openpt(oflag: std.c.O) c_int;
        extern "c" fn grantpt(fd: c_int) c_int;
        extern "c" fn unlockpt(fd: c_int) c_int;
        extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

        fn open() !*@This() {
            const master = posix_openpt(.{ .ACCMODE = .RDWR, .NOCTTY = true });
            if (master < 0) return error.SkipZigTest;
            errdefer _ = std.c.close(master);
            if (grantpt(master) != 0 or unlockpt(master) != 0) return error.SkipZigTest;
            const name = ptsname(master) orelse return error.SkipZigTest;
            const slave = pfs.openZ(std.mem.span(name), .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0) catch return error.SkipZigTest;
            errdefer _ = std.c.close(slave);
            const self = try std.testing.allocator.create(@This());
            errdefer std.testing.allocator.destroy(self);
            self.* = .{ .master = master, .slave = slave };
            self.drainer = try @import("platform").thread.spawn(.waiter, drainMaster, .{self});
            return self;
        }

        fn drainMaster(self: *@This()) void {
            var buf: [512]u8 = undefined;
            while (!self.done.load(.acquire)) {
                var fds = [_]std.c.pollfd{.{ .fd = self.master, .events = std.c.POLL.IN, .revents = 0 }};
                if (std.c.poll(&fds, 1, 20) <= 0) continue;
                if (std.c.read(self.master, &buf, buf.len) <= 0) break;
            }
        }

        pub fn write(self: *@This(), bytes: []const u8) !void {
            try std.testing.expect(pfs.writeAll(self.master, bytes));
            var tries: usize = 0;
            while (tries < 50 and platform_term.waitReadable(self.slave, 0) <= 0) : (tries += 1) {
                util_time.sleepMs(2);
            }
        }

        fn close(self: *@This()) void {
            self.done.store(true, .release);
            if (self.drainer) |t| t.join();
            _ = std.c.close(self.slave);
            _ = std.c.close(self.master);
            std.testing.allocator.destroy(self);
        }
    };

    const DelayedWriter = struct {
        pty: *Pty,
        delay_ms: u64,
        bytes: []const u8,
        second_delay_ms: u64 = 0,
        second_bytes: []const u8 = "",

        pub fn run(self: @This()) void {
            util_time.sleepMs(self.delay_ms);
            _ = pfs.writeAll(self.pty.master, self.bytes);
            if (self.second_bytes.len > 0) {
                util_time.sleepMs(self.second_delay_ms);
                _ = pfs.writeAll(self.pty.master, self.second_bytes);
            }
        }
    };

    var pty = try Pty.open();
    defer pty.close();

    if (cc.repl_input.enterRawMode(pty.slave)) |first| cc.repl_input.restoreMode(pty.slave, first);

    const fixture = try AppFixture.createWithArgs(a, &.{ "metacodes", "--model", "claude-sonnet-4-20250514" });
    defer fixture.destroy();
    try cc.repl_loop.testTurnEndHandoff(fixture.app.sessionInteraction(), pty, DelayedWriter);
}
