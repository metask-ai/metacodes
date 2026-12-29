const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const sdk = @import("agentcore-sdk");
const harness = @import("harness");
const core = @import("test_core");
const session_peer = @import("../helpers/session_peer.zig");
const released_0_18_2 = @import("../_harness/session_lock_0_18_2.zig");

const pfs = platform.fs;
const process = platform.process;
const wire = sdk.types;
const Peer = session_peer.Peer;
const LockImplementation = session_peer.LockImplementation;

const RELEASE_TIMEOUT_MS: i64 = 60_000;
const CLI_TIMEOUT_S: i64 = 120;
const FIELDS_AFTER_0_18_2_READS: u64 = 512;
const RECORD_0_18_2_BYTES: usize = 256;
const RELEASED_CLIS_VARIABLE = "METACODES_TEST_RELEASED_CLI_BINS";

extern "kernel32" fn GetProcessId(handle: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.DWORD;

const Ending = enum { unlocks, quits, is_killed };
const SessionEnding = enum { closes, quits, is_killed_idle, is_killed_running };

fn reply(comptime text: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{\"input_tokens\":5,\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

const Case = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,

    fn init(self: *Case) !void {
        self.arena_state = .init(std.testing.allocator);
        errdefer self.arena_state.deinit();
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try self.arena().dupe(u8, buffer[0..try self.tmp.dir.realPath(std.testing.io, &buffer)]);
        for ([_][]const u8{ "home", "state-a", "state-b", "sessions", "work", "work/.git" }) |name| try self.tmp.dir.createDirPath(std.testing.io, name);
    }

    fn deinit(self: *Case) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn arena(self: *Case) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn path(self: *Case, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena(), &.{ self.root, name });
    }

    fn sessionDir(self: *Case, id: []const u8) ![]const u8 {
        const dir = try core.transcript.sessionDir(self.arena(), .{ .path = try self.path("sessions") }, try self.path("work"), core.session_id.SessionId.fromSlice(id).?);
        try core.util_fs.mkdirParents(dir);
        return dir;
    }

    fn lockFile(self: *Case, dir: []const u8) ![]const u8 {
        const file = try std.fs.path.join(self.arena(), &.{ dir, core.session_lock.FILE_NAME });
        return std.Io.Dir.cwd().readFileAlloc(std.testing.io, file, self.arena(), .limited(1 << 16));
    }

    fn open(self: *Case, state: []const u8, product: []const u8, url: []const u8, session: @FieldType(session_peer.Open, "session")) !session_peer.Open {
        return .{
            .roots = try self.roots(state, product),
            .workspace = try self.path("work"),
            .home = try self.path("home"),
            .base_url = url,
            .session = session,
        };
    }

    fn roots(self: *Case, state: []const u8, product: []const u8) !session_peer.Roots {
        return .{ .state_dir = try self.path(state), .sessions_dir = try self.path("sessions"), .product = product };
    }
};

fn awaitLockFree(dir: []const u8) !void {
    const deadline = core.util_time.nowMs() + RELEASE_TIMEOUT_MS;
    while (try core.session_lock.probe(dir) != .free) {
        if (core.util_time.nowMs() >= deadline) return error.LockNeverReleased;
        platform.sync.sleepMs(20);
    }
}

fn expectHolderPid(attempt: session_peer.LockAttempt, pid: i64) !void {
    switch (attempt) {
        .locked => return error.TwoProcessesHoldTheLock,
        .refused => |holder| switch (holder) {
            .process => |owner| try std.testing.expectEqual(pid, owner.pid),
            else => return error.HolderNotNamed,
        },
    }
}

test "L2 session peers: a second process is refused with the holder's pid, and gets the lock once the holder unlocks, quits or is killed" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const dir = try case.path("sessions");
    for (std.enums.values(Ending)) |ending| for (std.enums.values(LockImplementation)) |first| for (std.enums.values(LockImplementation)) |second| {
        errdefer std.debug.print("holder {s} {s}, contender {s}\n", .{ @tagName(first), @tagName(ending), @tagName(second) });
        var holder = try Peer.start(case.arena());
        defer holder.deinit();
        var contender = try Peer.start(case.arena());
        defer contender.deinit();

        try std.testing.expectEqual(session_peer.LockAttempt.locked, try holder.lock(first, dir));
        try expectHolderPid(try contender.lock(second, dir), holder.pid);
        switch (ending) {
            .unlocks => try holder.unlock(),
            .quits => try holder.quit(),
            .is_killed => try holder.kill(),
        }
        try contender.lockWithin(second, dir, RELEASE_TIMEOUT_MS);
        if (ending == .unlocks) try expectHolderPid(try holder.lock(first, dir), contender.pid);
    };
    if (builtin.os.tag == .windows) std.debug.print("ran on Windows: two processes contend for one session lock\n", .{});
}

test "L2 session peers: a lock file the 0.18.2 reader cannot parse still means held, and a killed holder leaves nothing behind" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const dir = try case.path("sessions");
    const unreadable = [_][]const u8{
        "",
        "not json",
        "{\"schema_version\":\"metacodes.session_lock.v999\",\"pid\":1,\"acquired_wall_ns\":1}",
        "{\"schema_version\":\"metacodes.session_lock.v1\",\"pid\":1,\"acquired_wall_ns\":1,\"unknown_field\":true}",
        "{\"padding\":\"" ++ "x" ** 2048 ++ "\"}",
    };
    for (unreadable) |bytes| {
        errdefer std.debug.print("lock file {s}\n", .{bytes[0..@min(bytes.len, 120)]});
        var holder = try Peer.start(case.arena());
        defer holder.deinit();
        var contender = try Peer.start(case.arena());
        defer contender.deinit();

        try std.testing.expectEqual(session_peer.LockAttempt.locked, try holder.lock(.current, dir));
        try holder.annotate(0, bytes);
        try std.testing.expectEqualDeep(session_peer.LockAttempt{ .refused = .unknown }, try contender.lock(.released_0_18_2, dir));
        try std.testing.expect(try contender.lock(.current, dir) != .locked);
        try std.testing.expectEqualStrings(bytes, try case.lockFile(dir));

        try holder.kill();
        try contender.lockWithin(.released_0_18_2, dir, RELEASE_TIMEOUT_MS);
        try std.testing.expectEqual(RECORD_0_18_2_BYTES, (try case.lockFile(dir)).len);
    }
}

test "L2 session peers: 0.18.2 names the holder of a lock file that carries more after byte 512, and drops the rest when it takes the lock" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const dir = try case.path("sessions");
    const later_fields = "{\"written_by\":\"a later version\"}\n";
    var holder = try Peer.start(case.arena());
    defer holder.deinit();
    var contender = try Peer.start(case.arena());
    defer contender.deinit();

    try std.testing.expectEqual(session_peer.LockAttempt.locked, try holder.lock(.released_0_18_2, dir));
    try holder.annotate(FIELDS_AFTER_0_18_2_READS, later_fields);
    try std.testing.expectEqual(FIELDS_AFTER_0_18_2_READS + later_fields.len, (try case.lockFile(dir)).len);
    try expectHolderPid(try contender.lock(.released_0_18_2, dir), holder.pid);
    try holder.kill();
    try contender.lockWithin(.released_0_18_2, dir, RELEASE_TIMEOUT_MS);
    const taken = try case.lockFile(dir);
    try std.testing.expectEqual(RECORD_0_18_2_BYTES, taken.len);
    try std.testing.expect(std.mem.indexOf(u8, taken, "a later version") == null);
}

