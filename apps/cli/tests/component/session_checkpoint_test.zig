const std = @import("std");
const builtin = @import("builtin");
const cc = @import("cc");
const sdk = @import("agentcore-sdk");
const abi = @import("agentcore-abi");
const harness = @import("harness");
const state_root = @import("metacodes-base").util.state_root;
const files = @import("metacodes-base").util.fs;
const native_goal = @import("metacodes-internal").core.goal;
const transcript = @import("metacodes-internal").core.transcript;
const checkpoint = cc.session_checkpoint;
const Session = cc.abi_session.Session;
const wire = sdk.types;
const a = std.testing.allocator;
const id = "00112233445566778899aabb";

const answer = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const background = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"bg\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_bg\",\"name\":\"Bash\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\\\"sleep 30\\\",\\\"run_in_background\\\":true}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    releases: usize = 0,
    pending: bool = false,

    fn init(self: *Fixture) !void {
        state_root.resetForTest();
        abi.runtime_settings.resetForTest();
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .arena = std.heap.ArenaAllocator.init(a), .root = undefined, .api = undefined, .runtime = undefined };
        errdefer self.tmp.cleanup();
        errdefer self.arena.deinit();
        const scratch = self.arena.allocator();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try scratch.dupe(u8, root_buf[0..try self.tmp.dir.realPath(std.testing.io, &root_buf)]);
        self.api = try sdk.Api.discover();
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(try std.fs.path.join(scratch, &.{ self.root, "state" }));
        var config = std.mem.zeroes(wire.RuntimeConfigV1);
        config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        config.settings = &settings;
        const tools = [_]wire.BytesViewV1{sdk.bytesView("Bash")};
        config.builtin_tools = &tools;
        config.builtin_tool_count = tools.len;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        var runtime: ?*wire.RuntimeHandle = null;
        try std.testing.expectEqual(wire.STATUS_OK, self.api.runtime().create()(&config, null, &runtime, &diagnostic));
        self.runtime = runtime.?;
    }

    fn deinit(self: *Fixture) void {
        std.debug.assert(cc.abi_session.retryDeferredCloses());
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        std.debug.assert(self.api.runtime().destroy()(self.runtime, &diagnostic) == wire.STATUS_OK);
        self.api.bufferRelease()(&diagnostic);
        self.arena.deinit();
        self.tmp.cleanup();
        abi.runtime_settings.resetForTest();
        state_root.resetForTest();
    }

    fn open(self: *Fixture, server: *harness.MockServer, saved: bool) !*Session {
        return self.openWithControls(server, saved, 0);
    }

    fn openWithControls(self: *Fixture, server: *harness.MockServer, saved: bool, controls: u32) !*Session {
        const url = try server.urlOwned(self.arena.allocator());
        const owner = try a.create(Owner);
        owner.* = .{ .fixture = self };
        return Session.open(a, self.api, self.runtime, .{
            .provider_kind_code = wire.PROVIDER_ANTHROPIC,
            .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
            .api_key = "test-key",
            .base_url = url,
            .workspace_root = self.root,
            .workspace_home = self.root,
            .model = "test-model",
            .allowed_tools = &.{"Bash"},
            .new_session_id = if (saved) "" else id,
            .saved_session_id = if (saved) id else "",
            .reload_hooks = false,
            .run_control_flags = controls,
            .callback_flags = wire.CALLBACK_FLAGS_ALL,
        }, .{ .callbacks = .{ .ctx = owner, .on_event = Owner.event, .on_ui_request = Owner.ui, .on_pending_input = Owner.hasPending }, .release = Owner.release });
    }

    fn setGoal(self: *Fixture, session: *wire.SessionHandle, objective: []const u8, budget: u64) !void {
        var request = std.mem.zeroes(wire.GoalSetV1);
        request.struct_size = @sizeOf(wire.GoalSetV1);
        request.objective = sdk.bytesView(objective);
        request.token_budget = budget;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        try std.testing.expectEqual(wire.STATUS_OK, self.api.goal().set()(session, &request, &diagnostic));
    }

    fn finishGoal(self: *Fixture, session: *wire.SessionHandle) !void {
        var request = std.mem.zeroes(wire.GoalUpdateV1);
        request.struct_size = @sizeOf(wire.GoalUpdateV1);
        request.fields = wire.GOAL_FIELD_TOKEN_BUDGET;
        try self.updateGoal(session, &request);
        request.fields = wire.GOAL_FIELD_ACTION;
        request.action_code = wire.GOAL_ACTION_ACTIVATE;
        try self.updateGoal(session, &request);
        request.fields = wire.GOAL_FIELD_OBJECTIVE;
        request.action_code = 0;
        request.objective = sdk.bytesView("final objective");
        try self.updateGoal(session, &request);
    }

    fn updateGoal(self: *Fixture, session: *wire.SessionHandle, request: *const wire.GoalUpdateV1) !void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        try std.testing.expectEqual(wire.STATUS_OK, self.api.goal().update()(session, request, &diagnostic));
    }

    fn goal(self: *Fixture, handle: *wire.SessionHandle) !sdk.protocol.Goal {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&out);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        try std.testing.expectEqual(wire.STATUS_OK, self.api.goal().get()(handle, &out, &diagnostic));
        return (try sdk.protocol.decodeGoalDocument(self.arena.allocator(), out.ptr.?[0..@intCast(out.len)])).goal orelse error.MissingGoal;
    }

    fn restore(self: *Fixture, server: *harness.MockServer, bytes: []const u8, mode: u32) !*wire.SessionHandle {
        return self.restoreWithRecording(server, bytes, mode, false);
    }

    fn restoreRecorded(self: *Fixture, server: *harness.MockServer, bytes: []const u8, mode: u32) !*wire.SessionHandle {
        return self.restoreWithRecording(server, bytes, mode, true);
    }

    fn restoreWithRecording(self: *Fixture, server: *harness.MockServer, bytes: []const u8, mode: u32, record: bool) !*wire.SessionHandle {
        var host = std.mem.zeroes(wire.SessionHostConfigV1);
        host.struct_size = @sizeOf(wire.SessionHostConfigV1);
        host.provider_kind_code = wire.PROVIDER_ANTHROPIC;
        host.permission_mode_code = mode;
        host.shell_policy_code = wire.SHELL_UNRESTRICTED;
        host.api_key = sdk.bytesView("test-key");
        host.base_url = sdk.bytesView(try server.urlOwned(self.arena.allocator()));
        host.workspace_root = sdk.bytesView(self.root);
        host.workspace_home = sdk.bytesView(self.root);
        const tools = [_]wire.BytesViewV1{sdk.bytesView("Bash")};
        host.allowed_tools = &tools;
        host.allowed_tool_count = tools.len;
        var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
        callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
        callbacks.on_event = event;
        var report = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&report);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        var session: ?*wire.SessionHandle = null;
        const status = if (record)
            checkpoint.restorePersisted(self.api, self.runtime, &host, &callbacks, bytes, &session, &report, &diagnostic)
        else
            checkpoint.restore(self.api, self.runtime, &host, &callbacks, bytes, &session, &report, &diagnostic);
        if (status != wire.STATUS_OK and diagnostic.ptr != null) std.debug.print("restore refused: {s}\n", .{diagnostic.ptr.?[0..@intCast(diagnostic.len)]});
        try std.testing.expectEqual(wire.STATUS_OK, status);
        return session.?;
    }

    fn destroy(self: *Fixture, session: *wire.SessionHandle) void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        std.debug.assert(self.api.session().destroy()(session, &diagnostic) == wire.STATUS_OK);
    }

    fn history(self: *Fixture, total: usize, first_input: []const u8) !void {
        for (0..total) |offset| {
            const request = try std.json.Stringify.valueAlloc(self.arena.allocator(), .{ .cwd = self.root, .session_id = id, .offset = offset, .limit = 1 }, .{});
            var out = std.mem.zeroes(wire.OwnedBytesV1);
            defer self.api.bufferRelease()(&out);
            var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
            defer self.api.bufferRelease()(&diagnostic);
            try std.testing.expectEqual(wire.STATUS_OK, self.api.transcript().readMessages()(self.runtime, sdk.bytesView(request), &out, &diagnostic));
            const doc = try std.json.parseFromSliceLeaky(std.json.Value, self.arena.allocator(), out.ptr.?[0..@intCast(out.len)], .{});
            try std.testing.expectEqual(@as(i64, @intCast(total)), doc.object.get("total").?.integer);
            try std.testing.expectEqual(@as(usize, 1), doc.object.get("messages").?.array.items.len);
            if (offset == 0) {
                const message = doc.object.get("messages").?.array.items[0];
                try std.testing.expectEqualStrings("user", message.object.get("role").?.string);
                try std.testing.expectEqualStrings("participant", message.object.get("origin").?.string);
                var matches: usize = 0;
                for (message.object.get("blocks").?.array.items) |block| {
                    if (std.mem.eql(u8, "text", block.object.get("type").?.string) and std.mem.eql(u8, first_input, block.object.get("text").?.string)) matches += 1;
                }
                try std.testing.expectEqual(@as(usize, 1), matches);
            }
        }
    }

    fn deleteSaved(self: *Fixture) !void {
        const request = try std.json.Stringify.valueAlloc(self.arena.allocator(), .{ .cwd = self.root, .session_id = id }, .{});
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&out);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        try std.testing.expectEqual(wire.STATUS_OK, self.api.transcript().deleteSession()(self.runtime, sdk.bytesView(request), &out, &diagnostic));
    }

    fn event(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1) callconv(.c) u32 {
        return wire.EVENT_CONTINUE;
    }
};

