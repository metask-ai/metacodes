const std = @import("std");
const core = @import("core_imports.zig");
const sync = @import("platform").sync;
const util_time = @import("metacodes-base").util.time;
const Hold = @import("session_hold.zig").Hold;
const session_lock = core.session_lock;

pub const Activity = enum { none, run, compact };

pub const Facts = struct {
    hold: std.meta.Tag(Hold) = .none,
    activity: Activity = .none,
    awaiting_user: u32 = 0,
    background: bool = false,

    pub fn phase(self: Facts) session_lock.Phase {
        return switch (self.hold) {
            .yielding => .yielding,
            .syncing => .syncing,
            .none => switch (self.activity) {
                .compact => .{ .busy = .compact },
                .run => .{ .busy = if (self.awaiting_user != 0) .awaiting_user else .run },
                .none => if (self.background) .{ .busy = .background_job } else .idle,
            },
        };
    }
};

pub const Wakeups = struct {
    engine: u32 = 0,
    host: u32 = 0,

    pub fn total(self: Wakeups) u32 {
        return self.engine +| self.host;
    }
};

pub const Publisher = struct {
    mutex: sync.Mutex = .{},
    product: session_lock.Product = .default,
    facts: Facts = .{},
    wakeups: Wakeups = .{},
    handoff: bool = false,
    published: ?session_lock.Presence = null,

    pub fn adopt(self: *Publisher, acquired: session_lock.Presence, acquired_wall_ns: i128) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.product = acquired.product;
        self.published = acquired;
        self.published.?.phase_wall_ns = acquired_wall_ns;
    }

    pub fn wakeupCount(self: *Publisher) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.wakeups.total();
    }

    pub fn observe(self: *Publisher, lock: *const session_lock.SessionLock, observer: anytype) session_lock.Phase {
        self.mutex.lock();
        defer self.mutex.unlock();
        observer.observe(self);
        const phase = self.facts.phase();
        const known = self.published;
        const same_phase = known != null and std.meta.eql(known.?.phase, phase);
        const next: session_lock.Presence = .{
            .product = self.product,
            .phase = phase,
            .phase_wall_ns = if (same_phase) known.?.phase_wall_ns else util_time.nowWallNs(),
            .wakeups = self.wakeups.total(),
            .handoff = self.handoff,
        };
        if (same_phase and known.?.wakeups == next.wakeups and known.?.handoff == next.handoff) return phase;
        self.published = next;
        if (!lock.isHeld()) return phase;
        lock.publish(&next) catch {
            self.published = null;
            core.util_log.warn("session_lock", "the session's occupancy record could not be updated", .{});
        };
        return phase;
    }
};

test "the first fact that holds decides what other processes see" {
    const cases = [_]struct { facts: Facts, expected: session_lock.Phase }{
        .{ .facts = .{}, .expected = .idle },
        .{ .facts = .{ .background = true }, .expected = .{ .busy = .background_job } },
        .{ .facts = .{ .background = true, .activity = .run }, .expected = .{ .busy = .run } },
        .{ .facts = .{ .activity = .run, .awaiting_user = 1 }, .expected = .{ .busy = .awaiting_user } },
        .{ .facts = .{ .awaiting_user = 1 }, .expected = .idle },
        .{ .facts = .{ .activity = .compact, .awaiting_user = 1 }, .expected = .{ .busy = .compact } },
        .{ .facts = .{ .hold = .syncing, .background = true }, .expected = .syncing },
        .{ .facts = .{ .hold = .yielding, .activity = .run }, .expected = .yielding },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, case.facts.phase());
}

test "only a change is written, and the phase keeps the time it began" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    var lock = try session_lock.SessionLock.acquire(dir);
    defer lock.release();
    const Change = struct {
        activity: Activity,
        host_wakeups: u32 = 0,

        pub fn observe(self: @This(), publisher: *Publisher) void {
            publisher.facts.activity = self.activity;
            publisher.wakeups.host = self.host_wakeups;
        }
    };
    var publisher: Publisher = .{};
    _ = publisher.observe(&lock, Change{ .activity = .run });
    const began = publisher.published.?.phase_wall_ns;
    try std.testing.expectEqual(session_lock.Phase{ .busy = .run }, (try session_lock.probe(dir)).held.process.presence.?.phase);
    _ = publisher.observe(&lock, Change{ .activity = .run, .host_wakeups = 2 });
    const seen = (try session_lock.probe(dir)).held.process.presence.?;
    try std.testing.expectEqual(@as(u32, 2), seen.wakeups);
    try std.testing.expectEqual(began, seen.phase_wall_ns);
    try std.testing.expectEqual(session_lock.Phase.idle, publisher.observe(&lock, Change{ .activity = .none }));
}