test "L2 session peers: two AgentCore processes with separate state roots take turns on one session, and the next one continues the finished turns" {
    for (std.enums.values(SessionEnding)) |ending| {
        errdefer std.debug.print("first process {s}\n", .{@tagName(ending)});
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        const id = "5e551011aaaabbbbccccdddd";
        var server = try harness.MockServer.startCassette(&.{ reply("first reply"), reply("second reply"), reply("third reply") }, 0);
        defer server.stop();
        const url = try server.urlOwned(case.arena());

        var first = try Peer.start(case.arena());
        defer first.deinit();
        var second = try Peer.start(case.arena());
        defer second.deinit();
        try std.testing.expectEqual(session_peer.Report{ .phase = .closed, .holds_lock = false, .runs_finished = 0 }, try first.report());
        try std.testing.expectEqual(session_peer.OpenAttempt.opened, try first.open(try case.open("state-a", "metacodes", url, .{ .new = id })));
        try first.run("remember cedar");
        const finished = try first.settle();
        try std.testing.expectEqual(wire.STATUS_OK, finished.status);
        try std.testing.expectEqual(wire.STOP_END_TURN, finished.stop_reason);
        try std.testing.expectEqual(session_peer.Report{ .phase = .idle, .holds_lock = false, .runs_finished = 1 }, try first.report());

        if (ending == .is_killed_running) {
            server.gateNextResponse();
            try first.run("never answered");
            try server.waitUntilResponseGated();
            try std.testing.expectEqual(.running, (try first.report()).phase);
        }

        const reopen = try case.open("state-b", "metawork", url, .{ .saved = id });
        switch (try second.open(reopen)) {
            .opened => return error.TwoProcessesHoldTheSession,
            .refused => |refusal| {
                try std.testing.expectEqual(wire.STATUS_LOGICAL_SESSION_CONFLICT, refusal.status);
                const pid = try std.fmt.allocPrint(case.arena(), "pid {d}", .{first.pid});
                try std.testing.expect(std.mem.indexOf(u8, refusal.diagnostic, pid) != null);
            },
        }

        switch (ending) {
            .closes => try first.close(),
            .quits => try first.quit(),
            .is_killed_idle => try first.kill(),
            .is_killed_running => {
                try first.kill();
                server.releaseGatedResponse();
            },
        }
        try second.openWithin(reopen, wire.STATUS_LOGICAL_SESSION_CONFLICT, RELEASE_TIMEOUT_MS);
        try second.run("which tree?");
        try std.testing.expectEqual(wire.STOP_END_TURN, (try second.settle()).stop_reason);
        const request = (server.lastRequest() orelse return error.NoRequestCaptured).body();
        try std.testing.expect(std.mem.indexOf(u8, request, "remember cedar") != null);
        try std.testing.expect(std.mem.indexOf(u8, request, "first reply") != null);
        try std.testing.expect(std.mem.indexOf(u8, request, "which tree?") != null);
        try std.testing.expect(std.mem.indexOf(u8, request, "never answered") == null);
        try second.quit();
    }
}

test "L2 session peers: looking at a session may make 0.18.2 say it is open, and never lets two hold it" {
    const ROUNDS = 5000;
    const ROUNDS_PER_LOOK = 4;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const Onlooker = struct {
        dir: []const u8,
        takes_and_releases: std.atomic.Value(usize) = .init(0),
        asked: std.atomic.Value(usize) = .init(0),
        looked: std.atomic.Value(usize) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        missed: usize = 0,

        fn look(self: *@This()) void {
            while (!self.stop.load(.seq_cst)) {
                const asked = self.asked.load(.seq_cst);
                if (asked == self.looked.load(.seq_cst)) {
                    std.Thread.yield() catch {};
                    continue;
                }
                const before = self.takes_and_releases.load(.seq_cst);
                const seen = core.session_lock.probe(self.dir) catch .free;
                const held_throughout = before % 2 == 1 and self.takes_and_releases.load(.seq_cst) == before;
                if (held_throughout and seen == .free) self.missed += 1;
                self.looked.store(asked, .seq_cst);
            }
        }

        fn ask(self: *@This()) void {
            _ = self.asked.fetchAdd(1, .seq_cst);
        }

        fn awaitLook(self: *@This()) void {
            while (self.looked.load(.seq_cst) != self.asked.load(.seq_cst)) std.Thread.yield() catch {};
        }
    };
    var onlooker: Onlooker = .{ .dir = try case.path("sessions") };
    var refused: usize = 0;
    {
        const thread = try std.Thread.spawn(.{}, Onlooker.look, .{&onlooker});
        defer thread.join();
        defer onlooker.stop.store(true, .seq_cst);
        for (0..ROUNDS) |round| {
            if (round % ROUNDS_PER_LOOK == 0) onlooker.ask();
            var lock = released_0_18_2.SessionLock.acquire(onlooker.dir) catch |err| {
                try std.testing.expectEqual(error.SessionAlreadyOpen, err);
                refused += 1;
                onlooker.awaitLook();
                continue;
            };
            _ = onlooker.takes_and_releases.fetchAdd(1, .seq_cst);
            defer {
                _ = onlooker.takes_and_releases.fetchAdd(1, .seq_cst);
                lock.release();
            }
            if (round % ROUNDS_PER_LOOK == ROUNDS_PER_LOOK / 2) {
                onlooker.ask();
                onlooker.awaitLook();
            }
            try std.testing.expectError(error.SessionAlreadyOpen, core.session_lock.SessionLock.acquireWith(onlooker.dir, .{ .wait_ms = 0 }));
        }
    }
    std.debug.print("0.18.2 said a free session was open {d} times in {d} while it was looked at {d} times\n", .{ refused, ROUNDS, onlooker.looked.load(.seq_cst) });
    try std.testing.expectEqual(@as(usize, 0), onlooker.missed);
    try std.testing.expect(refused < ROUNDS / 2);
}

const Shared = struct {
    case: *Case,
    peer: *Peer,
    id: []const u8,

    fn object(self: Shared, answer: session_peer.Answer) !std.json.ObjectMap {
        errdefer std.debug.print("status {d}: {s}\n", .{ answer.status, answer.json });
        try std.testing.expectEqual(wire.STATUS_OK, answer.status);
        return (try std.json.parseFromSliceLeaky(std.json.Value, self.case.arena(), answer.json, .{})).object;
    }

    fn seen(self: Shared) !std.json.ObjectMap {
        const answer = try self.object(try self.peer.shared(.session_occupancy, .{ .cwd = try self.case.path("work"), .session_ids = [_][]const u8{self.id} }));
        return answer.get("sessions").?.array.items[0].object;
    }

    fn expectHeld(self: Shared, product: []const u8, pid: i64, phase: []const u8) !void {
        const occupancy = (try self.seen()).get("occupancy").?.object;
        try std.testing.expectEqualStrings("held", occupancy.get("state").?.string);
        try std.testing.expectEqualStrings(product, occupancy.get("product").?.string);
        try std.testing.expectEqual(pid, occupancy.get("pid").?.integer);
        try std.testing.expectEqualStrings(phase, occupancy.get("phase").?.string);
    }

    fn awaitFree(self: Shared) !void {
        const deadline = core.util_time.nowMs() + RELEASE_TIMEOUT_MS;
        while (!std.mem.eql(u8, "free", (try self.seen()).get("occupancy").?.object.get("state").?.string)) {
            if (core.util_time.nowMs() >= deadline) return error.SessionNeverReleased;
            platform.sync.sleepMs(20);
        }
    }

    fn contentId(self: Shared) ![]const u8 {
        const page = try self.object(try self.peer.shared(.read_messages, .{ .cwd = try self.case.path("work"), .session_id = self.id }));
        return page.get("content_id").?.string;
    }

    fn files(self: Shared, dir: []const u8) ![2][]const u8 {
        var contents: [2][]const u8 = undefined;
        for ([_][]const u8{ "transcript.jsonl", "meta.json" }, &contents) |name, *bytes| {
            bytes.* = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(self.case.arena(), &.{ dir, name }), self.case.arena(), .limited(1 << 20));
        }
        return contents;
    }
};