const Owner = struct {
    fixture: *Fixture,

    fn event(_: *anyopaque, _: u64, _: *const sdk.CoreEvent, _: []const u8) void {}
    fn ui(_: *anyopaque, _: u64, _: *const sdk.UiRequest, _: std.mem.Allocator) cc.abi_session.UiResult {
        return .unavailable;
    }
    fn hasPending(raw: *anyopaque, _: u64) bool {
        const self: *Owner = @ptrCast(@alignCast(raw));
        return self.fixture.pending;
    }
    fn release(raw: *anyopaque) void {
        const self: *Owner = @ptrCast(@alignCast(raw));
        self.fixture.releases += 1;
        a.destroy(self);
    }
};

fn options() wire.RunOptionsV1 {
    var result = std.mem.zeroes(wire.RunOptionsV1);
    result.struct_size = @sizeOf(wire.RunOptionsV1);
    result.max_turns = 4;
    return result;
}

fn savedFile(session: *Session) !checkpoint.File {
    const directory = try session.sessionDirectory();
    defer a.free(directory);
    return checkpoint.File.init(a, directory);
}

fn charge(fixture: *Fixture, session: *Session) !sdk.protocol.Goal {
    try fixture.setGoal(session.handle.?, "ship it", 0);
    var budget = std.mem.zeroes(wire.GoalUpdateV1);
    budget.struct_size = @sizeOf(wire.GoalUpdateV1);
    budget.fields = wire.GOAL_FIELD_TOKEN_BUDGET;
    budget.token_budget = 10;
    try fixture.updateGoal(session.handle.?, &budget);
    const before = try fixture.goal(session.handle.?);
    const result = try session.runText(1, "do the work", options());
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    const charged = try fixture.goal(session.handle.?);
    try std.testing.expectEqual(@as(u64, 10), charged.tokens_used);
    try std.testing.expectEqual(sdk.protocol.GoalStatus.budget_limited, charged.status);
    try fixture.finishGoal(session.handle.?);
    return before;
}

fn expectFinal(expected_id: []const u8, goal: sdk.protocol.Goal) !void {
    try std.testing.expectEqualStrings(expected_id, goal.id);
    try std.testing.expectEqualStrings("final objective", goal.objective);
    try std.testing.expectEqual(@as(u64, 10), goal.tokens_used);
    try std.testing.expect(goal.token_budget == null);
    try std.testing.expectEqual(sdk.protocol.GoalStatus.active, goal.status);
}

test "L2 product checkpoint: close saves billed goal and raw restore rechecks current Host authority" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    const before = try charge(&fixture, session.?);
    var file = try savedFile(session.?);
    defer file.deinit();
    try session.?.close();
    session = null;
    const bytes = try file.load();
    defer a.free(bytes);
    session = try fixture.open(server, true);
    try expectFinal(before.id, try fixture.goal(session.?.handle.?));
    try session.?.close();
    session = null;
    const restored = try fixture.restore(server, bytes, wire.PERMISSION_DONT_ASK);
    defer fixture.destroy(restored);
    try expectFinal(before.id, try fixture.goal(restored));
    var out = std.mem.zeroes(wire.OwnedBytesV1);
    defer fixture.api.bufferRelease()(&out);
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer fixture.api.bufferRelease()(&diagnostic);
    try std.testing.expectEqual(wire.STATUS_OK, fixture.api.sessionControl().describe()(restored, &out, &diagnostic));
    var description = try sdk.protocol.decodeSessionDescription(a, out.ptr.?[0..@intCast(out.len)]);
    defer description.deinit();
    try std.testing.expectEqualStrings(id, description.value.session_id);
    try std.testing.expectEqual(sdk.protocol.PermissionMode.dont_ask, description.value.permission_mode);
    try fixture.history(2, "do the work");
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    try std.testing.expectEqual(@as(usize, 2), fixture.releases);
}

test "L2 product checkpoint: idle goal changes are saved on immediate close" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    try fixture.setGoal(session.?.handle.?, "final objective", 0);
    const before = try fixture.goal(session.?.handle.?);
    var file = try savedFile(session.?);
    defer file.deinit();
    try session.?.close();
    session = null;
    const bytes = try file.load();
    defer a.free(bytes);
    const restored = try fixture.restore(server, bytes, wire.PERMISSION_DEFAULT);
    defer fixture.destroy(restored);
    const goal = try fixture.goal(restored);
    try std.testing.expectEqualStrings(before.id, goal.id);
    try std.testing.expectEqualStrings("final objective", goal.objective);
    try std.testing.expectEqual(@as(u64, 0), goal.tokens_used);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
}

