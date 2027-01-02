const std = @import("std");
const abi = @import("agentcore-abi");
const sdk = @import("agentcore-sdk");
const core = @import("test_core");
const platform = @import("platform");
const protocol = @import("session_peer_protocol.zig");
const released_0_18_2 = @import("session_lock_0_18_2.zig");

const pfs = platform.fs;
const wire = sdk.types;

comptime {
    _ = abi;
}

const STDIN: pfs.Fd = 0;
const STDOUT: pfs.Fd = 1;

const HeldLock = union(enum) {
    current: core.session_lock.SessionLock,
    released_0_18_2: released_0_18_2.SessionLock,

    fn fd(self: *const HeldLock) pfs.Fd {
        return switch (self.*) {
            inline else => |*lock| lock.fd,
        };
    }

    fn release(self: *HeldLock) void {
        switch (self.*) {
            inline else => |*lock| lock.release(),
        }
    }
};

const Run = struct {
    api: sdk.Api,
    session: *wire.SessionHandle,
    id: u64,
    text: []u8,
    result: wire.RunResultV1,
    diagnostic: wire.OwnedBytesV1,
    status: u32,
    done: std.atomic.Value(bool),
    thread: std.Thread,

    fn work(self: *Run) void {
        var input = std.mem.zeroes(wire.RunInputV1);
        input.struct_size = @sizeOf(wire.RunInputV1);
        input.kind_code = wire.RUN_INPUT_TEXT;
        input.text = sdk.bytesView(self.text);
        var options = std.mem.zeroes(wire.RunOptionsV1);
        options.struct_size = @sizeOf(wire.RunOptionsV1);
        options.max_turns = 4;
        self.status = self.api.session().runInput()(self.session, self.id, &input, &options, &self.result, &self.diagnostic);
        self.done.store(true, .release);
    }
};

const TOOLS = [_]wire.BytesViewV1{ sdk.bytesView("Bash"), sdk.bytesView("Read"), sdk.bytesView("Agent") };

const Hosted = struct {
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    session: ?*wire.SessionHandle = null,
};