test "L2 session peers: one application takes a session over from another while it is idle, continues it, and leaves it free when it is killed" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const id = "5e551011aaaabbbbccccddde";
    var server = try harness.MockServer.startCassette(&.{ reply("first reply"), reply("second reply"), reply("third reply"), reply("fourth reply") }, 0);
    defer server.stop();
    const url = try server.urlOwned(case.arena());
    var terminal = try Peer.start(case.arena());
    defer terminal.deinit();
    var desktop = try Peer.start(case.arena());
    defer desktop.deinit();
    const from_desktop: Shared = .{ .case = &case, .peer = &desktop, .id = id };
    try desktop.look(try case.roots("state-b", "metawork"));
    try std.testing.expectEqual(session_peer.OpenAttempt.opened, try terminal.open(try case.open("state-a", "metacodes", url, .{ .new = id })));
    try terminal.run("remember cedar");
    try std.testing.expectEqual(wire.STOP_END_TURN, (try terminal.settle()).stop_reason);
    try from_desktop.expectHeld("metacodes", terminal.pid, "idle");
    var reopen = try case.open("state-b", "metawork", url, .{ .saved = id });
    reopen.sync_gate = true;
    switch (try desktop.open(reopen)) {
        .opened => return error.TwoProcessesHoldTheSession,
        .refused => |refusal| {
            try std.testing.expectEqual(wire.STATUS_LOGICAL_SESSION_CONFLICT, refusal.status);
            try std.testing.expect(std.mem.indexOf(u8, refusal.diagnostic, "in use in metacodes") != null);
        },
    }
    const ask = .{ .cwd = try case.path("work"), .session_id = id, .action = "request" };
    try std.testing.expectEqual(wire.STATUS_INVALID_STATE, (try desktop.shared(.request_handoff, ask)).status);
    const from_terminal: Shared = .{ .case = &case, .peer = &terminal, .id = id };
    try std.testing.expect((try from_terminal.object(try terminal.handoff(.{ .action = "poll" }))).get("request").? == .null);

    server.gateNextResponse();
    try terminal.run("which tree?");
    try server.waitUntilResponseGated();
    try from_desktop.expectHeld("metacodes", terminal.pid, "busy");
    try std.testing.expectEqual(wire.STATUS_BUSY, (try desktop.shared(.request_handoff, ask)).status);
    server.releaseGatedResponse();
    try std.testing.expectEqual(wire.STOP_END_TURN, (try terminal.settle()).stop_reason);

    const request_id = (try from_desktop.object(try desktop.shared(.request_handoff, ask))).get("request_id").?.string;
    const pending = (try from_terminal.object(try terminal.handoff(.{ .action = "poll" }))).get("request").?.object;
    try std.testing.expectEqualStrings(request_id, pending.get("request_id").?.string);
    try std.testing.expectEqualStrings("metawork", pending.get("requester_product").?.string);
    const ready = try from_terminal.object(try terminal.handoff(.{ .action = "prepare_yield", .request_id = request_id }));
    try std.testing.expect(ready.get("ready").?.bool);
    try from_desktop.expectHeld("metacodes", terminal.pid, "yielding");
    try terminal.close();
    try desktop.openWithin(reopen, wire.STATUS_LOGICAL_SESSION_CONFLICT, RELEASE_TIMEOUT_MS);
    try std.testing.expectEqualStrings(ready.get("content_id").?.string, try from_desktop.contentId());
    const confirmed = try from_desktop.object(try desktop.handoff(.{ .action = "confirm_synced", .content_id = try from_desktop.contentId() }));
    try std.testing.expect(confirmed.get("synced").?.bool);
    try desktop.run("and now?");
    try std.testing.expectEqual(wire.STOP_END_TURN, (try desktop.settle()).stop_reason);
    const request = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    for ([_][]const u8{ "remember cedar", "which tree?", "and now?" }) |said| try std.testing.expect(std.mem.indexOf(u8, request, said) != null);

    try terminal.look(try case.roots("state-a", "metacodes"));
    try from_terminal.expectHeld("metawork", desktop.pid, "idle");
    try desktop.kill();
    try from_terminal.awaitFree();
    try terminal.openWithin(try case.open("state-a", "metacodes", url, .{ .saved = id }), wire.STATUS_LOGICAL_SESSION_CONFLICT, RELEASE_TIMEOUT_MS);
    try terminal.run("back again");
    try std.testing.expectEqual(wire.STOP_END_TURN, (try terminal.settle()).stop_reason);
    const last = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    var from: usize = 0;
    for ([_][]const u8{ "remember cedar", "which tree?", "and now?", "back again" }) |said| from = std.mem.indexOfPos(u8, last, from, said) orelse return error.TurnMissingOrOutOfOrder;
    try terminal.quit();
    if (builtin.os.tag == .windows) std.debug.print("ran on Windows: one process takes a session over from another\n", .{});
}

test "L2 session peers: a request withdrawn from a holder that hangs is not answered when the holder wakes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const id = "5e551011aaaabbbbccccdde0";
    var holder = try Peer.start(case.arena());
    defer holder.deinit();
    var requester = try Peer.start(case.arena());
    defer requester.deinit();
    const from_requester: Shared = .{ .case = &case, .peer = &requester, .id = id };
    const from_holder: Shared = .{ .case = &case, .peer = &holder, .id = id };
    try requester.look(try case.roots("state-b", "metawork"));
    try std.testing.expectEqual(session_peer.OpenAttempt.opened, try holder.open(try case.open("state-a", "metacodes", "http://127.0.0.1:9", .{ .new = id })));
    _ = try from_holder.object(try holder.handoff(.{ .action = "poll" }));
    try holder.hang();
    const cwd = try case.path("work");
    const request_id = (try from_requester.object(try requester.shared(.request_handoff, .{ .cwd = cwd, .session_id = id, .action = "request" }))).get("request_id").?.string;
    try from_requester.expectHeld("metacodes", holder.pid, "idle");
    _ = try from_requester.object(try requester.shared(.request_handoff, .{ .cwd = cwd, .session_id = id, .action = "cancel", .request_id = request_id }));
    try std.testing.expect((try from_requester.seen()).get("handoff_request").? == .null);
    try holder.wake();
    try std.testing.expect((try from_holder.object(try holder.handoff(.{ .action = "poll" }))).get("request").? == .null);
    try from_requester.expectHeld("metacodes", holder.pid, "idle");
    try holder.quit();
}

test "L2 session peers: a process killed before it confirmed what it opened leaves the conversation as it was and the session free" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const id = "5e551011aaaabbbbccccdddf";
    var server = try harness.MockServer.startCassette(&.{reply("first reply")}, 0);
    defer server.stop();
    const url = try server.urlOwned(case.arena());
    const dir = try case.sessionDir(id);
    var onlooker = try Peer.start(case.arena());
    defer onlooker.deinit();
    try onlooker.look(try case.roots("state-b", "metawork"));
    const shared: Shared = .{ .case = &case, .peer = &onlooker, .id = id };
    {
        var writer = try Peer.start(case.arena());
        defer writer.deinit();
        try std.testing.expectEqual(session_peer.OpenAttempt.opened, try writer.open(try case.open("state-a", "metacodes", url, .{ .new = id })));
        try writer.run("remember cedar");
        _ = try writer.settle();
        try writer.quit();
    }
    const path = try std.fs.path.join(case.arena(), &.{ dir, "transcript.jsonl" });
    const damaged = try std.mem.concat(case.arena(), u8, &.{ (try shared.files(dir))[0], "{\"role\":\"user\",\"blo" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = damaged });
    const before = try shared.files(dir);
    var opener = try Peer.start(case.arena());
    defer opener.deinit();
    var gated = try case.open("state-a", "metacodes", url, .{ .saved = id });
    gated.sync_gate = true;
    try std.testing.expectEqual(session_peer.OpenAttempt.opened, try opener.open(gated));
    try shared.expectHeld("metacodes", opener.pid, "syncing");
    try opener.kill();
    try shared.awaitFree();
    try std.testing.expectEqualDeep(before, try shared.files(dir));
}