test "L2 product checkpoint: failed replacement retains the old checkpoint and live owner for retry" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    try fixture.setGoal(session.?.handle.?, "old objective", 0);
    try session.?.appendText("committed input");
    try session.?.saveCheckpoint();
    var file = try savedFile(session.?);
    defer file.deinit();
    const old = try file.load();
    defer a.free(old);
    try fixture.finishGoal(session.?.handle.?);
    try session.?.appendText("retry this input");
    const staged = try std.fmt.allocPrint(a, "{s}.tmp", .{file.path});
    defer a.free(staged);
    try std.Io.Dir.cwd().createDir(std.testing.io, staged, .default_dir);
    try std.testing.expectError(error.CheckpointIo, session.?.close());
    try std.testing.expectEqual(@as(usize, 0), fixture.releases);
    try std.testing.expectEqualStrings("final objective", (try fixture.goal(session.?.handle.?)).objective);
    const unchanged = try file.load();
    defer a.free(unchanged);
    try std.testing.expectEqualSlices(u8, old, unchanged);
    try std.Io.Dir.cwd().deleteDir(std.testing.io, staged);
    try session.?.close();
    session = null;
    try std.testing.expectEqual(@as(usize, 1), fixture.releases);
    const updated = try file.load();
    defer a.free(updated);
    const restored = try fixture.restore(server, updated, wire.PERMISSION_DEFAULT);
    defer fixture.destroy(restored);
    try std.testing.expectEqualStrings("final objective", (try fixture.goal(restored)).objective);
}

test "L2 product checkpoint: background export stays BUSY without stopping work or releasing its owner" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{ background, answer }, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| {
        live.stopBackgroundWork() catch unreachable;
        live.close() catch unreachable;
    };
    fixture.pending = true;
    try fixture.setGoal(session.?.handle.?, "keep the live job", 0);
    _ = try session.?.runText(1, "start background work", options());
    try std.testing.expectError(error.Busy, session.?.saveCheckpoint());
    try std.testing.expectError(error.Busy, session.?.close());
    try std.testing.expectEqual(@as(usize, 0), fixture.releases);
    const jobs = try session.?.readJobs(a);
    defer a.free(jobs);
    try std.testing.expect(std.mem.indexOf(u8, jobs, "running") != null);
    try std.testing.expectEqualStrings("keep the live job", (try fixture.goal(session.?.handle.?)).objective);
    try session.?.stopBackgroundWork();
    try session.?.close();
    session = null;
    try std.testing.expectEqual(@as(usize, 1), fixture.releases);
}

test "L2 product checkpoint: an old library refuses legacy App goals intact rather than replacing them with an empty goal" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    _ = try session.?.runText(1, "legacy history", options());
    const directory = try session.?.sessionDirectory();
    defer a.free(directory);
    try session.?.close();
    session = null;
    var legacy = native_goal.State.init(a);
    defer legacy.deinit();
    try legacy.setNew("legacy objective", null);
    legacy.current.?.tokens_used = 10;
    try legacy.persistToDir(directory);
    var old = fixture.api.raw.session_control.?.*;
    old.struct_size = @offsetOf(wire.SessionControlApiV1, "initialize");
    old.initialize = null;
    old.export_state = null;
    var api = fixture.api.raw.*;
    api.session_control = &old;
    fixture.api = try sdk.Api.validate(&api);
    try std.testing.expectError(error.LegacyGoalImportUnavailable, fixture.open(server, true));
    var unchanged = native_goal.State.init(a);
    defer unchanged.deinit();
    try unchanged.loadFromDir(directory);
    try std.testing.expectEqualStrings(&legacy.current.?.id, &unchanged.current.?.id);
    try std.testing.expectEqual(@as(u64, 10), unchanged.current.?.tokens_used);
    try fixture.history(2, "legacy history");
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2 product checkpoint: a new Session id cannot overwrite a saved idle goal" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    try fixture.setGoal(session.?.handle.?, "keep my identity", 0);
    var file = try savedFile(session.?);
    defer file.deinit();
    try session.?.close();
    session = null;
    const before = try file.load();
    defer a.free(before);
    try std.testing.expectError(error.Refused, fixture.open(server, false));
    const after = try file.load();
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
}

test "L2 product checkpoint: clearing a goal replaces its previous checkpoint" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    try fixture.setGoal(session.?.handle.?, "clear this", 0);
    try session.?.saveCheckpoint();
    var file = try savedFile(session.?);
    defer file.deinit();
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer fixture.api.bufferRelease()(&diagnostic);
    try std.testing.expectEqual(wire.STATUS_OK, fixture.api.goal().clear()(session.?.handle, &diagnostic));
    try session.?.close();
    session = null;
    const bytes = try file.load();
    defer a.free(bytes);
    const restored = try fixture.restore(server, bytes, wire.PERMISSION_DEFAULT);
    defer fixture.destroy(restored);
    var goal = std.mem.zeroes(wire.OwnedBytesV1);
    defer fixture.api.bufferRelease()(&goal);
    try std.testing.expectEqual(wire.STATUS_OK, fixture.api.goal().get()(restored, &goal, &diagnostic));
    try std.testing.expect((try sdk.protocol.decodeGoalDocument(fixture.arena.allocator(), goal.ptr.?[0..@intCast(goal.len)])).goal == null);
}

test "L2 product checkpoint: corrupt bytes refuse reopen without falling back to the transcript" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    const before = try charge(&fixture, session.?);
    var file = try savedFile(session.?);
    defer file.deinit();
    try session.?.close();
    session = null;
    const bytes = try file.load();
    defer a.free(bytes);
    const damaged = try a.dupe(u8, bytes);
    defer a.free(damaged);
    damaged[0] ^= 1;
    try files.writeAtomicPrivate(a, file.path, damaged);
    try std.testing.expectError(error.Refused, fixture.open(server, true));
    try fixture.history(2, "do the work");
    try files.writeAtomicPrivate(a, file.path, bytes);
    session = try fixture.open(server, true);
    try expectFinal(before.id, try fixture.goal(session.?.handle.?));
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2 product checkpoint: deferred destroy refusal retains the checkpoint and owner until retry succeeds" {
    const Gate = @import("../helpers/abi_destroy_gate.zig").Gate;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var gate: Gate = undefined;
    gate.install(fixture.api, wire.STATUS_BUSY);
    defer gate.deinit();
    fixture.api = try gate.api();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer {
        gate.status = wire.STATUS_OK;
        if (session) |live| live.close() catch unreachable;
        std.debug.assert(cc.abi_session.retryDeferredCloses());
    }
    try fixture.setGoal(session.?.handle.?, "keep the owner", 0);
    var file = try savedFile(session.?);
    defer file.deinit();
    try std.testing.expectError(error.Busy, session.?.close());
    try std.testing.expectEqual(@as(usize, 0), fixture.releases);
    session.?.deferClose();
    session = null;
    try std.testing.expect(cc.abi_session.hasDeferredSessionId(fixture.runtime, id));
    gate.status = wire.STATUS_INVALID_STATE;
    try std.testing.expect(!cc.abi_session.retryDeferredCloses());
    try std.testing.expectEqual(@as(usize, 0), fixture.releases);
    gate.status = wire.STATUS_OK;
    try std.testing.expect(cc.abi_session.retryDeferredCloses());
    try std.testing.expect(!cc.abi_session.hasDeferredSessionId(fixture.runtime, id));
    try std.testing.expectEqual(@as(usize, 1), fixture.releases);
    const bytes = try file.load();
    defer a.free(bytes);
    const restored = try fixture.restore(server, bytes, wire.PERMISSION_DEFAULT);
    defer fixture.destroy(restored);
    try std.testing.expectEqualStrings("keep the owner", (try fixture.goal(restored)).objective);
}