const Peer = struct {
    gpa: std.mem.Allocator,
    lock: ?HeldLock = null,
    hosted: ?Hosted = null,
    run: ?*Run = null,
    runs_started: u64 = 0,
    runs_finished: u64 = 0,

    fn handle(self: *Peer, arena: std.mem.Allocator, command: protocol.Command) !protocol.Reply {
        return switch (command) {
            .lock => |request| self.takeLock(request.implementation, request.dir),
            .annotate => |request| self.annotate(request.at, request.bytes),
            .unlock => blk: {
                if (self.lock) |*held| held.release() else return error.NoLock;
                self.lock = null;
                break :blk .unlocked;
            },
            .look => |roots| blk: {
                if (self.hosted != null) return error.AlreadyOpen;
                self.hosted = try host(roots);
                break :blk .looking;
            },
            .shared => |request| self.shared(arena, request.call, request.request),
            .handoff => |request| blk: {
                const hosted = self.hosted orelse return error.NoSession;
                break :blk answer(arena, hosted.api, hosted.api.sessionControl().handoff().?, hosted.session orelse return error.NoSession, request.request);
            },
            .open => |request| self.open(arena, request),
            .run => |request| self.start(request.text),
            .settle => self.settle(arena),
            .close => blk: {
                try self.close();
                break :blk .closed;
            },
            .report => .{ .report = .{
                .phase = if (self.hosted == null or self.hosted.?.session == null) .closed else if (self.run) |run| (if (run.done.load(.acquire)) .idle else .running) else .idle,
                .holds_lock = self.lock != null,
                .runs_finished = self.runs_finished,
            } },
            .quit => unreachable,
        };
    }

    fn takeLock(self: *Peer, implementation: protocol.LockImplementation, dir: []const u8) !protocol.Reply {
        if (self.lock != null) return error.AlreadyHoldsLock;
        switch (implementation) {
            .current => {
                var holder: core.session_lock.LockHolder = .none;
                const held = core.session_lock.SessionLock.acquireWithHolder(dir, &holder) catch |err| {
                    if (err != error.SessionAlreadyOpen) return err;
                    return .{ .lock_refused = describe(holder) };
                };
                self.lock = .{ .current = held };
            },
            .released_0_18_2 => {
                var holder: released_0_18_2.LockHolder = .none;
                const held = released_0_18_2.SessionLock.acquireWithHolder(dir, &holder) catch |err| {
                    if (err != error.SessionAlreadyOpen) return err;
                    return .{ .lock_refused = describe(holder) };
                };
                self.lock = .{ .released_0_18_2 = held };
            },
        }
        return .locked;
    }

    fn describe(holder: anytype) protocol.Holder {
        return switch (holder) {
            .none => .none,
            .unknown => .unknown,
            .process => |owner| .{ .process = .{ .pid = owner.pid } },
        };
    }

    fn annotate(self: *Peer, at: u64, bytes: []const u8) !protocol.Reply {
        const fd = if (self.lock) |*held| held.fd() else return error.NoLock;
        const size = (try pfs.fileInfo(fd)).size;
        if (size > at) try pfs.setSize(fd, at);
        if (pfs.lseek(fd, 0, .end) < 0) return error.SeekFailed;
        var left = at -| size;
        while (left > 0) : (left -= 1) if (!pfs.writeAll(fd, " ")) return error.WriteFailed;
        if (!pfs.writeAll(fd, bytes)) return error.WriteFailed;
        return .annotated;
    }

    fn open(self: *Peer, arena: std.mem.Allocator, request: protocol.Open) !protocol.Reply {
        const looking = self.hosted != null;
        if (looking and self.hosted.?.session != null) return error.AlreadyOpen;
        if (!looking) self.hosted = try host(request.roots);
        const api = self.hosted.?.api;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer api.bufferRelease()(&diagnostic);

        var host_config = std.mem.zeroes(wire.SessionHostConfigV1);
        host_config.struct_size = @sizeOf(wire.SessionHostConfigV1);
        host_config.provider_kind_code = wire.PROVIDER_ANTHROPIC;
        host_config.permission_mode_code = wire.PERMISSION_FULL_ACCESS;
        host_config.shell_policy_code = wire.SHELL_UNRESTRICTED;
        host_config.api_key = sdk.bytesView("test-key");
        host_config.base_url = sdk.bytesView(request.base_url);
        host_config.workspace_root = sdk.bytesView(request.workspace);
        host_config.workspace_home = sdk.bytesView(request.home);
        if (request.roots.tools) {
            host_config.allowed_tools = &TOOLS;
            host_config.allowed_tool_count = TOOLS.len;
        }
        var config = std.mem.zeroes(wire.SessionCreateConfigV1);
        config.struct_size = @sizeOf(wire.SessionCreateConfigV1);
        config.host = &host_config;
        config.sync_gate_code = if (request.sync_gate) wire.SYNC_GATE_ON else wire.SYNC_GATE_OFF;
        config.model = sdk.bytesView(request.model);
        config.persist_transcript = 1;
        switch (request.session) {
            .new => |id| config.new_session_id = sdk.bytesView(id),
            .saved => |id| config.saved_session_id = sdk.bytesView(id),
        }
        var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
        callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
        callbacks.on_event = ignoreEvent;
        var session: ?*wire.SessionHandle = null;
        const status = api.session().create()(self.hosted.?.runtime, &config, &callbacks, &session, &diagnostic);
        if (status != wire.STATUS_OK) {
            const text = try copy(arena, &diagnostic);
            if (!looking) {
                destroyRuntime(api, self.hosted.?.runtime);
                self.hosted = null;
            }
            return .{ .open_refused = .{ .status = status, .diagnostic = text } };
        }
        self.hosted.?.session = session.?;
        return .opened;
    }

    fn host(roots: protocol.Roots) !Hosted {
        const api = try sdk.Api.discover();
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(roots.state_dir);
        settings.sessions_dir = sdk.bytesView(roots.sessions_dir);
        settings.writer_product = sdk.bytesView(roots.product);
        var config = std.mem.zeroes(wire.RuntimeConfigV1);
        config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        config.settings = &settings;
        if (roots.tools) {
            config.builtin_tools = &TOOLS;
            config.builtin_tool_count = TOOLS.len;
        }
        var runtime: ?*wire.RuntimeHandle = null;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer api.bufferRelease()(&diagnostic);
        if (api.runtime().create()(&config, null, &runtime, &diagnostic) != wire.STATUS_OK) return error.RuntimeRefused;
        return .{ .api = api, .runtime = runtime.? };
    }

    fn shared(self: *Peer, arena: std.mem.Allocator, call: protocol.SharedCall, request: []const u8) !protocol.Reply {
        const hosted = self.hosted orelse return error.NoRuntime;
        const transcript = hosted.api.transcript();
        return answer(arena, hosted.api, switch (call) {
            .session_occupancy => transcript.sessionOccupancy(),
            .request_handoff => transcript.requestHandoff(),
            .read_messages => transcript.readMessages(),
            .list_sessions => transcript.listSessions(),
            .rename_session => transcript.renameSession(),
            .set_archived => transcript.setArchived(),
            .migrate_sessions => transcript.migrateSessions(),
        }, hosted.runtime, request);
    }

    fn answer(arena: std.mem.Allocator, api: sdk.Api, call: anytype, handle_value: anytype, request: []const u8) !protocol.Reply {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer api.bufferRelease()(&out);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer api.bufferRelease()(&diagnostic);
        const status = call(handle_value, sdk.bytesView(request), &out, &diagnostic);
        return .{ .answered = .{ .status = status, .json = try copy(arena, &out) } };
    }

    fn ignoreEvent(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1) callconv(.c) u32 {
        return wire.EVENT_CONTINUE;
    }

    fn destroyRuntime(api: sdk.Api, runtime: *wire.RuntimeHandle) void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer api.bufferRelease()(&diagnostic);
        std.debug.assert(api.runtime().destroy()(runtime, &diagnostic) == wire.STATUS_OK);
    }

    fn copy(arena: std.mem.Allocator, bytes: *const wire.OwnedBytesV1) ![]const u8 {
        const ptr = bytes.ptr orelse return "";
        return arena.dupe(u8, ptr[0..@intCast(bytes.len)]);
    }

    fn start(self: *Peer, text: []const u8) !protocol.Reply {
        const hosted = self.hosted orelse return error.NoSession;
        if (self.run != null) return error.RunNotSettled;
        const run = try self.gpa.create(Run);
        errdefer self.gpa.destroy(run);
        const owned = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(owned);
        run.* = .{
            .api = hosted.api,
            .session = hosted.session orelse return error.NoSession,
            .id = self.runs_started + 1,
            .text = owned,
            .result = std.mem.zeroes(wire.RunResultV1),
            .diagnostic = std.mem.zeroes(wire.OwnedBytesV1),
            .status = wire.STATUS_OK,
            .done = .init(false),
            .thread = undefined,
        };
        run.thread = try platform.thread.spawn(.full, Run.work, .{run});
        self.runs_started += 1;
        self.run = run;
        return .started;
    }

    fn settle(self: *Peer, arena: std.mem.Allocator) !protocol.Reply {
        const run = self.run orelse return error.NoRun;
        run.thread.join();
        self.run = null;
        self.runs_finished += 1;
        defer {
            run.api.bufferRelease()(&run.diagnostic);
            self.gpa.free(run.text);
            self.gpa.destroy(run);
        }
        return .{ .settled = .{
            .status = run.status,
            .stop_reason = run.result.stop_reason_code,
            .diagnostic = try copy(arena, &run.diagnostic),
        } };
    }

    fn close(self: *Peer) !void {
        const hosted = self.hosted orelse return error.NoSession;
        if (self.run != null) return error.RunNotSettled;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer hosted.api.bufferRelease()(&diagnostic);
        if (hosted.session) |session| if (hosted.api.session().destroy()(session, &diagnostic) != wire.STATUS_OK) return error.SessionNotDestroyed;
        destroyRuntime(hosted.api, hosted.runtime);
        self.hosted = null;
    }

    fn quit(self: *Peer, arena: std.mem.Allocator) !void {
        if (self.run != null) _ = try self.settle(arena);
        if (self.hosted != null) try self.close();
        if (self.lock) |*held| held.release();
        self.lock = null;
    }
};