const SAVED_META = "{\"format_version\":1,\"model\":\"test-model\",\"created_at_ms\":1767225600000,\"last_modified_ns\":1767225600000000000,\"message_count\":1,\"title_guess\":\"remember cedar\",\"compact_boundary\":0,\"compact_summary\":null,\"added_by_another_application\":{\"pinned\":true}}\n";
const SAVED_LINE = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"remember cedar\"}]}\n";

fn saveSession(dir: []const u8, line: []const u8) !void {
    try core.util_fs.mkdirParents(dir);
    var saved = try std.Io.Dir.openDirAbsolute(std.testing.io, dir, .{});
    defer saved.close(std.testing.io);
    try saved.writeFile(std.testing.io, .{ .sub_path = "meta.json", .data = SAVED_META });
    try saved.writeFile(std.testing.io, .{ .sub_path = "transcript.jsonl", .data = line });
}

test "L2 session peers: a title and an archive mark set by two processes at the same moment are both kept" {
    const ROUNDS = 40;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const id = "5e551011aaaabbbbccccdde1";
    const cwd = try case.path("work");
    const dir = try case.sessionDir(id);
    try saveSession(dir, SAVED_LINE);
    var terminal = try Peer.start(case.arena());
    defer terminal.deinit();
    var desktop = try Peer.start(case.arena());
    defer desktop.deinit();
    try terminal.look(try case.roots("state-a", "metacodes"));
    try desktop.look(try case.roots("state-b", "metawork"));
    const shared: Shared = .{ .case = &case, .peer = &terminal, .id = id };
    var refused: usize = 0;
    for (0..ROUNDS) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        const title = try std.fmt.allocPrint(case.arena(), "title {d}", .{round});
        const archived = round % 2 == 0;
        const rename = .{ .cwd = cwd, .session_id = id, .custom_title = title };
        const archive = .{ .cwd = cwd, .session_id = id, .archived = archived };
        try terminal.beginShared(.rename_session, rename);
        try desktop.beginShared(.set_archived, archive);
        var renamed = try terminal.finishShared();
        var marked = try desktop.finishShared();
        const deadline = core.util_time.nowMs() + RELEASE_TIMEOUT_MS;
        while (renamed.status == wire.STATUS_LOGICAL_SESSION_CONFLICT or marked.status == wire.STATUS_LOGICAL_SESSION_CONFLICT) {
            if (core.util_time.nowMs() >= deadline) return error.SessionNeverReleased;
            refused += 1;
            if (renamed.status == wire.STATUS_LOGICAL_SESSION_CONFLICT) renamed = try terminal.shared(.rename_session, rename);
            if (marked.status == wire.STATUS_LOGICAL_SESSION_CONFLICT) marked = try desktop.shared(.set_archived, archive);
        }
        _ = try shared.object(renamed);
        _ = try shared.object(marked);
        const files = try shared.files(dir);
        const meta = (try std.json.parseFromSliceLeaky(std.json.Value, case.arena(), files[1], .{})).object;
        try std.testing.expectEqualStrings(title, meta.get("custom_title").?.string);
        try std.testing.expectEqual(archived, meta.get("archived").?.bool);
        try std.testing.expect(meta.get("added_by_another_application").?.object.get("pinned").?.bool);
        try std.testing.expectEqualStrings(SAVED_LINE, files[0]);
    }
    std.debug.print("{d} rounds, asked again {d} times\n", .{ ROUNDS, refused });
    try terminal.quit();
    try desktop.quit();
}

test "L2 session peers: two processes that start at once move every earlier session exactly once and leave a held session's files alone" {
    const SESSIONS = 12;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const cwd = try case.path("work");
    const earlier = try case.path("earlier");
    var ids: [SESSIONS][]const u8 = undefined;
    var lines: [SESSIONS][]const u8 = undefined;
    for (&ids, &lines, 0..) |*id, *line, index| {
        id.* = try std.fmt.allocPrint(case.arena(), "5e551011aaaabbbbccce{d:0>4}", .{index});
        line.* = try std.fmt.allocPrint(case.arena(), "{{\"role\":\"user\",\"delivered\":true,\"blocks\":[{{\"type\":\"text\",\"text\":\"session {d}\"}}]}}\n", .{index});
        try saveSession(try core.transcript.sessionDir(case.arena(), .{ .path = earlier }, cwd, core.session_id.SessionId.fromSlice(id.*).?), line.*);
    }
    const held_dir = try case.sessionDir("5e551011aaaabbbbccccdde2");
    try saveSession(held_dir, SAVED_LINE);
    const project = std.fs.path.dirname(held_dir).?;
    const unfinished = try std.fs.path.join(case.arena(), &.{ held_dir, ".migrating-file-1-1.tmp" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = unfinished, .data = "half" });
    const abandoned = try std.fs.path.join(case.arena(), &.{ project, ".migrating-5e551011aaaabbbbccce0000-1-1" });
    try saveSession(abandoned, "half");

    var holder = try Peer.start(case.arena());
    defer holder.deinit();
    try std.testing.expectEqual(session_peer.LockAttempt.locked, try holder.lock(.current, held_dir));
    var peers: [2]Peer = undefined;
    var started: usize = 0;
    defer for (peers[0..started]) |*peer| peer.deinit();
    for (&peers, [_][]const u8{ "state-a", "state-b" }, [_][]const u8{ "metacodes", "metawork" }) |*peer, state, product| {
        peer.* = try Peer.start(case.arena());
        started += 1;
        try peer.look(try case.roots(state, product));
    }
    const request = .{ .source_state_dir = earlier };
    for (&peers) |*peer| try peer.beginShared(.migrate_sessions, request);
    var moved: usize = 0;
    for (&peers) |*peer| {
        const shared: Shared = .{ .case = &case, .peer = peer, .id = ids[0] };
        const deadline = core.util_time.nowMs() + RELEASE_TIMEOUT_MS;
        var answer = try shared.object(try peer.finishShared());
        while (!std.mem.eql(u8, "completed", answer.get("outcome").?.string)) {
            try std.testing.expectEqualStrings("lock_contended", answer.get("outcome").?.string);
            try std.testing.expectEqual(@as(usize, 0), answer.get("migrated").?.array.items.len);
            if (core.util_time.nowMs() >= deadline) return error.MoveNeverFinished;
            platform.sync.sleepMs(20);
            answer = try shared.object(try peer.shared(.migrate_sessions, request));
        }
        for ([_][]const u8{ "failed", "skipped_locked", "missing_meta" }) |list| try std.testing.expectEqual(@as(usize, 0), answer.get(list).?.array.items.len);
        moved += answer.get("migrated").?.array.items.len;
    }
    try std.testing.expectEqual(@as(usize, SESSIONS), moved);
    for (ids, lines) |id, line| {
        const shared: Shared = .{ .case = &case, .peer = &peers[0], .id = id };
        for ([_][]const u8{ earlier, try case.path("sessions") }) |root| {
            const files = try shared.files(try core.transcript.sessionDir(case.arena(), .{ .path = root }, cwd, core.session_id.SessionId.fromSlice(id).?));
            try std.testing.expectEqualStrings(line, files[0]);
            try std.testing.expectEqualStrings(SAVED_META, files[1]);
        }
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, abandoned, .{}));
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, unfinished, .{});
    try holder.quit();
    const after: Shared = .{ .case = &case, .peer = &peers[1], .id = ids[0] };
    _ = try after.object(try peers[1].shared(.migrate_sessions, request));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, unfinished, .{}));
    const listed = try after.object(try peers[1].shared(.list_sessions, .{ .cwd = cwd }));
    try std.testing.expectEqual(@as(usize, SESSIONS + 1), listed.get("sessions").?.array.items.len);
    for (&peers) |*peer| try peer.quit();
}