test "L2 goal continuation regression: saved Session keeps goal identity usage history and one provider request" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    const before = try charge(&fixture, session.?);
    try session.?.close();
    session = null;
    session = try fixture.open(server, true);
    try expectFinal(before.id, try fixture.goal(session.?.handle.?));
    try fixture.history(2, "do the work");
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2 goal continuation regression: a restored checkpoint continues writing paged transcript history" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{ answer, answer }, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    const before = try charge(&fixture, session.?);
    var file = try savedFile(session.?);
    defer file.deinit();
    try session.?.close();
    session = null;
    const bytes = try file.load();
    defer a.free(bytes);
    const restored = try fixture.restoreRecorded(server, bytes, wire.PERMISSION_DEFAULT);
    defer fixture.destroy(restored);
    try expectFinal(before.id, try fixture.goal(restored));
    var result = std.mem.zeroes(wire.RunResultV1);
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer fixture.api.bufferRelease()(&diagnostic);
    var run_options = options();
    try std.testing.expectEqual(wire.STATUS_OK, fixture.api.session().runText(restored, 2, sdk.bytesView("continue"), &run_options, &result, &diagnostic));
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    const continued_goal = try fixture.goal(restored);
    try std.testing.expectEqualStrings(before.id, continued_goal.id);
    try std.testing.expectEqual(@as(u64, 20), continued_goal.tokens_used);
    try fixture.history(4, "do the work");
}

test "L2 goal continuation regression: legacy App goals import their original identity and billed usage" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    _ = try session.?.runText(1, "legacy history", options());
    const directory = try session.?.sessionDirectory();
    defer a.free(directory);
    try session.?.close();
    session = null;
    var legacy = native_goal.State.init(a);
    defer legacy.deinit();
    try legacy.setNew("final objective", null);
    legacy.current.?.tokens_used = 10;
    try legacy.persistToDir(directory);
    session = try fixture.open(server, true);
    try expectFinal(&legacy.current.?.id, try fixture.goal(session.?.handle.?));
    try fixture.history(2, "legacy history");
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2 product checkpoint: read-only restore leaves paged files unchanged after another Run" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{ answer, answer }, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    const before = try charge(&fixture, session.?);
    var file = try savedFile(session.?);
    defer file.deinit();
    try session.?.close();
    session = null;
    const bytes = try file.load();
    defer a.free(bytes);
    const restored = try fixture.restore(server, bytes, wire.PERMISSION_DEFAULT);
    defer fixture.destroy(restored);
    var result = std.mem.zeroes(wire.RunResultV1);
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer fixture.api.bufferRelease()(&diagnostic);
    var run_options = options();
    try std.testing.expectEqual(wire.STATUS_OK, fixture.api.session().runText(restored, 2, sdk.bytesView("memory only"), &run_options, &result, &diagnostic));
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    const continued = try fixture.goal(restored);
    try std.testing.expectEqualStrings(before.id, continued.id);
    try std.testing.expectEqual(@as(u64, 20), continued.tokens_used);
    try fixture.history(2, "do the work");
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
}

test "L2 product checkpoint: restore refuses unrepresentable current Run controls without changing saved state" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    const before = try charge(&fixture, session.?);
    var file = try savedFile(session.?);
    defer file.deinit();
    try session.?.close();
    session = null;
    const bytes = try file.load();
    defer a.free(bytes);
    for ([_]u32{ wire.RUN_CONTROL_ENFORCE_PROJECT_RULES, wire.RUN_CONTROL_RECORD_ABANDONED, wire.RUN_CONTROL_ALL }) |controls| {
        try std.testing.expectError(error.CheckpointPersistenceUnavailable, fixture.openWithControls(server, true, controls));
        const unchanged = try file.load();
        defer a.free(unchanged);
        try std.testing.expectEqualSlices(u8, bytes, unchanged);
    }
    try std.testing.expectEqual(@as(usize, 4), fixture.releases);
    try fixture.history(2, "do the work");
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    session = try fixture.open(server, true);
    try expectFinal(before.id, try fixture.goal(session.?.handle.?));
}

test "L2 product checkpoint: missing recording initialization refuses reopen intact and allows retry" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    const before = try charge(&fixture, session.?);
    var file = try savedFile(session.?);
    defer file.deinit();
    try session.?.close();
    session = null;
    const bytes = try file.load();
    defer a.free(bytes);
    const current = fixture.api;
    var old = current.raw.session_control.?.*;
    old.struct_size = @offsetOf(wire.SessionControlApiV1, "initialize");
    old.initialize = null;
    old.export_state = null;
    var api = current.raw.*;
    api.session_control = &old;
    fixture.api = try sdk.Api.validate(&api);
    try std.testing.expectError(error.CheckpointPersistenceUnavailable, fixture.open(server, true));
    try std.testing.expectEqual(@as(usize, 2), fixture.releases);
    const unchanged = try file.load();
    defer a.free(unchanged);
    try std.testing.expectEqualSlices(u8, bytes, unchanged);
    try fixture.history(2, "do the work");
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    fixture.api = current;
    session = try fixture.open(server, true);
    try expectFinal(before.id, try fixture.goal(session.?.handle.?));
}