const Lines = struct {
    gpa: std.mem.Allocator,
    buffered: std.ArrayList(u8) = .empty,
    consumed: usize = 0,

    fn next(self: *Lines) !?[]const u8 {
        std.mem.copyForwards(u8, self.buffered.items, self.buffered.items[self.consumed..]);
        self.buffered.shrinkRetainingCapacity(self.buffered.items.len - self.consumed);
        self.consumed = 0;
        while (true) {
            if (std.mem.indexOfScalar(u8, self.buffered.items, '\n')) |end| {
                self.consumed = end + 1;
                return self.buffered.items[0..end];
            }
            if (self.buffered.items.len > protocol.MAX_LINE_BYTES) return error.LineTooLong;
            var chunk: [4096]u8 = undefined;
            const n = pfs.read(STDIN, &chunk);
            if (n < 0) {
                if (pfs.lastErrnoIs(.INTR)) continue;
                return error.ReadFailed;
            }
            if (n == 0) return null;
            try self.buffered.appendSlice(self.gpa, chunk[0..@intCast(n)]);
        }
    }
};

fn send(arena: std.mem.Allocator, reply: protocol.Reply) !void {
    if (!pfs.writeAll(STDOUT, try protocol.encode(arena, reply))) return error.WriteFailed;
}

pub fn main(init: std.process.Init) !void {
    var peer: Peer = .{ .gpa = init.gpa };
    var lines: Lines = .{ .gpa = init.gpa };
    defer lines.buffered.deinit(init.gpa);
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();
    try send(scratch.allocator(), .{ .ready = .{ .pid = platform.process.currentPid() } });
    while (try lines.next()) |line| {
        _ = scratch.reset(.retain_capacity);
        const arena = scratch.allocator();
        const command = try protocol.decode(protocol.Command, arena, line);
        if (command == .quit) return peer.quit(arena);
        try send(arena, peer.handle(arena, command) catch |err| .{ .failed = .{ .step = @tagName(command), .cause = @errorName(err) } });
    }
    platform.terminal.exitProcess(1);
}