test "L2 session peers: two processes that open one session saved under the old directory name at once leave one copy that is written, and only one of them has it" {
    if (builtin.os.tag != .windows) {
        std.debug.print("skipped: the CLI and AgentCore resolve the working directory to its real path first, so only Windows has sessions under such a directory name\n", .{});
        return error.SkipZigTest;
    }
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const sessions = try case.path("sessions");
    const spelled = try case.path("work");
    const old_name = core.transcript.hashCwd(spelled);
    const names = try core.transcript.sessionCwdHashes(case.arena(), spelled);
    try std.testing.expect(!std.mem.eql(u8, &old_name, &names.canonical));
    try std.testing.expect(for (names.legacySlice()) |name| {
        if (std.mem.eql(u8, &old_name, &name)) break true;
    } else false);
    var server = try harness.MockServer.startCassette(&.{reply("said once")}, 0);
    defer server.stop();
    const url = try server.urlOwned(case.arena());
    const lock_path = try std.fmt.allocPrintSentinel(case.arena(), "{s}/{s}", .{ sessions, core.session_migrate.MIGRATION_LOCK_NAME }, 0);

    for ([_][]const u8{ "5e551011aaaabbbbccccde01", "5e551011aaaabbbbccccde02", "5e551011aaaabbbbccccde03" }) |id| {
        const sid = core.session_id.SessionId.fromSlice(id).?;
        const old_dir = try core.transcript.sessionDirForHash(case.arena(), .{ .path = sessions }, &old_name, sid);
        const new_dir = try core.transcript.sessionDir(case.arena(), .{ .path = sessions }, spelled, sid);
        try std.testing.expect(!std.mem.eql(u8, old_dir, new_dir));
        try saveSession(old_dir, SAVED_LINE);

        const lock = pfs.open(lock_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
        try std.testing.expect(lock >= 0);
        var held = true;
        defer if (held) pfs.close(lock);
        try pfs.tryLockExclusive(lock);
        var peers: [2]Peer = undefined;
        var started: usize = 0;
        defer for (peers[0..started]) |*peer| peer.deinit();
        for (&peers, [_][]const u8{ "state-a", "state-b" }, [_][]const u8{ "metacodes", "metawork" }) |*peer, state, product| {
            peer.* = try Peer.start(case.arena());
            started += 1;
            var request = try case.open(state, product, url, .{ .saved = id });
            request.workspace = spelled;
            try peer.beginOpen(request);
        }
        platform.sync.sleepMs(300);
        pfs.close(lock);
        held = false;

        var owner: ?*Peer = null;
        for (&peers) |*peer| switch (try peer.finishOpen()) {
            .opened => {
                try std.testing.expect(owner == null);
                owner = peer;
            },
            .refused => |refusal| try std.testing.expectEqual(wire.STATUS_LOGICAL_SESSION_CONFLICT, refusal.status),
        };
        const writes = owner orelse return error.NobodyOpenedTheSession;
        try writes.run("said by the owner");
        try std.testing.expectEqual(wire.STATUS_OK, (try writes.settle()).status);
        const shared: Shared = .{ .case = &case, .peer = writes, .id = id };
        try std.testing.expectEqualStrings(SAVED_LINE, (try shared.files(old_dir))[0]);
        const written = (try shared.files(new_dir))[0];
        try std.testing.expect(std.mem.startsWith(u8, written, SAVED_LINE));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, "said by the owner"));
        for (&peers) |*peer| try peer.quit();
    }
    std.debug.print("ran on Windows: two processes open one session under the old directory name\n", .{});
}

const Cli = struct {
    exe: []const u8,
    released: bool,

    fn all(arena: std.mem.Allocator) ![]const Cli {
        var clis: std.ArrayList(Cli) = .empty;
        const installed = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.NoInstalledCli;
        try clis.append(arena, .{ .exe = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, std.mem.span(installed), arena), .released = false });
        if (std.c.getenv(RELEASED_CLIS_VARIABLE)) |listed| {
            var paths = std.mem.tokenizeScalar(u8, std.mem.span(listed), std.fs.path.delimiter);
            while (paths.next()) |exe| try clis.append(arena, .{ .exe = try arena.dupe(u8, exe), .released = true });
        }
        return clis.items;
    }

    fn environment(case: *Case) !std.process.Environ.Map {
        const arena = case.arena();
        var map: std.process.Environ.Map = .init(arena);
        for ([_][]const u8{ "PATH", "SystemRoot", "SYSTEMROOT", "windir", "ComSpec", "TEMP", "TMP" }) |name| {
            if (std.c.getenv(try arena.dupeZ(u8, name))) |value| try map.put(name, std.mem.span(value));
        }
        const home = try case.path("home");
        for ([_][]const u8{ "HOME", "USERPROFILE" }) |name| try map.put(name, home);
        try map.put("METASK_API_KEY", "test-key");
        try map.put("METACODES_KG_AUTOSTART", "0");
        try map.put("METACODES_JEV_URL", "off");
        try map.put("METACODES_NO_PROBE", "1");
        return map;
    }

    fn arguments(self: Cli, case: *Case, extra: []const []const u8) ![]const []const u8 {
        const fixed = [_][]const u8{ self.exe, "--state-dir", try case.path("state-b"), "--sessions-dir", try case.path("sessions") };
        return std.mem.concat(case.arena(), []const u8, &.{ &fixed, extra });
    }

    fn print(self: Cli, case: *Case, id: []const u8, url: []const u8, prompt: []const u8) !std.process.RunResult {
        const map = try environment(case);
        return std.process.run(case.arena(), std.testing.io, .{
            .argv = try self.arguments(case, &.{ "--session", id, "--model", "test-model", "--base-url", url, "-p", prompt }),
            .environ_map = &map,
            .cwd = .{ .path = try case.path("work") },
            .timeout = .{ .duration = .{ .raw = .fromSeconds(CLI_TIMEOUT_S), .clock = .awake } },
            .create_no_window = true,
        });
    }

    const Service = struct {
        child: process.PipeChild,
        pid: i64,
        running: bool,

        fn stop(self: *Service) !void {
            if (!self.running) return;
            if (builtin.os.tag == .windows) self.child.killGroup() else try std.posix.kill(self.child.proc, .KILL);
            const deadline = core.util_time.nowMs() + RELEASE_TIMEOUT_MS;
            while (self.child.tryWait() == .running) {
                if (core.util_time.nowMs() >= deadline) return error.ServiceStillRunning;
                platform.sync.sleepMs(20);
            }
            self.running = false;
            self.child.closeStdin();
            self.child.closeStdout();
        }
    };

    fn serve(self: Cli, case: *Case, id: []const u8, url: []const u8) !Service {
        const arena = case.arena();
        const log_path = try case.path("serve.log");
        const log_z = try arena.dupeZ(u8, log_path);
        const log = pfs.open(log_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        if (log < 0) return error.LogOpenFailed;
        defer pfs.close(log);
        const words = try self.arguments(case, &.{ "serve", "0", "--web-allow-unauth", "--session", id, "--model", "test-model", "--base-url", url });
        const argv = try arena.allocSentinel(?[*:0]const u8, words.len, null);
        for (words, argv) |word, *slot| slot.* = (try arena.dupeZ(u8, word)).ptr;
        const map = try environment(case);
        var entries: std.ArrayList([:0]const u8) = .empty;
        var variables = map.iterator();
        while (variables.next()) |entry| try entries.append(arena, try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0));
        const child = try process.spawnPipesWith(argv, .{ .env = entries.items, .cwd = try case.path("work"), .stderr_fd = log });
        var service: Service = .{
            .child = child,
            .pid = if (builtin.os.tag == .windows) GetProcessId(child.proc) else child.proc,
            .running = true,
        };
        errdefer service.stop() catch {};
        const deadline = core.util_time.nowMs() + CLI_TIMEOUT_S * std.time.ms_per_s;
        while (true) : (platform.sync.sleepMs(20)) {
            const written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, log_path, arena, .limited(1 << 16));
            if (std.mem.indexOf(u8, written, "metacodes daemon") != null) return service;
            if (core.util_time.nowMs() >= deadline) {
                std.debug.print("{s}\n", .{written});
                return error.ServiceNeverReady;
            }
        }
    }
};