test "L2 product checkpoint: missing full state exporter refuses close with a live owner for retry" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    const session = try fixture.open(server, false);
    const current = session.api;
    defer {
        session.api = current;
        session.close() catch unreachable;
    }
    const before = try charge(&fixture, session);
    try session.saveCheckpoint();
    var file = try savedFile(session);
    defer file.deinit();
    const bytes = try file.load();
    defer a.free(bytes);
    var old = current.raw.session_control.?.*;
    old.struct_size = @offsetOf(wire.SessionControlApiV1, "export_state");
    old.export_state = null;
    var api = current.raw.*;
    api.session_control = &old;
    session.api = try sdk.Api.validate(&api);
    try std.testing.expectError(error.CheckpointPersistenceUnavailable, session.close());
    try std.testing.expectEqual(@as(usize, 0), fixture.releases);
    try expectFinal(before.id, try fixture.goal(session.handle.?));
    const unchanged = try file.load();
    defer a.free(unchanged);
    try std.testing.expectEqualSlices(u8, bytes, unchanged);
    try fixture.history(2, "do the work");
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2 product checkpoint: malformed or nonregular legacy goals refuse without losing history and allow retry" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    _ = try session.?.runText(1, "legacy history", options());
    const directory = try session.?.sessionDirectory();
    defer a.free(directory);
    try session.?.close();
    session = null;
    const path = try std.fs.path.join(a, &.{ directory, "goal.json" });
    defer a.free(path);
    try files.writeAtomicPrivate(a, path, "{");
    try std.testing.expectError(error.Refused, fixture.open(server, true));
    const malformed = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(10));
    defer a.free(malformed);
    try std.testing.expectEqualStrings("{", malformed);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, path);
    try std.Io.Dir.cwd().createDir(std.testing.io, path, .default_dir);
    try std.testing.expectError(error.CheckpointIo, fixture.open(server, true));
    try std.Io.Dir.cwd().deleteDir(std.testing.io, path);
    try std.testing.expectEqual(@as(usize, 3), fixture.releases);
    try fixture.history(2, "legacy history");
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    session = try fixture.open(server, true);
    try std.testing.expectEqual(@as(u64, 2), session.?.message_count);
}

const GateProbe = struct {
    allow: bool,
    calls: usize = 0,
    run_id: u64 = 0,
    session_id: [24]u8 = undefined,
    input_bound: u64 = 0,
    output_bound: u64 = 0,
    destroyed: *usize,

    fn create(allow: bool, destroyed: *usize) !*sdk.RequestGateLease {
        const probe = try a.create(GateProbe);
        errdefer a.destroy(probe);
        probe.* = .{ .allow = allow, .destroyed = destroyed };
        return sdk.RequestGateLease.create(a, probe, permits, destroy);
    }

    fn permits(raw: *anyopaque, request: sdk.RequestGateRequest) !bool {
        const self: *GateProbe = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.run_id = request.run_id;
        if (request.session_id.len != self.session_id.len) return error.InvalidIdentity;
        @memcpy(&self.session_id, request.session_id);
        self.input_bound = request.max_input_tokens;
        self.output_bound = request.max_output_tokens;
        return self.allow;
    }

    fn destroy(raw: *anyopaque) void {
        const self: *GateProbe = @ptrCast(@alignCast(raw));
        self.destroyed.* += 1;
        a.destroy(self);
    }
};

test "L2 host C3: constrained batches retain FIFO counts and deliver the real request bound" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    const session = try fixture.open(server, false);
    defer session.close() catch unreachable;
    var destroyed: usize = 0;
    var lease: ?*sdk.RequestGateLease = try GateProbe.create(true, &destroyed);
    defer if (lease) |owned| owned.release();
    const probe: *GateProbe = @ptrCast(@alignCast(lease.?.ctx));
    var descriptor = lease.?.descriptor("{}");
    const result = try session.runInputsConstrained(1, &.{ "C3 first input", "C3 queued input" }, options(), &descriptor);
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    try std.testing.expectEqual(@as(u32, 1), session.last_input_counts.accepted);
    try std.testing.expectEqual(@as(u32, 1), session.last_input_counts.adopted);
    try std.testing.expectEqual(@as(u64, 3), session.message_count);
    try std.testing.expectEqual(@as(u64, 1), probe.run_id);
    try std.testing.expectEqualStrings(session.session_id, &probe.session_id);
    try std.testing.expect(probe.calls > 0 and probe.input_bound > 0 and probe.output_bound > 0);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    const body = (server.requestAt(0) orelse return error.NoRequest).body();
    const first = std.mem.indexOf(u8, body, "C3 first input") orelse return error.MissingFirst;
    const second = std.mem.indexOf(u8, body, "C3 queued input") orelse return error.MissingSecond;
    try std.testing.expect(first < second);
    lease.?.release();
    lease = null;
    try std.testing.expectEqual(@as(usize, 1), destroyed);
}

test "L2 host C3: a request refusal stops before the network and does not become a callback failure" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    const session = try fixture.open(server, false);
    defer session.close() catch unreachable;
    var destroyed: usize = 0;
    const lease = try GateProbe.create(false, &destroyed);
    defer lease.release();
    var descriptor = lease.descriptor("{}");
    const result = try session.runInputsConstrained(1, &.{"must not be sent"}, options(), &descriptor);
    try std.testing.expectEqual(wire.STOP_BUDGET, result.stop_reason_code);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    const next = try session.runText(2, "ordinary input restores the default", options());
    try std.testing.expectEqual(wire.STOP_END_TURN, next.stop_reason_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2 host C3: a missing extension refuses explicit constraints without consuming a Run" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var old = fixture.api.raw.session.?.*;
    old.struct_size = @offsetOf(wire.SessionApiV1, "run_input_constrained");
    old.run_input_constrained = null;
    var api = fixture.api.raw.*;
    api.session = &old;
    fixture.api = try sdk.Api.validate(&api);
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    const session = try fixture.open(server, false);
    defer session.close() catch unreachable;
    var descriptor = std.mem.zeroes(wire.RunConstraintsV1);
    descriptor.struct_size = @sizeOf(wire.RunConstraintsV1);
    descriptor.policy_json = sdk.bytesView("{}");
    try std.testing.expectError(error.ConstraintsUnavailable, session.runInputsConstrained(1, &.{"must not silently lose constraints"}, options(), &descriptor));
    try session.refresh();
    try std.testing.expectEqual(@as(u64, 0), session.message_count);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    const result = try session.runText(1, "same id through the ordinary API", options());
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2 host C3: malformed policy leaves the generic input and Run identity unconsumed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    const session = try fixture.open(server, false);
    defer session.close() catch unreachable;
    var descriptor = std.mem.zeroes(wire.RunConstraintsV1);
    descriptor.struct_size = @sizeOf(wire.RunConstraintsV1);
    descriptor.policy_json = sdk.bytesView("[]");
    var input = std.mem.zeroes(wire.RunInputV1);
    input.struct_size = @sizeOf(wire.RunInputV1);
    input.kind_code = wire.RUN_INPUT_TEXT;
    input.text = sdk.bytesView("one generic input");
    try std.testing.expectError(error.Refused, session.runInputConstrained(1, input, options(), &descriptor));
    try session.refresh();
    try std.testing.expectEqual(@as(u64, 0), session.message_count);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    descriptor.policy_json = sdk.bytesView("{}");
    const result = try session.runInputConstrained(1, input, options(), &descriptor);
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    try std.testing.expectEqual(@as(u64, 2), session.message_count);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2 host C3: constrained history continuation never adds a synthetic user record" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    const session = try fixture.open(server, false);
    defer session.close() catch unreachable;
    _ = try session.runText(1, "do the work", options());
    const before = session.message_count;
    var destroyed: usize = 0;
    const lease = try GateProbe.create(false, &destroyed);
    defer lease.release();
    var descriptor = lease.descriptor("{}");
    const result = try session.continueHistoryConstrained(2, options(), &descriptor);
    try std.testing.expectEqual(wire.STOP_BUDGET, result.stop_reason_code);
    try std.testing.expectEqual(before, session.message_count);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    try fixture.history(2, "do the work");
}

