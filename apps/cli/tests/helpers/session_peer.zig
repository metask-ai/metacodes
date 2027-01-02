const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const core = @import("test_core");
const protocol = @import("../_harness/session_peer_protocol.zig");

const process = platform.process;
const EXE = if (builtin.os.tag == .windows) "zig-out/bin/session_peer.exe" else "zig-out/bin/session_peer";
const REPLY_TIMEOUT_MS: i64 = 90_000;
const EXIT_TIMEOUT_MS: i64 = 90_000;
const POLL_MS: u64 = 20;

pub const LockImplementation = protocol.LockImplementation;
pub const Holder = protocol.Holder;
pub const Open = protocol.Open;
pub const Report = protocol.Report;
pub const Roots = protocol.Roots;
pub const SharedCall = protocol.SharedCall;
pub const Answer = @FieldType(protocol.Reply, "answered");

pub const LockAttempt = union(enum) { locked, refused: Holder };

pub const OpenRefusal = @FieldType(protocol.Reply, "open_refused");
pub const OpenAttempt = union(enum) { opened, refused: OpenRefusal };

pub const Peer = struct {
    arena: std.mem.Allocator,
    child: process.PipeChild,
    pid: i64,
    running: bool,
    received: std.ArrayList(u8),

    pub fn start(arena: std.mem.Allocator) !Peer {
        const child = try process.spawnPipesWith(&.{ EXE, null }, .{ .inherit_env = true, .stderr_fd = 2 });
        var peer: Peer = .{ .arena = arena, .child = child, .pid = 0, .running = true, .received = .empty };
        errdefer peer.deinit();
        peer.pid = switch (try peer.receive()) {
            .ready => |ready| ready.pid,
            else => |other| return unexpected(other),
        };
        return peer;
    }

    pub fn deinit(self: *Peer) void {
        if (self.running) self.kill() catch |err| std.debug.print("session peer {d} was not stopped: {s}\n", .{ self.pid, @errorName(err) });
        self.child.closeStdin();
        self.child.closeStdout();
        self.child.terminate();
    }

    pub fn lock(self: *Peer, implementation: LockImplementation, dir: []const u8) !LockAttempt {
        return switch (try self.ask(.{ .lock = .{ .implementation = implementation, .dir = dir } })) {
            .locked => .locked,
            .lock_refused => |holder| .{ .refused = holder },
            else => |other| unexpected(other),
        };
    }

    pub fn lockWithin(self: *Peer, implementation: LockImplementation, dir: []const u8, timeout_ms: i64) !void {
        const deadline = core.util_time.nowMs() + timeout_ms;
        while (true) {
            switch (try self.lock(implementation, dir)) {
                .locked => return,
                .refused => if (core.util_time.nowMs() >= deadline) return error.LockNeverReleased,
            }
            platform.sync.sleepMs(POLL_MS);
        }
    }

    pub fn annotate(self: *Peer, at: u64, bytes: []const u8) !void {
        try self.expect(.annotated, .{ .annotate = .{ .at = at, .bytes = bytes } });
    }

    pub fn unlock(self: *Peer) !void {
        try self.expect(.unlocked, .unlock);
    }

    pub fn look(self: *Peer, roots: Roots) !void {
        try self.expect(.looking, .{ .look = roots });
    }

    pub fn shared(self: *Peer, call: SharedCall, request: anytype) !Answer {
        try self.beginShared(call, request);
        return self.finishShared();
    }

    pub fn beginShared(self: *Peer, call: SharedCall, request: anytype) !void {
        try self.send(.{ .shared = .{ .call = call, .request = try std.json.Stringify.valueAlloc(self.arena, request, .{}) } });
    }

    pub fn finishShared(self: *Peer) !Answer {
        return answerIn(try self.receive());
    }

    pub fn handoff(self: *Peer, request: anytype) !Answer {
        return self.answered(.{ .handoff = .{ .request = try std.json.Stringify.valueAlloc(self.arena, request, .{}) } });
    }

    fn answered(self: *Peer, command: protocol.Command) !Answer {
        return answerIn(try self.ask(command));
    }

    fn answerIn(reply: protocol.Reply) !Answer {
        return switch (reply) {
            .answered => |answer| answer,
            else => |other| unexpected(other),
        };
    }

    pub fn open(self: *Peer, request: Open) !OpenAttempt {
        try self.beginOpen(request);
        return self.finishOpen();
    }

    pub fn beginOpen(self: *Peer, request: Open) !void {
        try self.send(.{ .open = request });
    }

    pub fn finishOpen(self: *Peer) !OpenAttempt {
        return switch (try self.receive()) {
            .opened => .opened,
            .open_refused => |refusal| .{ .refused = refusal },
            else => |other| unexpected(other),
        };
    }

    pub fn openWithin(self: *Peer, request: Open, conflict: u32, timeout_ms: i64) !void {
        const deadline = core.util_time.nowMs() + timeout_ms;
        while (true) {
            switch (try self.open(request)) {
                .opened => return,
                .refused => |refusal| {
                    if (refusal.status != conflict) return unexpected(.{ .open_refused = refusal });
                    if (core.util_time.nowMs() >= deadline) return error.SessionNeverReleased;
                },
            }
            platform.sync.sleepMs(POLL_MS);
        }
    }

    pub fn run(self: *Peer, text: []const u8) !void {
        try self.expect(.started, .{ .run = .{ .text = text } });
    }

    pub fn settle(self: *Peer) !@FieldType(protocol.Reply, "settled") {
        return switch (try self.ask(.settle)) {
            .settled => |settled| settled,
            else => |other| unexpected(other),
        };
    }

    pub fn close(self: *Peer) !void {
        try self.expect(.closed, .close);
    }

    pub fn report(self: *Peer) !Report {
        return switch (try self.ask(.report)) {
            .report => |state| state,
            else => |other| unexpected(other),
        };
    }

    pub fn quit(self: *Peer) !void {
        try self.send(.quit);
        const code = try self.awaitExit();
        if (code != 0) {
            std.debug.print("session peer {d} exited with {d}\n", .{ self.pid, code });
            return error.PeerFailed;
        }
    }

    pub fn hang(self: *Peer) !void {
        try std.posix.kill(self.child.proc, .STOP);
    }

    pub fn wake(self: *Peer) !void {
        try std.posix.kill(self.child.proc, .CONT);
    }

    pub fn kill(self: *Peer) !void {
        if (builtin.os.tag == .windows) {
            self.child.killGroup();
        } else {
            try std.posix.kill(self.child.proc, .KILL);
        }
        _ = try self.awaitExit();
    }

    fn awaitExit(self: *Peer) !i32 {
        const deadline = core.util_time.nowMs() + EXIT_TIMEOUT_MS;
        while (true) {
            switch (self.child.tryWait()) {
                .exited => |code| {
                    self.running = false;
                    return code;
                },
                .running => if (core.util_time.nowMs() >= deadline) return error.PeerStillRunning,
            }
            platform.sync.sleepMs(POLL_MS);
        }
    }

    fn expect(self: *Peer, comptime wanted: std.meta.Tag(protocol.Reply), command: protocol.Command) !void {
        const reply = try self.ask(command);
        if (reply != wanted) return unexpected(reply);
    }

    fn ask(self: *Peer, command: protocol.Command) !protocol.Reply {
        try self.send(command);
        return self.receive();
    }

    fn send(self: *Peer, command: protocol.Command) !void {
        var left: []const u8 = try protocol.encode(self.arena, command);
        while (left.len > 0) left = left[try self.child.writeWithDeadline(left, core.util_time.nowMs() + REPLY_TIMEOUT_MS)..];
    }

    fn receive(self: *Peer) !protocol.Reply {
        const deadline = core.util_time.nowMs() + REPLY_TIMEOUT_MS;
        while (true) {
            if (std.mem.indexOfScalar(u8, self.received.items, '\n')) |end| {
                const reply = try protocol.decode(protocol.Reply, self.arena, self.received.items[0..end]);
                self.received.replaceRangeAssumeCapacity(0, end + 1, "");
                return reply;
            }
            if (self.received.items.len > protocol.MAX_LINE_BYTES) return error.LineTooLong;
            if (core.util_time.nowMs() >= deadline) return error.PeerSilent;
            if (!self.child.pollReadable(200)) continue;
            var chunk: [4096]u8 = undefined;
            const n = self.child.read(&chunk);
            if (n <= 0) return error.PeerExited;
            try self.received.appendSlice(self.arena, chunk[0..@intCast(n)]);
        }
    }

    fn unexpected(reply: protocol.Reply) error{UnexpectedReply} {
        std.debug.print("unexpected session peer reply: {f}\n", .{std.json.fmt(reply, .{})});
        return error.UnexpectedReply;
    }
};