test "L2 session peers: the installed CLI and every released CLI given respect the lock both ways, and recover it after a crash on either side" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const later_fields = "{\"written_by\":\"a later version\"}\n";
    for (try Cli.all(case.arena()), 0..) |cli, index| {
        errdefer std.debug.print("CLI {s}\n", .{cli.exe});
        var server = try harness.MockServer.startCassette(&.{reply("taken over")}, 0);
        defer server.stop();
        const url = try server.urlOwned(case.arena());

        {
            const id = try std.fmt.allocPrint(case.arena(), "5e551011000000000000{x:0>4}", .{index});
            const dir = try case.sessionDir(id);
            var holder = try Peer.start(case.arena());
            defer holder.deinit();
            try std.testing.expectEqual(session_peer.LockAttempt.locked, try holder.lock(.current, dir));
            try holder.annotate(FIELDS_AFTER_0_18_2_READS, later_fields);
            const held = try case.lockFile(dir);

            const refused = try cli.print(&case, id, url, "blocked");
            errdefer std.debug.print("{s}\n", .{refused.stderr});
            try std.testing.expect(refused.term == .exited and refused.term.exited != 0);
            const pid = try std.fmt.allocPrint(case.arena(), "pid {d}", .{holder.pid});
            try std.testing.expect(std.mem.indexOf(u8, refused.stderr, pid) != null);
            try std.testing.expectEqual(@as(usize, 0), server.requestCount());
            try std.testing.expectEqualStrings(held, try case.lockFile(dir));

            try holder.kill();
            try awaitLockFree(dir);
            const taken = try cli.print(&case, id, url, "after the crash");
            errdefer std.debug.print("{s}\n", .{taken.stderr});
            try std.testing.expect(taken.term == .exited and taken.term.exited == 0);
            try std.testing.expectEqual(@as(usize, 1), server.requestCount());
            const left = try case.lockFile(dir);
            try std.testing.expect(std.mem.indexOf(u8, left, "a later version") == null);
            if (cli.released) try std.testing.expectEqual(RECORD_0_18_2_BYTES, left.len);
        }

        {
            const id = try std.fmt.allocPrint(case.arena(), "5e551011000000000001{x:0>4}", .{index});
            const dir = try case.sessionDir(id);
            var service = try cli.serve(&case, id, url);
            defer service.stop() catch |err| std.debug.print("service {d} was not stopped: {s}\n", .{ service.pid, @errorName(err) });
            var contender = try Peer.start(case.arena());
            defer contender.deinit();
            try expectHolderPid(try contender.lock(.current, dir), service.pid);
            var onlooker = try Peer.start(case.arena());
            defer onlooker.deinit();
            try onlooker.look(try case.roots("state-a", "metawork"));
            const shared: Shared = .{ .case = &case, .peer = &onlooker, .id = id };
            const occupancy = (try shared.seen()).get("occupancy").?.object;
            try std.testing.expectEqualStrings("held", occupancy.get("state").?.string);
            try std.testing.expectEqual(service.pid, occupancy.get("pid").?.integer);
            try std.testing.expectEqualStrings("unsupported", occupancy.get("handoff").?.string);
            if (cli.released) {
                try std.testing.expectEqualStrings("unknown", occupancy.get("phase").?.string);
                try std.testing.expect(occupancy.get("product").? == .null);
            }
            try std.testing.expectEqual(wire.STATUS_INVALID_STATE, (try onlooker.shared(.request_handoff, .{ .cwd = try case.path("work"), .session_id = id, .action = "request" })).status);
            try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, try std.fs.path.join(case.arena(), &.{ dir, "handoff.request" }), .{}));
            try service.stop();
            try contender.lockWithin(.current, dir, RELEASE_TIMEOUT_MS);
        }
    }
}

test "L2 session peers: -p says when a turn did not fit on the disk, leaves the session as it was, and the next one goes on from there" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const LIMIT_BLOCKS = "1024";
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const arena = case.arena();
    const long_text = try arena.alloc(u8, 3 << 20);
    @memset(long_text, 'B');
    const long_reply = try std.mem.replaceOwned(u8, arena, reply("LONG"), "LONG", long_text);
    var server = try harness.MockServer.startCassette(&.{ reply("first reply"), long_reply, reply("third reply") }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const id = "5e551011aaaabbbbccccdde3";
    const dir = try case.sessionDir(id);
    const cli = (try Cli.all(arena))[0];
    const map = try Cli.environment(&case);
    const shared: Shared = .{ .case = &case, .peer = undefined, .id = id };

    const first = try cli.print(&case, id, url, "remember cedar");
    try std.testing.expect(first.term == .exited and first.term.exited == 0);
    try std.testing.expect(std.mem.indexOf(u8, first.stderr, "was not saved") == null);
    const saved = try shared.files(dir);

    const reopen = try cli.arguments(&case, &.{ "--resume", id, "--model", "test-model", "--base-url", url, "-p" });
    const limited = [_][]const u8{ "/bin/sh", "-c", "trap '' XFSZ; ulimit -f " ++ LIMIT_BLOCKS ++ "; exec \"$@\"", "sh" };
    const second = try std.process.run(arena, std.testing.io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ &limited, reopen, &.{"which tree?"} }),
        .environ_map = &map,
        .cwd = .{ .path = try case.path("work") },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(CLI_TIMEOUT_S), .clock = .awake } },
        .stdout_limit = .limited(8 << 20),
    });
    errdefer std.debug.print("{s}\n", .{second.stderr});
    try std.testing.expect(second.term == .exited and second.term.exited == 0);
    try std.testing.expect(std.mem.indexOf(u8, second.stdout, long_text) != null);
    try std.testing.expect(std.mem.indexOf(u8, second.stderr, "This turn was not saved in the session. The disk may be full.") != null);
    try std.testing.expectEqualDeep(saved, try shared.files(dir));

    const third = try std.process.run(arena, std.testing.io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ reopen, &.{"and now?"} }),
        .environ_map = &map,
        .cwd = .{ .path = try case.path("work") },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(CLI_TIMEOUT_S), .clock = .awake } },
    });
    try std.testing.expect(third.term == .exited and third.term.exited == 0);
    try std.testing.expect(std.mem.indexOf(u8, third.stderr, "was not saved") == null);
    const request = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    for ([_][]const u8{ "remember cedar", "first reply", "and now?" }) |said| try std.testing.expect(std.mem.indexOf(u8, request, said) != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "which tree?") == null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, try std.fs.path.join(arena, &.{ dir, "transcript.jsonl.corrupt" }), .{}));
}