const RefusedInput = enum { typed, history, batch, empty_batch };

fn expectRefusedInputClearsState(kind: RefusedInput) !void {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var old = fixture.api.raw.session.?.*;
    old.struct_size = @offsetOf(wire.SessionApiV1, "run_input_constrained");
    old.run_input_constrained = null;
    var api = fixture.api.raw.*;
    api.session = &old;
    fixture.api = try sdk.Api.validate(&api);
    var server = try harness.MockServer.startRepeatingStatus(
        "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"previous request refused\"}}",
        "HTTP/1.1 401 Unauthorized",
        "",
    );
    defer server.stop();
    const session = try fixture.open(server, false);
    defer session.close() catch unreachable;
    const previous = try session.runInputs(1, &.{ "previous input", "first adopted input", "second adopted input" }, options());
    try std.testing.expectEqual(wire.STOP_API_ERROR, previous.stop_reason_code);
    try std.testing.expectEqual(@as(u32, 2), session.last_input_counts.accepted);
    try std.testing.expectEqual(@as(u32, 2), session.last_input_counts.adopted);
    const previous_error = session.lastModelError(fixture.arena.allocator()) orelse return error.MissingModelError;
    try std.testing.expectEqual(sdk.protocol.ModelErrorCategory.authentication, previous_error.category);
    try std.testing.expectEqualStrings("previous request refused", previous_error.message);
    const before = session.message_count;
    try std.testing.expectEqual(@as(u64, 3), before);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    try fixture.history(@intCast(before), "previous input");

    var descriptor = std.mem.zeroes(wire.RunConstraintsV1);
    descriptor.struct_size = @sizeOf(wire.RunConstraintsV1);
    descriptor.policy_json = sdk.bytesView("{}");
    var input = std.mem.zeroes(wire.RunInputV1);
    input.struct_size = @sizeOf(wire.RunInputV1);
    input.kind_code = wire.RUN_INPUT_TEXT;
    input.text = sdk.bytesView("rejected input");
    const attempt = switch (kind) {
        .typed => session.runInputConstrained(2, input, options(), &descriptor),
        .history => session.continueHistoryConstrained(2, options(), &descriptor),
        .batch => session.runInputsConstrained(2, &.{ "rejected input", "rejected queued input" }, options(), &descriptor),
        .empty_batch => session.runInputsConstrained(2, &.{}, options(), &descriptor),
    };
    try std.testing.expectError(if (kind == .empty_batch) error.Refused else error.ConstraintsUnavailable, attempt);
    try std.testing.expectEqual(@as(u32, 0), session.last_input_counts.accepted);
    try std.testing.expectEqual(@as(u32, 0), session.last_input_counts.adopted);
    try std.testing.expectEqual(@as(?sdk.protocol.ModelError, null), session.lastModelError(fixture.arena.allocator()));
    try std.testing.expectEqual(@as(usize, 0), session.model_error_json.len);
    try session.refresh();
    try std.testing.expectEqual(before, session.message_count);
    try fixture.history(@intCast(before), "previous input");
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());

    const next = try session.runText(2, "same Run id remains available", options());
    try std.testing.expectEqual(wire.STOP_API_ERROR, next.stop_reason_code);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expectEqual(before + 1, session.message_count);
    try fixture.history(@intCast(before + 1), "previous input");
}

test "L2 host C3: a missing typed extension clears prior adoption counts and model errors" {
    try expectRefusedInputClearsState(.typed);
}

test "L2 host C3: a missing history extension clears prior adoption counts and model errors" {
    try expectRefusedInputClearsState(.history);
}

test "L2 host C3: a missing batch extension clears prior adoption counts and model errors" {
    try expectRefusedInputClearsState(.batch);
}

test "L2 host C3: an empty batch clears prior adoption counts and model errors" {
    try expectRefusedInputClearsState(.empty_batch);
}

fn savedMessages(file: *checkpoint.File) !struct { slot: u1, bytes: usize } {
    var stored = try file.open();
    defer stored.deinit();
    return .{ .slot = stored.slot.?, .bytes = stored.remaining };
}

test "L2 product checkpoint: reopened session appends only new records to the same message file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{ answer, answer }, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    _ = try charge(&fixture, session.?);
    var file = try savedFile(session.?);
    defer file.deinit();
    try session.?.close();
    session = null;
    const base = try savedMessages(&file);
    session = try fixture.open(server, true);
    _ = try session.?.runText(2, "continue", options());
    try session.?.saveCheckpoint();
    const appended = try savedMessages(&file);
    try std.testing.expectEqual(base.slot, appended.slot);
    try std.testing.expect(appended.bytes > base.bytes);
    try session.?.close();
    session = null;
    try std.testing.expectEqualDeep(appended, try savedMessages(&file));
    session = try fixture.open(server, true);
    try fixture.history(4, "do the work");
    try session.?.rewindToUserMessage(1);
    try session.?.appendText("replacement");
    try session.?.close();
    session = null;
    const replaced = try savedMessages(&file);
    try std.testing.expect(replaced.slot != base.slot);
    const obsolete = try std.fmt.allocPrint(a, "{s}.messages.{d}", .{ file.path, base.slot });
    defer a.free(obsolete);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, obsolete, .{}));
    session = try fixture.open(server, true);
    try fixture.history(1, "replacement");
}

test "L2 product checkpoint: a session deleted by another application takes its checkpoint along and is not brought back by reopening it" {
    const Checkpoint = enum { of_the_saved_version, without_a_content_id };
    for (std.enums.values(Checkpoint)) |kind| {
        errdefer std.debug.print("checkpoint {s}\n", .{@tagName(kind)});
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        var server = try harness.MockServer.startCassette(&.{answer}, 0);
        defer server.stop();
        var session: ?*Session = try fixture.open(server, false);
        defer if (session) |live| live.close() catch unreachable;
        _ = try charge(&fixture, session.?);
        var file = try savedFile(session.?);
        defer file.deinit();
        try session.?.close();
        session = null;
        if (kind == .without_a_content_id) {
            const written = try file.load();
            defer a.free(written);
            const detached = try fixture.restore(server, written, wire.PERMISSION_DEFAULT);
            defer fixture.destroy(detached);
            var saved = try file.open();
            const digest = saved.digest;
            saved.deinit();
            _ = try file.save(fixture.api, detached, digest);
        }
        const directory = std.fs.path.dirname(file.path).?;
        const sessions_root = std.fs.path.dirname(std.fs.path.dirname(std.fs.path.dirname(directory).?).?).?;
        try fixture.deleteSaved();
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, directory, .{}));

        if (fixture.open(server, true)) |reopened| {
            try reopened.close();
            return error.DeletedSessionCameBack;
        } else |err| try std.testing.expectEqual(error.Refused, err);
        try std.testing.expect(!transcript.hasTranscriptFile(directory));
        try std.testing.expect(transcript.isSessionDeleted(sessions_root, id));
        try std.testing.expectError(error.NotFound, file.open());
        try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    }
}

test "L2 product checkpoint: a rev 37 checkpoint already open when the session is deleted is superseded without clearing the deletion marker" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    _ = try charge(&fixture, session.?);
    var file = try savedFile(session.?);
    defer file.deinit();
    try session.?.close();
    session = null;

    {
        const written = try file.load();
        defer a.free(written);
        const detached = try fixture.restore(server, written, wire.PERMISSION_DEFAULT);
        defer fixture.destroy(detached);
        var saved_before = try file.open();
        const digest = saved_before.digest;
        saved_before.deinit();
        _ = try file.save(fixture.api, detached, digest);
    }

    const legacy_bytes = try file.load();
    defer a.free(legacy_bytes);

    const directory = std.fs.path.dirname(file.path).?;
    const sessions_root = std.fs.path.dirname(std.fs.path.dirname(std.fs.path.dirname(directory).?).?).?;
    try fixture.deleteSaved();
    try std.testing.expect(transcript.isSessionDeleted(sessions_root, id));

    var host = std.mem.zeroes(wire.SessionHostConfigV1);
    host.struct_size = @sizeOf(wire.SessionHostConfigV1);
    host.provider_kind_code = wire.PROVIDER_ANTHROPIC;
    host.permission_mode_code = wire.PERMISSION_FULL_ACCESS;
    host.shell_policy_code = wire.SHELL_UNRESTRICTED;
    host.api_key = sdk.bytesView("test-key");
    host.base_url = sdk.bytesView(try server.urlOwned(fixture.arena.allocator()));
    host.workspace_root = sdk.bytesView(fixture.root);
    host.workspace_home = sdk.bytesView(fixture.root);
    const tools = [_]wire.BytesViewV1{sdk.bytesView("Bash")};
    host.allowed_tools = &tools;
    host.allowed_tool_count = tools.len;
    var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
    callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
    callbacks.on_event = Fixture.event;
    var report = std.mem.zeroes(wire.OwnedBytesV1);
    defer fixture.api.bufferRelease()(&report);
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer fixture.api.bufferRelease()(&diagnostic);
    var restored: ?*wire.SessionHandle = null;
    defer if (restored) |h| fixture.destroy(h);
    const status = checkpoint.restorePersisted(fixture.api, fixture.runtime, &host, &callbacks, legacy_bytes, &restored, &report, &diagnostic);
    try std.testing.expectEqual(wire.STATUS_CHECKPOINT_SUPERSEDED, status);
    try std.testing.expect(restored == null);
    try std.testing.expect(!transcript.hasTranscriptFile(directory));
    try std.testing.expect(transcript.isSessionDeleted(sessions_root, id));
}

test "L2 product checkpoint: a conversation the checkpoint does not describe opens from disk with its goal paused, one notice and the old checkpoint kept" {
    const Case = enum { saved_by_revision_37, continued_elsewhere };
    for (std.enums.values(Case)) |case| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        var server = try harness.MockServer.startCassette(&.{ answer, answer }, 0);
        defer server.stop();
        var session: ?*Session = try fixture.open(server, false);
        defer if (session) |live| live.close() catch unreachable;
        try fixture.setGoal(session.?.handle.?, "final objective", 0);
        const goal_id = (try fixture.goal(session.?.handle.?)).id;
        _ = try session.?.runText(1, "do the work", options());
        var file = try savedFile(session.?);
        defer file.deinit();
        try session.?.close();
        session = null;
        const written = try file.load();
        defer a.free(written);
        switch (case) {
            .saved_by_revision_37 => {
                const detached = try fixture.restore(server, written, wire.PERMISSION_DEFAULT);
                defer fixture.destroy(detached);
                var saved = try file.open();
                const digest = saved.digest;
                saved.deinit();
                _ = try file.save(fixture.api, detached, digest);
            },
            .continued_elsewhere => {
                const other = try fixture.restoreRecorded(server, written, wire.PERMISSION_DEFAULT);
                defer fixture.destroy(other);
                var result = std.mem.zeroes(wire.RunResultV1);
                var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
                defer fixture.api.bufferRelease()(&diagnostic);
                const once = options();
                try std.testing.expectEqual(wire.STATUS_OK, fixture.api.session().runText(other, 2, sdk.bytesView("written elsewhere"), &once, &result, &diagnostic));
            },
        }
        const superseded = try file.load();
        defer a.free(superseded);
        const requests = server.requestCount();
        const messages: usize = if (case == .continued_elsewhere) 4 else 2;

        session = try fixture.open(server, true);
        const notice = session.?.takeOpenNotice() orelse return error.NoNotice;
        try std.testing.expect(std.mem.indexOf(u8, notice, "paused") != null and std.mem.indexOfScalar(u8, notice, '\n') == null);
        const goal = try fixture.goal(session.?.handle.?);
        try std.testing.expectEqualStrings(goal_id, goal.id);
        try std.testing.expectEqual(sdk.protocol.GoalStatus.paused, goal.status);
        try fixture.history(messages, "do the work");
        const directory = try session.?.sessionDirectory();
        defer a.free(directory);
        var kept: usize = 0;
        var entries = try std.Io.Dir.cwd().openDir(std.testing.io, directory, .{ .iterate = true });
        defer entries.close(std.testing.io);
        var iterator = entries.iterate();
        while (try iterator.next(std.testing.io)) |entry| if (std.mem.startsWith(u8, entry.name, checkpoint.filename ++ ".superseded-")) {
            kept += 1;
            const bytes = try entries.readFileAlloc(std.testing.io, entry.name, a, .limited(checkpoint.max_bytes));
            defer a.free(bytes);
            try std.testing.expectEqualSlices(u8, superseded, bytes);
        };
        try std.testing.expectEqual(@as(usize, 1), kept);
        try session.?.close();
        session = null;

        session = try fixture.open(server, true);
        try std.testing.expect(session.?.takeOpenNotice() == null);
        try std.testing.expectEqual(sdk.protocol.GoalStatus.paused, (try fixture.goal(session.?.handle.?)).status);
        try fixture.history(messages, "do the work");
        try std.testing.expectEqual(requests, server.requestCount());
    }
}