test "L2 session peers: -p says that the turn is saved when only meta.json could not be written, and the turn is there next time" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const arena = case.arena();
    var server = try harness.MockServer.startCassette(&.{ reply("first reply"), reply("second reply"), reply("third reply") }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const id = "5e551011aaaabbbbccccdde4";
    const dir = try case.sessionDir(id);
    const cli = (try Cli.all(arena))[0];
    const map = try Cli.environment(&case);
    const first = try cli.print(&case, id, url, "remember cedar");
    try std.testing.expect(first.term == .exited and first.term.exited == 0);
    const in_the_way = try std.fs.path.join(arena, &.{ dir, "meta.json.tmp" });
    try std.testing.expectEqual(@as(c_int, 0), pfs.mkdir((try arena.dupeZ(u8, in_the_way)).ptr, 0o700));

    for ([_][]const u8{ "which tree?", "and now?" }, [_]bool{ true, false }) |prompt, blocked| {
        const next = try std.process.run(arena, std.testing.io, .{
            .argv = try cli.arguments(&case, &.{ "--resume", id, "--model", "test-model", "--base-url", url, "-p", prompt }),
            .environ_map = &map,
            .cwd = .{ .path = try case.path("work") },
            .timeout = .{ .duration = .{ .raw = .fromSeconds(CLI_TIMEOUT_S), .clock = .awake } },
            .create_no_window = true,
        });
        errdefer std.debug.print("{s}\n", .{next.stderr});
        try std.testing.expect(next.term == .exited and next.term.exited == 0);
        try std.testing.expectEqual(blocked, std.mem.indexOf(u8, next.stderr, "This turn is saved in the session.") != null);
        try std.testing.expect(std.mem.indexOf(u8, next.stderr, "was not saved") == null);
        if (blocked) try std.Io.Dir.cwd().deleteDir(std.testing.io, in_the_way);
    }
    const request = (server.lastRequest() orelse return error.NoRequestCaptured).body();
    for ([_][]const u8{ "remember cedar", "which tree?", "second reply", "and now?" }) |said| {
        const at = std.mem.indexOf(u8, request, said) orelse return error.TurnMissing;
        try std.testing.expect(std.mem.indexOfPos(u8, request, at + said.len, said) == null);
    }
}

fn readToolUseSse(arena: std.mem.Allocator, tool_use_id: []const u8, file_path: []const u8) ![]u8 {
    const normalized = try arena.dupe(u8, file_path);
    _ = harness.normalizeSlashes(normalized);
    return std.fmt.allocPrint(
        arena,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"m_tool\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{{\"input_tokens\":5,\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"Read\",\"input\":{{}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{{\\\"file_path\\\":\\\"{s}\\\"}}\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":2}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{ tool_use_id, normalized },
    );
}

fn bashToolUseSse(arena: std.mem.Allocator, tool_use_id: []const u8, command: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        arena,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"m_bash\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{{\"input_tokens\":5,\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"Bash\",\"input\":{{}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{{\\\"command\\\":\\\"{s}\\\"}}\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":2}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{ tool_use_id, command },
    );
}

fn spawnCliPrint(cli: Cli, case: *Case, id: []const u8, url: []const u8, prompt: []const u8) !process.PipeChild {
    const arena = case.arena();
    const words = try cli.arguments(case, &.{ "--session", id, "--permission", "bypassPermissions", "--model", "test-model", "--base-url", url, "-p", prompt });
    const argv = try arena.allocSentinel(?[*:0]const u8, words.len, null);
    for (words, argv) |word, *slot| slot.* = (try arena.dupeZ(u8, word)).ptr;
    const map = try Cli.environment(case);
    var entries: std.ArrayList([:0]const u8) = .empty;
    var variables = map.iterator();
    while (variables.next()) |entry| try entries.append(arena, try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0));
    return process.spawnPipesWith(argv, .{ .env = entries.items, .cwd = try case.path("work") });
}

fn killAndReapPipeChild(child: *process.PipeChild) !void {
    try std.posix.kill(child.proc, .KILL);
    const deadline = core.util_time.nowMs() + RELEASE_TIMEOUT_MS;
    while (child.tryWait() == .running) {
        if (core.util_time.nowMs() >= deadline) return error.ServiceStillRunning;
        platform.sync.sleepMs(20);
    }
    child.closeStdin();
    child.closeStdout();
}

test "L2 session peers: mid-Run step-flushes keep occupancy busy(run), refuse handoff, serve readable history, and enforce confirm_synced" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const arena = case.arena();
    const note_path = try case.path("work/note.txt");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = note_path, .data = "STEP-FLUSH-SHARED-FACT\n" });

    const read_sse = try readToolUseSse(arena, "tu_shared_1", note_path);
    var server = try harness.MockServer.startCassette(&.{ read_sse, reply("final shared answer") }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const id = "5e551011aaaabbbbccccdde5";

    var terminal = try Peer.start(arena);
    defer terminal.deinit();
    var desktop = try Peer.start(arena);
    defer desktop.deinit();
    const from_desktop: Shared = .{ .case = &case, .peer = &desktop, .id = id };
    const from_terminal: Shared = .{ .case = &case, .peer = &terminal, .id = id };
    try desktop.look(try case.roots("state-b", "metawork"));
    try std.testing.expectEqual(session_peer.OpenAttempt.opened, try terminal.open(try case.open("state-a", "metacodes", url, .{ .new = id })));
    try std.testing.expect((try from_terminal.object(try terminal.handoff(.{ .action = "poll" }))).get("request").? == .null);

    server.gateResponseAt(1);
    try terminal.run("read note.txt for shared test");
    try server.waitUntilResponseGated();

    const mid_seen = try from_desktop.seen();
    const mid_occ = mid_seen.get("occupancy").?.object;
    try std.testing.expectEqualStrings("held", mid_occ.get("state").?.string);
    try std.testing.expectEqualStrings("metacodes", mid_occ.get("product").?.string);
    try std.testing.expectEqual(terminal.pid, mid_occ.get("pid").?.integer);
    try std.testing.expectEqualStrings("busy", mid_occ.get("phase").?.string);
    try std.testing.expectEqualStrings("run", mid_occ.get("busy_reason").?.string);
    try std.testing.expectEqual(@as(i64, 3), mid_seen.get("message_count").?.integer);

    const ask = .{ .cwd = try case.path("work"), .session_id = id, .action = "request" };
    try std.testing.expectEqual(wire.STATUS_BUSY, (try desktop.shared(.request_handoff, ask)).status);

    const mid_page = try from_desktop.object(try desktop.shared(.read_messages, .{ .cwd = try case.path("work"), .session_id = id }));
    try std.testing.expectEqual(@as(i64, 3), mid_page.get("total").?.integer);
    const mid_content_id = mid_page.get("content_id").?.string;

    server.releaseGatedResponse();
    try std.testing.expectEqual(wire.STOP_END_TURN, (try terminal.settle()).stop_reason);

    const end_seen = try from_desktop.seen();
    try std.testing.expectEqualStrings("idle", end_seen.get("occupancy").?.object.get("phase").?.string);
    try std.testing.expectEqual(@as(i64, 4), end_seen.get("message_count").?.integer);

    const request_id = (try from_desktop.object(try desktop.shared(.request_handoff, ask))).get("request_id").?.string;
    const ready = try from_terminal.object(try terminal.handoff(.{ .action = "prepare_yield", .request_id = request_id }));
    try std.testing.expect(ready.get("ready").?.bool);
    try terminal.close();

    var reopen = try case.open("state-b", "metawork", url, .{ .saved = id });
    reopen.sync_gate = true;
    try desktop.openWithin(reopen, wire.STATUS_LOGICAL_SESSION_CONFLICT, RELEASE_TIMEOUT_MS);

    const stale = try from_desktop.object(try desktop.handoff(.{ .action = "confirm_synced", .content_id = mid_content_id }));
    try std.testing.expect(!stale.get("synced").?.bool);
    try std.testing.expectEqualStrings("changed_elsewhere", stale.get("reason").?.string);

    const final_content_id = try from_desktop.contentId();
    try std.testing.expect(!std.mem.eql(u8, mid_content_id, final_content_id));
    const confirmed = try from_desktop.object(try desktop.handoff(.{ .action = "confirm_synced", .content_id = final_content_id }));
    try std.testing.expect(confirmed.get("synced").?.bool);
    try desktop.quit();
}