test "L2 product checkpoint: sessionDirectory falls back to legacy root when session stays outside shared canonical directory" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const legacy_state = try std.fs.path.join(scratch, &.{ fixture.root, "legacy-state" });
    const shared_state = try std.fs.path.join(scratch, &.{ fixture.root, "state" });
    try files.mkdirParents(legacy_state);
    try state_root.setLegacySessionsRoot(legacy_state);

    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    _ = try charge(&fixture, session.?);
    const shared_dir = try session.?.sessionDirectory();
    defer a.free(shared_dir);
    try session.?.close();
    session = null;

    const sid = transcript.SessionId.fromSlice(id).?;
    const legacy_dir = try transcript.sessionDir(scratch, .{ .path = legacy_state }, fixture.root, sid);
    try files.mkdirParents(legacy_dir);
    var src_dir = try std.Io.Dir.cwd().openDir(std.testing.io, shared_dir, .{ .iterate = true });
    defer src_dir.close(std.testing.io);
    var iter = src_dir.iterate();
    while (try iter.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        const src = try std.fs.path.join(scratch, &.{ shared_dir, entry.name });
        const dst = try std.fs.path.join(scratch, &.{ legacy_dir, entry.name });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, src, scratch, .limited(checkpoint.max_bytes));
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = dst, .data = bytes });
    }
    try std.Io.Dir.cwd().deleteTree(std.testing.io, shared_dir);

    const shared_projects = try std.fs.path.join(scratch, &.{ shared_state, "projects" });
    try std.Io.Dir.cwd().deleteTree(std.testing.io, shared_projects);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = shared_projects, .data = "blocked" });

    session = try fixture.open(server, true);
    const resolved = try session.?.sessionDirectory();
    defer a.free(resolved);
    try std.testing.expectEqualStrings(legacy_dir, resolved);
    const goal = try fixture.goal(session.?.handle.?);
    try std.testing.expectEqualStrings("final objective", goal.objective);
}

test "L2 product checkpoint: saveCheckpoint writes to legacy dir before migration and only to shared dir after migration" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const scratch = fixture.arena.allocator();
    const legacy_state = try std.fs.path.join(scratch, &.{ fixture.root, "legacy-state" });
    const shared_state = try std.fs.path.join(scratch, &.{ fixture.root, "state" });
    try files.mkdirParents(legacy_state);
    try state_root.setLegacySessionsRoot(legacy_state);

    var server = try harness.MockServer.startCassette(&.{answer}, 0);
    defer server.stop();
    var session: ?*Session = try fixture.open(server, false);
    defer if (session) |live| live.close() catch unreachable;
    _ = try charge(&fixture, session.?);
    const shared_dir = try session.?.sessionDirectory();
    defer a.free(shared_dir);
    try session.?.close();
    session = null;

    const sid = transcript.SessionId.fromSlice(id).?;
    const legacy_dir = try transcript.sessionDir(scratch, .{ .path = legacy_state }, fixture.root, sid);
    try files.mkdirParents(legacy_dir);
    {
        var src_dir = try std.Io.Dir.cwd().openDir(std.testing.io, shared_dir, .{ .iterate = true });
        defer src_dir.close(std.testing.io);
        var iter = src_dir.iterate();
        while (try iter.next(std.testing.io)) |entry| {
            if (entry.kind != .file) continue;
            const src = try std.fs.path.join(scratch, &.{ shared_dir, entry.name });
            const dst = try std.fs.path.join(scratch, &.{ legacy_dir, entry.name });
            const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, src, scratch, .limited(checkpoint.max_bytes));
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = dst, .data = bytes });
        }
    }
    try std.Io.Dir.cwd().deleteTree(std.testing.io, shared_dir);
    const shared_projects = try std.fs.path.join(scratch, &.{ shared_state, "projects" });
    try std.Io.Dir.cwd().deleteTree(std.testing.io, shared_projects);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = shared_projects, .data = "blocked" });

    session = try fixture.open(server, true);
    var req_before = std.mem.zeroes(wire.GoalUpdateV1);
    req_before.struct_size = @sizeOf(wire.GoalUpdateV1);
    req_before.fields = wire.GOAL_FIELD_OBJECTIVE;
    req_before.objective = sdk.bytesView("before migration");
    try fixture.updateGoal(session.?.handle.?, &req_before);
    try session.?.saveCheckpoint();
    const dir_before = try session.?.sessionDirectory();
    defer a.free(dir_before);
    try std.testing.expectEqualStrings(legacy_dir, dir_before);
    try session.?.close();
    session = null;

    session = try fixture.open(server, true);
    try std.testing.expectEqualStrings("before migration", (try fixture.goal(session.?.handle.?)).objective);

    try std.Io.Dir.cwd().deleteFile(std.testing.io, shared_projects);
    try files.mkdirParents(shared_dir);
    var legacy_snapshot = std.StringHashMap([]u8).init(scratch);
    {
        var leg_dir = try std.Io.Dir.cwd().openDir(std.testing.io, legacy_dir, .{ .iterate = true });
        defer leg_dir.close(std.testing.io);
        var iter = leg_dir.iterate();
        while (try iter.next(std.testing.io)) |entry| {
            if (entry.kind != .file) continue;
            const name_copy = try scratch.dupe(u8, entry.name);
            const src = try std.fs.path.join(scratch, &.{ legacy_dir, entry.name });
            const dst = try std.fs.path.join(scratch, &.{ shared_dir, entry.name });
            const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, src, scratch, .limited(checkpoint.max_bytes));
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = dst, .data = bytes });
            try legacy_snapshot.put(name_copy, bytes);
        }
    }

    var req_after = std.mem.zeroes(wire.GoalUpdateV1);
    req_after.struct_size = @sizeOf(wire.GoalUpdateV1);
    req_after.fields = wire.GOAL_FIELD_OBJECTIVE;
    req_after.objective = sdk.bytesView("after migration");
    try fixture.updateGoal(session.?.handle.?, &req_after);
    try session.?.saveCheckpoint();
    const dir_after = try session.?.sessionDirectory();
    defer a.free(dir_after);
    try std.testing.expectEqualStrings(shared_dir, dir_after);
    try session.?.close();
    session = null;

    var seen_count: usize = 0;
    {
        var leg_dir = try std.Io.Dir.cwd().openDir(std.testing.io, legacy_dir, .{ .iterate = true });
        defer leg_dir.close(std.testing.io);
        var iter = leg_dir.iterate();
        while (try iter.next(std.testing.io)) |entry| {
            if (entry.kind != .file) continue;
            const expected = legacy_snapshot.get(entry.name) orelse return error.UnexpectedFileInLegacyDir;
            const path = try std.fs.path.join(scratch, &.{ legacy_dir, entry.name });
            const actual = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, scratch, .limited(checkpoint.max_bytes));
            try std.testing.expectEqualSlices(u8, expected, actual);
            seen_count += 1;
        }
    }
    try std.testing.expectEqual(legacy_snapshot.count(), seen_count);

    session = try fixture.open(server, true);
    try std.testing.expectEqualStrings("after migration", (try fixture.goal(session.?.handle.?)).objective);
}