test "L2 session peers: -p mid-Run step-flush disk-full lets multi-step Run finish and warns only once" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const LIMIT_BLOCKS = "1024";
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const arena = case.arena();
    const note_path = try case.path("work/note.txt");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = note_path, .data = "DISK-FULL-NOTE\n" });

    const filler = try arena.alloc(u8, 480 * 1024);
    @memset(filler, 'F');
    const first_reply = try std.mem.replaceOwned(u8, arena, reply("FILLER"), "FILLER", filler);
    const read_sse = try readToolUseSse(arena, "tu_nospace_1", note_path);
    var server = try harness.MockServer.startCassette(&.{ first_reply, read_sse, reply("final answer after full disk") }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const id = "5e551011aaaabbbbccccdde6";
    const cli = (try Cli.all(arena))[0];
    const map = try Cli.environment(&case);

    const first = try cli.print(&case, id, url, "seed nearly full transcript");
    try std.testing.expect(first.term == .exited and first.term.exited == 0);
    try std.testing.expect(std.mem.indexOf(u8, first.stderr, "was not saved") == null);

    const big_prompt = try arena.alloc(u8, 60 * 1024);
    @memset(big_prompt, 'Q');
    const reopen = try cli.arguments(&case, &.{ "--resume", id, "--permission", "bypassPermissions", "--model", "test-model", "--base-url", url, "-p" });
    const limited = [_][]const u8{ "/bin/sh", "-c", "trap '' XFSZ; ulimit -f " ++ LIMIT_BLOCKS ++ "; exec \"$@\"", "sh" };
    const second = try std.process.run(arena, std.testing.io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ &limited, reopen, &.{big_prompt} }),
        .environ_map = &map,
        .cwd = .{ .path = try case.path("work") },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(CLI_TIMEOUT_S), .clock = .awake } },
        .stdout_limit = .limited(2 << 20),
    });
    errdefer std.debug.print("{s}\n", .{second.stderr});
    try std.testing.expect(second.term == .exited and second.term.exited == 0);
    try std.testing.expect(std.mem.indexOf(u8, second.stdout, "final answer after full disk") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, second.stderr, "This turn was not saved in the session. The disk may be full."));
}

test "L2 session peers: real SIGKILL mid-Run preserves completed steps and resumes cleanly on next prompt" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const arena = case.arena();
    const cli = (try Cli.all(arena))[0];
    const map = try Cli.environment(&case);

    {
        const note_path = try case.path("work/note.txt");
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = note_path, .data = "SIGKILL-DURABLE-FACT-1795\n" });
        const read_sse = try readToolUseSse(arena, "tu_sigkill_read", note_path);
        var server = try harness.MockServer.startCassette(&.{ read_sse, reply("never delivered"), reply("resumed cleanly") }, 0);
        defer server.stop();
        const url = try server.urlOwned(arena);
        const id = "5e551011aaaabbbbccccdde7";
        const dir = try case.sessionDir(id);

        server.gateResponseAt(1);
        var child = try spawnCliPrint(cli, &case, id, url, "read note.txt before kill");
        var child_alive = true;
        defer if (child_alive) {
            server.releaseGatedResponse();
            killAndReapPipeChild(&child) catch {};
        };

        try server.waitUntilResponseGated();
        try killAndReapPipeChild(&child);
        child_alive = false;
        server.releaseGatedResponse();
        try awaitLockFree(dir);

        const saved_lines = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(arena, &.{ dir, "transcript.jsonl" }), arena, .limited(1 << 20));
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, saved_lines, "\n"));
        try std.testing.expect(std.mem.indexOf(u8, saved_lines, "read note.txt before kill") != null);
        try std.testing.expect(std.mem.indexOf(u8, saved_lines, "tu_sigkill_read") != null);
        try std.testing.expect(std.mem.indexOf(u8, saved_lines, "SIGKILL-DURABLE-FACT-1795") != null);

        const resumed = try std.process.run(arena, std.testing.io, .{
            .argv = try cli.arguments(&case, &.{ "--resume", id, "--permission", "bypassPermissions", "--model", "test-model", "--base-url", url, "-p", "what fact did you read?" }),
            .environ_map = &map,
            .cwd = .{ .path = try case.path("work") },
            .timeout = .{ .duration = .{ .raw = .fromSeconds(CLI_TIMEOUT_S), .clock = .awake } },
        });
        errdefer std.debug.print("{s}\n", .{resumed.stderr});
        try std.testing.expect(resumed.term == .exited and resumed.term.exited == 0);
        try std.testing.expect(std.mem.indexOf(u8, resumed.stdout, "resumed cleanly") != null);
        const last_req = (server.lastRequest() orelse return error.NoRequestCaptured).body();
        try std.testing.expect(std.mem.indexOf(u8, last_req, "read note.txt before kill") != null);
        try std.testing.expect(std.mem.indexOf(u8, last_req, "SIGKILL-DURABLE-FACT-1795") != null);
        try std.testing.expect(std.mem.indexOf(u8, last_req, "what fact did you read?") != null);
    }

    {
        const pid_path = try case.path("work/bash.pid");
        const ran_path = try case.path("work/ran.log");
        const bash_sse = try bashToolUseSse(arena, "tu_sigkill_bash", "echo $$ > bash.pid; echo once >> ran.log; sleep 30");
        var server = try harness.MockServer.startCassette(&.{ bash_sse, reply("resumed after tool kill") }, 0);
        defer server.stop();
        const url = try server.urlOwned(arena);
        const id = "5e551011aaaabbbbccccdde8";
        const dir = try case.sessionDir(id);

        var child = try spawnCliPrint(cli, &case, id, url, "run slow bash tool");
        var child_alive = true;
        defer if (child_alive) killAndReapPipeChild(&child) catch {};
        defer {
            if (std.Io.Dir.cwd().readFileAlloc(std.testing.io, pid_path, arena, .limited(64))) |pid_raw| {
                if (std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, pid_raw, " \t\r\n"), 10)) |bash_pid| {
                    std.posix.kill(-bash_pid, .KILL) catch std.posix.kill(bash_pid, .KILL) catch {};
                } else |_| {}
            } else |_| {}
        }

        const deadline = core.util_time.nowMs() + RELEASE_TIMEOUT_MS;
        while (true) {
            if (std.Io.Dir.cwd().readFileAlloc(std.testing.io, ran_path, arena, .limited(1024))) |ran_data| {
                if (std.mem.indexOf(u8, ran_data, "once") != null) break;
            } else |_| {}
            if (core.util_time.nowMs() >= deadline) return error.ToolNeverStarted;
            platform.sync.sleepMs(20);
        }

        try killAndReapPipeChild(&child);
        child_alive = false;
        try awaitLockFree(dir);

        const saved_lines = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(arena, &.{ dir, "transcript.jsonl" }), arena, .limited(1 << 20));
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, saved_lines, "\n"));
        try std.testing.expect(std.mem.indexOf(u8, saved_lines, "tu_sigkill_bash") != null);

        const resumed = try std.process.run(arena, std.testing.io, .{
            .argv = try cli.arguments(&case, &.{ "--resume", id, "--permission", "bypassPermissions", "--model", "test-model", "--base-url", url, "-p", "skip interrupted tool and reply ok" }),
            .environ_map = &map,
            .cwd = .{ .path = try case.path("work") },
            .timeout = .{ .duration = .{ .raw = .fromSeconds(CLI_TIMEOUT_S), .clock = .awake } },
        });
        errdefer std.debug.print("{s}\n", .{resumed.stderr});
        try std.testing.expect(resumed.term == .exited and resumed.term.exited == 0);
        try std.testing.expect(std.mem.indexOf(u8, resumed.stdout, "resumed after tool kill") != null);
        const last_req = (server.lastRequest() orelse return error.NoRequestCaptured).body();
        try std.testing.expect(std.mem.indexOf(u8, last_req, "tu_sigkill_bash") != null);
        try std.testing.expect(std.mem.indexOf(u8, last_req, "tool_result") != null);
        try std.testing.expect(std.mem.indexOf(u8, last_req, "skip interrupted tool and reply ok") != null);
        const ran_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, ran_path, arena, .limited(1024));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ran_after, "once"));
    }
}
