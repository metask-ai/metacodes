const std = @import("std");
const builtin = @import("builtin");
const cc = @import("cc");
const sdk = @import("agentcore-sdk");
const abi = @import("agentcore-abi");
const harness = @import("harness");
const core = @import("test_core");
const pfs = @import("platform").fs;
const state_root = @import("metacodes-base").util.state_root;
const wire = sdk.types;
const checkpoint = cc.session_checkpoint;
const Session = cc.abi_session.Session;

const a = std.testing.allocator;

const REPLY_ONE = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{\"input_tokens\":5,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"first reply\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const REPLY_TWO = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m2\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{\"input_tokens\":5,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"second reply\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const REPLY_FORK = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m3\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{\"input_tokens\":5,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"fork reply\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn currentPid() i64 {
    if (builtin.os.tag == .windows) return @intCast(std.os.windows.GetCurrentProcessId());
    return @intCast(std.c.getpid());
}

fn eventCallback(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1) callconv(.c) u32 {
    return wire.EVENT_CONTINUE;
}

const AbiOwner = struct {
    fn event(_: *anyopaque, _: u64, _: *const sdk.CoreEvent, _: []const u8) void {}
    fn ui(_: *anyopaque, _: u64, _: *const sdk.UiRequest, _: std.mem.Allocator) cc.abi_session.UiResult {
        return .unavailable;
    }
    fn hasPending(_: *anyopaque, _: u64) bool {
        return false;
    }
    fn release(raw: *anyopaque) void {
        const self: *AbiOwner = @ptrCast(@alignCast(raw));
        a.destroy(self);
    }
};

fn runOptions() wire.RunOptionsV1 {
    var result = std.mem.zeroes(wire.RunOptionsV1);
    result.struct_size = @sizeOf(wire.RunOptionsV1);
    result.max_turns = 4;
    return result;
}

const AbiPair = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    work: []const u8,
    state: []const u8,
    api: sdk.Api,
    rt1: *wire.RuntimeHandle,
    rt2: *wire.RuntimeHandle,

    fn init(self: *AbiPair) !void {
        state_root.resetForTest();
        abi.runtime_settings.resetForTest();
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = std.heap.ArenaAllocator.init(a),
            .root = undefined,
            .work = undefined,
            .state = undefined,
            .api = undefined,
            .rt1 = undefined,
            .rt2 = undefined,
        };
        errdefer self.tmp.cleanup();
        errdefer self.arena.deinit();
        const scratch = self.arena.allocator();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try scratch.dupe(u8, root_buf[0..try self.tmp.dir.realPath(std.testing.io, &root_buf)]);
        for ([_][]const u8{ "work", "state", "exported" }) |d| try self.tmp.dir.createDirPath(std.testing.io, d);
        self.work = try std.fs.path.join(scratch, &.{ self.root, "work" });
        self.state = try std.fs.path.join(scratch, &.{ self.root, "state" });
        self.api = try sdk.Api.discover();
        self.rt1 = try self.createRuntime();
        errdefer self.destroyRuntime(self.rt1);
        self.rt2 = try self.createRuntime();
    }

    fn createRuntime(self: *AbiPair) !*wire.RuntimeHandle {
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(self.state);
        var config = std.mem.zeroes(wire.RuntimeConfigV1);
        config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        config.settings = &settings;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        var runtime: ?*wire.RuntimeHandle = null;
        try std.testing.expectEqual(wire.STATUS_OK, self.api.runtime().create()(&config, null, &runtime, &diagnostic));
        return runtime.?;
    }

    fn destroyRuntime(self: *AbiPair, rt: *wire.RuntimeHandle) void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        std.debug.assert(self.api.runtime().destroy()(rt, &diagnostic) == wire.STATUS_OK);
        self.api.bufferRelease()(&diagnostic);
    }

    fn deinit(self: *AbiPair) void {
        std.debug.assert(cc.abi_session.retryDeferredCloses());
        self.destroyRuntime(self.rt2);
        self.destroyRuntime(self.rt1);
        self.arena.deinit();
        self.tmp.cleanup();
        abi.runtime_settings.resetForTest();
        state_root.resetForTest();
    }

    fn openWrapper(self: *AbiPair, rt: *wire.RuntimeHandle, server: *harness.MockServer, sid: []const u8, saved: bool) !*Session {
        const url = try server.urlOwned(self.arena.allocator());
        const owner = try a.create(AbiOwner);
        owner.* = .{};
        return Session.open(a, self.api, rt, .{
            .provider_kind_code = wire.PROVIDER_ANTHROPIC,
            .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
            .api_key = "test-key",
            .base_url = url,
            .workspace_root = self.work,
            .workspace_home = self.root,
            .model = "test-model",
            .allowed_tools = &.{},
            .new_session_id = if (saved) "" else sid,
            .saved_session_id = if (saved) sid else "",
            .reload_hooks = false,
            .callback_flags = wire.CALLBACK_FLAGS_ALL,
        }, .{
            .callbacks = .{
                .ctx = owner,
                .on_event = AbiOwner.event,
                .on_ui_request = AbiOwner.ui,
                .on_pending_input = AbiOwner.hasPending,
            },
            .release = AbiOwner.release,
        });
    }

    fn rawCreate(
        self: *AbiPair,
        rt: *wire.RuntimeHandle,
        url: []const u8,
        new_id: []const u8,
        saved_id: []const u8,
        out_handle: *?*wire.SessionHandle,
        out_diag: *wire.OwnedBytesV1,
    ) u32 {
        var host = std.mem.zeroes(wire.SessionHostConfigV1);
        host.struct_size = @sizeOf(wire.SessionHostConfigV1);
        host.provider_kind_code = wire.PROVIDER_ANTHROPIC;
        host.permission_mode_code = wire.PERMISSION_FULL_ACCESS;
        host.shell_policy_code = wire.SHELL_UNRESTRICTED;
        host.api_key = sdk.bytesView("test-key");
        host.base_url = sdk.bytesView(url);
        host.workspace_root = sdk.bytesView(self.work);
        host.workspace_home = sdk.bytesView(self.root);
        var cfg = std.mem.zeroes(wire.SessionCreateConfigV1);
        cfg.struct_size = @sizeOf(wire.SessionCreateConfigV1);
        cfg.host = &host;
        cfg.model = sdk.bytesView("test-model");
        cfg.persist_transcript = 1;
        cfg.new_session_id = sdk.bytesView(new_id);
        cfg.saved_session_id = sdk.bytesView(saved_id);
        var cbs = std.mem.zeroes(wire.SessionCallbacksV1);
        cbs.struct_size = @sizeOf(wire.SessionCallbacksV1);
        cbs.on_event = eventCallback;
        return self.api.session().create()(rt, &cfg, &cbs, out_handle, out_diag);
    }

    fn destroyRaw(self: *AbiPair, handle: *wire.SessionHandle) void {
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diag);
        std.debug.assert(self.api.session().destroy()(handle, &diag) == wire.STATUS_OK);
    }

    fn diagSlice(buf: *const wire.OwnedBytesV1) []const u8 {
        if (buf.ptr == null or buf.len == 0) return "";
        return buf.ptr.?[0..@intCast(buf.len)];
    }

    fn callTranscript(
        _: *AbiPair,
        rt: *wire.RuntimeHandle,
        func: wire.JsonRequestFnV1,
        request_json: []const u8,
        out_json: *wire.OwnedBytesV1,
        out_diag: *wire.OwnedBytesV1,
    ) u32 {
        return func(rt, sdk.bytesView(request_json), out_json, out_diag);
    }
};

test "L2 AgentCore ABI enforces cross-runtime exclusive occupancy for create, resume, initialize, and delete while allowing read-only and fork" {
    var pair: AbiPair = undefined;
    try pair.init();
    defer pair.deinit();
    const scratch = pair.arena.allocator();
    const sid = "102030405060708090a0b0c0";

    var server = try harness.MockServer.startCassette(&.{ REPLY_ONE, REPLY_FORK, REPLY_TWO }, 0);
    defer server.stop();
    const url = try server.urlOwned(scratch);

    var s1: ?*Session = try pair.openWrapper(pair.rt1, server, sid, false);
    defer if (s1) |live| live.close() catch unreachable;
    const run1 = try s1.?.runText(1, "remember cedar", runOptions());
    try std.testing.expectEqual(wire.STOP_END_TURN, run1.stop_reason_code);

    const session_dir = try s1.?.sessionDirectory();
    defer a.free(session_dir);
    var cp_file = try checkpoint.File.init(a, session_dir);
    defer cp_file.deinit();
    _ = try cp_file.save(pair.api, s1.?.handle.?, null);
    try s1.?.close();
    s1 = null;
    const cp_bytes = try cp_file.load();
    defer a.free(cp_bytes);

    s1 = try pair.openWrapper(pair.rt1, server, sid, true);

    var pid_needle_buf: [64]u8 = undefined;
    const pid_needle = try std.fmt.bufPrint(&pid_needle_buf, "pid {d}", .{currentPid()});

    {
        var handle: ?*wire.SessionHandle = null;
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&diag);
        const status = pair.rawCreate(pair.rt2, url, "", sid, &handle, &diag);
        try std.testing.expectEqual(wire.STATUS_LOGICAL_SESSION_CONFLICT, status);
        try std.testing.expect(handle == null);
        try std.testing.expect(std.mem.indexOf(u8, AbiPair.diagSlice(&diag), pid_needle) != null);
    }

    {
        var handle: ?*wire.SessionHandle = null;
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&diag);
        const status = pair.rawCreate(pair.rt2, url, sid, "", &handle, &diag);
        try std.testing.expectEqual(wire.STATUS_LOGICAL_SESSION_CONFLICT, status);
        try std.testing.expect(handle == null);
    }

    {
        var host = std.mem.zeroes(wire.SessionHostConfigV1);
        host.struct_size = @sizeOf(wire.SessionHostConfigV1);
        host.provider_kind_code = wire.PROVIDER_ANTHROPIC;
        host.permission_mode_code = wire.PERMISSION_FULL_ACCESS;
        host.shell_policy_code = wire.SHELL_UNRESTRICTED;
        host.api_key = sdk.bytesView("test-key");
        host.base_url = sdk.bytesView(url);
        host.workspace_root = sdk.bytesView(pair.work);
        host.workspace_home = sdk.bytesView(pair.root);
        var cbs = std.mem.zeroes(wire.SessionCallbacksV1);
        cbs.struct_size = @sizeOf(wire.SessionCallbacksV1);
        cbs.on_event = eventCallback;
        var restored: ?*wire.SessionHandle = null;
        var report = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&report);
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&diag);
        const status = checkpoint.restorePersisted(pair.api, pair.rt2, &host, &cbs, cp_bytes, &restored, &report, &diag);
        try std.testing.expectEqual(wire.STATUS_LOGICAL_SESSION_CONFLICT, status);
        try std.testing.expect(restored == null);
        try std.testing.expect(std.mem.indexOf(u8, AbiPair.diagSlice(&diag), pid_needle) != null);
    }

    {
        const req = try std.json.Stringify.valueAlloc(scratch, .{ .cwd = pair.work, .session_id = sid }, .{});
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&out);
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&diag);
        const status = pair.callTranscript(pair.rt2, pair.api.transcript().deleteSession(), req, &out, &diag);
        try std.testing.expectEqual(wire.STATUS_LOGICAL_SESSION_CONFLICT, status);
        try std.testing.expect(std.mem.indexOf(u8, AbiPair.diagSlice(&out), "session_open") != null);
        try std.testing.expect(std.mem.indexOf(u8, AbiPair.diagSlice(&diag), "currently open") != null);
    }

    {
        const req = try std.json.Stringify.valueAlloc(scratch, .{ .cwd = pair.work }, .{});
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&out);
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&diag);
        try std.testing.expectEqual(wire.STATUS_OK, pair.callTranscript(pair.rt2, pair.api.transcript().listSessions(), req, &out, &diag));
        try std.testing.expect(std.mem.indexOf(u8, AbiPair.diagSlice(&out), sid) != null);
    }

    {
        const req = try std.json.Stringify.valueAlloc(scratch, .{ .cwd = pair.work, .query = sid }, .{});
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&out);
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&diag);
        try std.testing.expectEqual(wire.STATUS_OK, pair.callTranscript(pair.rt2, pair.api.transcript().resolveSessionId(), req, &out, &diag));
        try std.testing.expect(std.mem.indexOf(u8, AbiPair.diagSlice(&out), sid) != null);
    }

    {
        const req = try std.json.Stringify.valueAlloc(scratch, .{ .cwd = pair.work, .session_id = sid, .offset = 0, .limit = 10 }, .{});
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&out);
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&diag);
        try std.testing.expectEqual(wire.STATUS_OK, pair.callTranscript(pair.rt2, pair.api.transcript().readMessages(), req, &out, &diag));
        const doc = try std.json.parseFromSliceLeaky(std.json.Value, scratch, AbiPair.diagSlice(&out), .{});
        try std.testing.expectEqual(@as(i64, 2), doc.object.get("total").?.integer);
    }

    const export_dir = try std.fs.path.join(scratch, &.{ pair.root, "exported" });
    {
        const req = try std.json.Stringify.valueAlloc(scratch, .{ .cwd = pair.work, .session_id = sid, .dest_dir = export_dir }, .{});
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&out);
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&diag);
        try std.testing.expectEqual(wire.STATUS_OK, pair.callTranscript(pair.rt2, pair.api.transcript().exportSession(), req, &out, &diag));
    }

    const forked_id = blk: {
        const exported_transcript = try std.fs.path.join(scratch, &.{ export_dir, "transcript.jsonl" });
        const req = try std.json.Stringify.valueAlloc(scratch, .{ .cwd = pair.work, .source = "metacodes", .path = exported_transcript }, .{});
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&out);
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&diag);
        try std.testing.expectEqual(wire.STATUS_OK, pair.callTranscript(pair.rt2, pair.api.transcript().importSession(), req, &out, &diag));
        const doc = try std.json.parseFromSliceLeaky(std.json.Value, scratch, AbiPair.diagSlice(&out), .{});
        break :blk try scratch.dupe(u8, doc.object.get("session_id").?.string);
    };
    try std.testing.expect(!std.mem.eql(u8, sid, forked_id));

    {
        const fork_session = try pair.openWrapper(pair.rt2, server, forked_id, true);
        defer fork_session.close() catch unreachable;
        const fork_run = try fork_session.runText(1, "fork branch prompt", runOptions());
        try std.testing.expectEqual(wire.STOP_END_TURN, fork_run.stop_reason_code);
    }

    {
        const req = try std.json.Stringify.valueAlloc(scratch, .{ .cwd = pair.work, .session_id = sid, .offset = 0, .limit = 10 }, .{});
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&out);
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&diag);
        try std.testing.expectEqual(wire.STATUS_OK, pair.callTranscript(pair.rt2, pair.api.transcript().readMessages(), req, &out, &diag));
        const doc = try std.json.parseFromSliceLeaky(std.json.Value, scratch, AbiPair.diagSlice(&out), .{});
        try std.testing.expectEqual(@as(i64, 2), doc.object.get("total").?.integer);
    }

    try s1.?.close();
    s1 = null;

    {
        const s2 = try pair.openWrapper(pair.rt2, server, sid, true);
        defer s2.close() catch unreachable;
        const run2 = try s2.runText(2, "which tree?", runOptions());
        try std.testing.expectEqual(wire.STOP_END_TURN, run2.stop_reason_code);
        const body = (server.lastRequest() orelse return error.NoRequestCaptured).body();
        try std.testing.expect(std.mem.indexOf(u8, body, "remember cedar") != null);
    }

    {
        const req = try std.json.Stringify.valueAlloc(scratch, .{ .cwd = pair.work, .session_id = sid }, .{});
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&out);
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer pair.api.bufferRelease()(&diag);
        try std.testing.expectEqual(wire.STATUS_OK, pair.callTranscript(pair.rt2, pair.api.transcript().deleteSession(), req, &out, &diag));
    }
}

test "L2 AgentCore ABI fresh new_session_id locks directory while idle before first flush" {
    var pair: AbiPair = undefined;
    try pair.init();
    defer pair.deinit();
    const scratch = pair.arena.allocator();
    const sid = "aabbccddeeff001122334455";

    var server = try harness.MockServer.startCassette(&.{REPLY_ONE}, 0);
    defer server.stop();
    const url = try server.urlOwned(scratch);

    var h1: ?*wire.SessionHandle = null;
    var diag1 = std.mem.zeroes(wire.OwnedBytesV1);
    defer pair.api.bufferRelease()(&diag1);
    try std.testing.expectEqual(wire.STATUS_OK, pair.rawCreate(pair.rt1, url, sid, "", &h1, &diag1));
    defer if (h1) |h| pair.destroyRaw(h);

    var h2: ?*wire.SessionHandle = null;
    var diag2 = std.mem.zeroes(wire.OwnedBytesV1);
    defer pair.api.bufferRelease()(&diag2);
    try std.testing.expectEqual(wire.STATUS_LOGICAL_SESSION_CONFLICT, pair.rawCreate(pair.rt2, url, sid, "", &h2, &diag2));
    try std.testing.expect(h2 == null);

    var pid_buf: [64]u8 = undefined;
    const pid_needle = try std.fmt.bufPrint(&pid_buf, "pid {d}", .{currentPid()});
    try std.testing.expect(std.mem.indexOf(u8, AbiPair.diagSlice(&diag2), pid_needle) != null);

    pair.destroyRaw(h1.?);
    h1 = null;

    var h3: ?*wire.SessionHandle = null;
    var diag3 = std.mem.zeroes(wire.OwnedBytesV1);
    defer pair.api.bufferRelease()(&diag3);
    try std.testing.expectEqual(wire.STATUS_OK, pair.rawCreate(pair.rt2, url, sid, "", &h3, &diag3));
    pair.destroyRaw(h3.?);
}

const CliProcessCase = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    state: []const u8,
    work: []const u8,
    cli: []const u8,

    fn init(self: *CliProcessCase) !bool {
        if (builtin.os.tag == .windows) return false;
        const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return false;
        self.arena_state = std.heap.ArenaAllocator.init(a);
        errdefer self.arena_state.deinit();
        const scratch = self.arena_state.allocator();
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try scratch.dupe(u8, root_buf[0..try self.tmp.dir.realPath(std.testing.io, &root_buf)]);
        for ([_][]const u8{ "state", "work", "work/.git" }) |d| try self.tmp.dir.createDirPath(std.testing.io, d);
        self.state = try std.fs.path.join(scratch, &.{ self.root, "state" });
        self.work = try std.fs.path.join(scratch, &.{ self.root, "work" });
        self.cli = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, std.mem.span(raw_cli), scratch);
        return true;
    }

    fn deinit(self: *CliProcessCase) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn buildArgv(self: *CliProcessCase, extra: []const []const u8) ![]const []const u8 {
        const scratch = self.arena_state.allocator();
        var list: std.ArrayList([]const u8) = .empty;
        const base = [_][]const u8{
            "/usr/bin/env",
            "-i",
            try std.fmt.allocPrint(scratch, "HOME={s}", .{self.root}),
            "PATH=/usr/bin:/bin",
            "METASK_API_KEY=test-key",
            "METACODES_KG_AUTOSTART=0",
            "METACODES_JEV_URL=off",
            "METACODES_NO_PROBE=1",
            self.cli,
            "--state-dir",
            self.state,
        };
        for (base) |item| try list.append(scratch, item);
        for (extra) |item| try list.append(scratch, item);
        return list.items;
    }

    fn run(self: *CliProcessCase, extra: []const []const u8) !core.tools_common.SpawnOut {
        const scratch = self.arena_state.allocator();
        const items = try self.buildArgv(extra);
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        for (items) |arg| try argv.append(scratch, (try scratch.dupeZ(u8, arg)).ptr);
        try argv.append(scratch, null);
        return core.tools_common.spawnCaptureWithStderrTimed(
            argv.items,
            scratch,
            null,
            60_000,
            null,
            core.tools_common.MAX_SPAWN_CAPTURE_BYTES,
            self.work,
        );
    }

    fn spawnDaemon(self: *CliProcessCase, extra: []const []const u8) !std.process.Child {
        return std.process.spawn(std.testing.io, .{
            .argv = try self.buildArgv(extra),
            .cwd = .{ .path = self.work },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
        });
    }

    fn waitDaemonReady(child: *std.process.Child, timeout_ms: i64) !void {
        const stderr = child.stderr orelse return error.MissingDaemonStderr;
        var buf: [2048]u8 = undefined;
        var used: usize = 0;
        const deadline = core.util_time.nowMs() + timeout_ms;
        while (core.util_time.nowMs() < deadline) {
            var pfd = [_]std.posix.pollfd{.{ .fd = stderr.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&pfd, 100) catch 0;
            if (ready > 0 and (pfd[0].revents & std.posix.POLL.IN) != 0) {
                const n = pfs.read(stderr.handle, buf[used..]);
                if (n <= 0) return error.DaemonExitedBeforeReady;
                used += @intCast(n);
                if (std.mem.indexOf(u8, buf[0..used], "metacodes daemon") != null) return;
                if (used == buf.len) return error.DaemonBannerTooLong;
            } else if (ready > 0 and (pfd[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                return error.DaemonExitedBeforeReady;
            }
        }
        return error.DaemonStartTimeout;
    }

    fn waitForLockByPid(child: *std.process.Child, session_dir: []const u8, expected_pid: i64, timeout_ms: i64) !void {
        try waitDaemonReady(child, timeout_ms);
        var holder: core.session_lock.LockHolder = .none;
        if (core.session_lock.SessionLock.acquireWithHolder(session_dir, &holder)) |acquired| {
            var lock = acquired;
            lock.release();
            return error.DaemonNeverLockedSession;
        } else |err| {
            if (err != error.SessionAlreadyOpen) return err;
            switch (holder) {
                .process => |p| if (p.pid == expected_pid) return,
                else => {},
            }
            return error.DaemonNeverLockedSession;
        }
    }

    fn waitChildExit(pid: std.c.pid_t, timeout_ms: i64) !i32 {
        const deadline = core.util_time.nowMs() + timeout_ms;
        while (true) : (core.util_time.sleepMs(10)) {
            var status: c_int = 0;
            const reaped = std.c.waitpid(pid, &status, std.c.W.NOHANG);
            if (reaped < 0) return error.WaitFailed;
            if (reaped == pid) {
                const raw: u32 = @bitCast(status);
                if (std.c.W.IFEXITED(raw)) return std.c.W.EXITSTATUS(raw);
                if (std.c.W.IFSIGNALED(raw)) return 128 + @as(i32, @intCast(@intFromEnum(std.c.W.TERMSIG(raw))));
                return error.ChildStoppedUnexpectedly;
            }
            if (core.util_time.nowMs() >= deadline) {
                std.posix.kill(pid, .KILL) catch {};
                _ = std.c.waitpid(pid, &status, 0);
                return error.ChildDidNotExit;
            }
        }
    }
};

test "L2 independent processes enforce idle occupancy between CLI and AgentCore ABI and release on normal close" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: CliProcessCase = undefined;
    if (!try case.init()) return error.SkipZigTest;
    defer case.deinit();
    const scratch = case.arena_state.allocator();

    var server = try harness.MockServer.startCassette(&.{ REPLY_ONE, REPLY_TWO }, 0);
    defer server.stop();
    const url = try server.urlOwned(scratch);

    const sid_a = "0102030405060708090a0b0c";
    const created = try case.run(&.{
        "--session",
        sid_a,
        "--model",
        "test-model",
        "--base-url",
        url,
        "-p",
        "hello turn one",
    });
    try std.testing.expectEqual(@as(i32, 0), created.exit_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());

    state_root.resetForTest();
    abi.runtime_settings.resetForTest();
    defer {
        abi.runtime_settings.resetForTest();
        state_root.resetForTest();
    }
    const api = try sdk.Api.discover();
    var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
    settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
    settings.state_dir = sdk.bytesView(case.state);
    var rt_cfg = std.mem.zeroes(wire.RuntimeConfigV1);
    rt_cfg.struct_size = @sizeOf(wire.RuntimeConfigV1);
    rt_cfg.settings = &settings;
    var rt_diag = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&rt_diag);
    var rt: ?*wire.RuntimeHandle = null;
    try std.testing.expectEqual(wire.STATUS_OK, api.runtime().create()(&rt_cfg, null, &rt, &rt_diag));
    defer {
        var d = std.mem.zeroes(wire.OwnedBytesV1);
        std.debug.assert(api.runtime().destroy()(rt.?, &d) == wire.STATUS_OK);
        api.bufferRelease()(&d);
    }

    var host = std.mem.zeroes(wire.SessionHostConfigV1);
    host.struct_size = @sizeOf(wire.SessionHostConfigV1);
    host.provider_kind_code = wire.PROVIDER_ANTHROPIC;
    host.permission_mode_code = wire.PERMISSION_FULL_ACCESS;
    host.shell_policy_code = wire.SHELL_UNRESTRICTED;
    host.api_key = sdk.bytesView("test-key");
    host.base_url = sdk.bytesView(url);
    host.workspace_root = sdk.bytesView(case.work);
    host.workspace_home = sdk.bytesView(case.root);
    var cfg = std.mem.zeroes(wire.SessionCreateConfigV1);
    cfg.struct_size = @sizeOf(wire.SessionCreateConfigV1);
    cfg.host = &host;
    cfg.model = sdk.bytesView("test-model");
    cfg.persist_transcript = 1;
    cfg.saved_session_id = sdk.bytesView(sid_a);
    var cbs = std.mem.zeroes(wire.SessionCallbacksV1);
    cbs.struct_size = @sizeOf(wire.SessionCallbacksV1);
    cbs.on_event = eventCallback;
    var abi_handle: ?*wire.SessionHandle = null;
    var open_diag = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&open_diag);
    try std.testing.expectEqual(wire.STATUS_OK, api.session().create()(rt.?, &cfg, &cbs, &abi_handle, &open_diag));
    defer if (abi_handle) |h| {
        var d = std.mem.zeroes(wire.OwnedBytesV1);
        _ = api.session().destroy()(h, &d);
        api.bufferRelease()(&d);
    };

    var self_pid_buf: [64]u8 = undefined;
    const self_pid_needle = try std.fmt.bufPrint(&self_pid_buf, "pid {d}", .{currentPid()});

    const cli_headless = try case.run(&.{
        "--session",
        sid_a,
        "--model",
        "test-model",
        "--base-url",
        url,
        "-p",
        "blocked while abi idle",
    });
    try std.testing.expect(cli_headless.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(u8, cli_headless.stderr, self_pid_needle) != null);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());

    {
        var d = std.mem.zeroes(wire.OwnedBytesV1);
        defer api.bufferRelease()(&d);
        try std.testing.expectEqual(wire.STATUS_OK, api.session().destroy()(abi_handle.?, &d));
        abi_handle = null;
    }

    const cli_after_close = try case.run(&.{
        "--session",
        sid_a,
        "--model",
        "test-model",
        "--base-url",
        url,
        "-p",
        "after abi close",
    });
    try std.testing.expectEqual(@as(i32, 0), cli_after_close.exit_code);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());

    const sid_b = "0f1e2d3c4b5a69788796a5b4";
    const parsed_b = core.session_id.SessionId.fromSlice(sid_b).?;
    const dir_b = try core.transcript.sessionDir(scratch, .{ .path = case.state }, case.work, parsed_b);

    var daemon = try case.spawnDaemon(&.{
        "serve",
        "0",
        "--web-allow-unauth",
        "--session",
        sid_b,
        "--model",
        "test-model",
        "--base-url",
        url,
    });
    defer if (daemon.stderr) |err_pipe| err_pipe.close(std.testing.io);
    const daemon_pid = daemon.id.?;
    var daemon_reaped = false;
    defer if (!daemon_reaped) {
        std.posix.kill(daemon_pid, .KILL) catch {};
        var st: c_int = 0;
        _ = std.c.waitpid(daemon_pid, &st, 0);
    };

    try CliProcessCase.waitForLockByPid(&daemon, dir_b, @intCast(daemon_pid), 15_000);

    var daemon_pid_buf: [64]u8 = undefined;
    const daemon_pid_needle = try std.fmt.bufPrint(&daemon_pid_buf, "pid {d}", .{daemon_pid});

    const second_cli = try case.run(&.{
        "--session",
        sid_b,
        "--model",
        "test-model",
        "--base-url",
        url,
        "-p",
        "blocked by serve",
    });
    try std.testing.expect(second_cli.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(u8, second_cli.stderr, daemon_pid_needle) != null);

    var cfg_b = cfg;
    cfg_b.saved_session_id = sdk.bytesView("");
    cfg_b.new_session_id = sdk.bytesView(sid_b);
    var blocked_handle: ?*wire.SessionHandle = null;
    var blocked_diag = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&blocked_diag);
    try std.testing.expectEqual(
        wire.STATUS_LOGICAL_SESSION_CONFLICT,
        api.session().create()(rt.?, &cfg_b, &cbs, &blocked_handle, &blocked_diag),
    );
    try std.testing.expect(blocked_handle == null);
    try std.testing.expect(std.mem.indexOf(u8, AbiPair.diagSlice(&blocked_diag), daemon_pid_needle) != null);

    const io = std.testing.io;
    var saved = try std.Io.Dir.openDirAbsolute(io, dir_b, .{});
    defer saved.close(io);
    const legacy_meta = "{\"title_guess\":\"old\xe4!\"}\n";
    const complete = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"last complete message\"}]}\n";
    const torn = complete ++ "{\"role\":";
    try saved.writeFile(io, .{ .sub_path = "meta.json", .data = legacy_meta });
    try saved.writeFile(io, .{ .sub_path = "transcript.jsonl", .data = torn });
    {
        const req = try std.json.Stringify.valueAlloc(scratch, .{ .cwd = case.work }, .{});
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer api.bufferRelease()(&out);
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer api.bufferRelease()(&diag);
        try std.testing.expectEqual(wire.STATUS_OK, api.transcript().listSessions()(rt.?, sdk.bytesView(req), &out, &diag));
        try std.testing.expect(std.mem.indexOf(u8, AbiPair.diagSlice(&out), "old�!") != null);
    }
    {
        const req = try std.json.Stringify.valueAlloc(scratch, .{ .cwd = case.work, .session_id = sid_b }, .{});
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer api.bufferRelease()(&out);
        var diag = std.mem.zeroes(wire.OwnedBytesV1);
        defer api.bufferRelease()(&diag);
        try std.testing.expectEqual(wire.STATUS_OK, api.transcript().readMessages()(rt.?, sdk.bytesView(req), &out, &diag));
        try std.testing.expect(std.mem.indexOf(u8, AbiPair.diagSlice(&out), "last complete message") != null);
    }
    try std.testing.expectEqualStrings(legacy_meta, try saved.readFileAlloc(io, "meta.json", scratch, .limited(4096)));
    try std.testing.expectEqualStrings(torn, try saved.readFileAlloc(io, "transcript.jsonl", scratch, .limited(4096)));
    for ([_][]const u8{ "meta.json.corrupt", "transcript.jsonl.corrupt" }) |name| {
        try std.testing.expectError(error.FileNotFound, saved.access(io, name, .{}));
    }

    try std.posix.kill(daemon_pid, .INT);
    const exit_code = try CliProcessCase.waitChildExit(daemon_pid, 15_000);
    daemon_reaped = true;
    try std.testing.expectEqual(@as(i32, 0), exit_code);

    cfg_b.new_session_id = sdk.bytesView("");
    cfg_b.saved_session_id = sdk.bytesView(sid_b);
    var reopened: ?*wire.SessionHandle = null;
    var reopen_diag = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&reopen_diag);
    try std.testing.expectEqual(
        wire.STATUS_OK,
        api.session().create()(rt.?, &cfg_b, &cbs, &reopened, &reopen_diag),
    );
    var destroy_diag = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&destroy_diag);
    defer std.testing.expectEqual(wire.STATUS_OK, api.session().destroy()(reopened.?, &destroy_diag)) catch unreachable;
    try std.testing.expectEqualStrings(legacy_meta, try saved.readFileAlloc(io, "meta.json.corrupt", scratch, .limited(4096)));
    try std.testing.expectEqualStrings(torn, try saved.readFileAlloc(io, "transcript.jsonl.corrupt", scratch, .limited(4096)));
    try std.testing.expectEqualStrings(complete, try saved.readFileAlloc(io, "transcript.jsonl", scratch, .limited(4096)));
    try std.testing.expectEqualStrings("{\"title_guess\":\"old�!\"}\n", try saved.readFileAlloc(io, "meta.json", scratch, .limited(4096)));
}

test "L2 SIGKILL crash releases session lock automatically for next process" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: CliProcessCase = undefined;
    if (!try case.init()) return error.SkipZigTest;
    defer case.deinit();
    const scratch = case.arena_state.allocator();

    var server = try harness.MockServer.startCassette(&.{REPLY_ONE}, 0);
    defer server.stop();
    const url = try server.urlOwned(scratch);

    const sid = "deadbeefcafe0123456789ab";
    const parsed = core.session_id.SessionId.fromSlice(sid).?;
    const session_dir = try core.transcript.sessionDir(scratch, .{ .path = case.state }, case.work, parsed);

    var daemon = try case.spawnDaemon(&.{
        "serve",
        "0",
        "--web-allow-unauth",
        "--session",
        sid,
        "--model",
        "test-model",
        "--base-url",
        url,
    });
    defer if (daemon.stderr) |err_pipe| err_pipe.close(std.testing.io);
    const pid = daemon.id.?;
    var reaped = false;
    defer if (!reaped) {
        std.posix.kill(pid, .KILL) catch {};
        var st: c_int = 0;
        _ = std.c.waitpid(pid, &st, 0);
    };

    try CliProcessCase.waitForLockByPid(&daemon, session_dir, @intCast(pid), 15_000);

    try std.posix.kill(pid, .KILL);
    const sig_code = try CliProcessCase.waitChildExit(pid, 15_000);
    reaped = true;
    try std.testing.expectEqual(@as(i32, 128 + @as(i32, @intCast(@intFromEnum(std.posix.SIG.KILL)))), sig_code);

    var lock_path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const lock_path = try std.fmt.bufPrintZ(&lock_path_buf, "{s}/{s}", .{ session_dir, core.session_lock.FILE_NAME });
    try std.testing.expect(pfs.exists(lock_path.ptr));

    const next_cli = try case.run(&.{
        "--session",
        sid,
        "--model",
        "test-model",
        "--base-url",
        url,
        "-p",
        "after sigkill recovery",
    });
    try std.testing.expectEqual(@as(i32, 0), next_cli.exit_code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

fn seedCliSessionFiles(
    scratch: std.mem.Allocator,
    state_dir: []const u8,
    work_dir: []const u8,
    sid_text: []const u8,
    meta_bytes: []const u8,
    transcript_bytes: []const u8,
) ![]const u8 {
    const sid = core.session_id.SessionId.fromSlice(sid_text).?;
    const dir = try core.transcript.sessionDir(scratch, .{ .path = state_dir }, work_dir, sid);
    try core.util_fs.mkdirParents(dir);
    const meta_path = try std.fmt.allocPrintSentinel(scratch, "{s}/meta.json", .{dir}, 0);
    const t_path = try std.fmt.allocPrintSentinel(scratch, "{s}/transcript.jsonl", .{dir}, 0);
    const mfd = pfs.open(meta_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(mfd >= 0);
    defer _ = pfs.close(mfd);
    try std.testing.expectEqual(@as(isize, @intCast(meta_bytes.len)), pfs.write(mfd, meta_bytes));
    const tfd = pfs.open(t_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(tfd >= 0);
    defer _ = pfs.close(tfd);
    try std.testing.expectEqual(@as(isize, @intCast(transcript_bytes.len)), pfs.write(tfd, transcript_bytes));
    return dir;
}

fn countSessionDirEntries(dir_path: []const u8) !usize {
    var d = try std.Io.Dir.openDirAbsolute(std.testing.io, dir_path, .{ .iterate = true });
    defer d.close(std.testing.io);
    var it = d.iterate();
    var count: usize = 0;
    while (try it.next(std.testing.io)) |_| count += 1;
    return count;
}

fn readSavedFixture(scratch: std.mem.Allocator, name: []const u8, file: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(scratch, "tests/fixtures/saved_sessions/{s}/{s}", .{ name, file });
    defer scratch.free(path);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, scratch, .limited(65536));
}

test "L2 CLI saved-session cross-version contract: -p keeps a legacy session v1 and a v1 session's extensions, and refuses future, v0 and corrupt v2 formats without disk mutation" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: CliProcessCase = undefined;
    if (!try case.init()) return error.SkipZigTest;
    defer case.deinit();
    const scratch = case.arena_state.allocator();

    const legacy_meta = try readSavedFixture(scratch, "v1_legacy", "meta.json");
    const legacy_transcript = try readSavedFixture(scratch, "v1_legacy", "transcript.jsonl");
    const ext_meta = try readSavedFixture(scratch, "v1_extensions", "meta.json");
    const ext_transcript = try readSavedFixture(scratch, "v1_extensions", "transcript.jsonl");
    const future_meta = try readSavedFixture(scratch, "v2_future", "meta.json");
    const future_transcript = try readSavedFixture(scratch, "v2_future", "transcript.jsonl");

    const legacy_sid = "1a2b3c4d5e6f708192a3b4c5";
    const ext_sid = "2a3b4c5d6e7f8091a2b3c4d5";
    const future_sid = "3a4b5c6d7e8f90a1b2c3d4e5";
    const legacy_dir = try seedCliSessionFiles(scratch, case.state, case.work, legacy_sid, legacy_meta, legacy_transcript);
    const ext_dir = try seedCliSessionFiles(scratch, case.state, case.work, ext_sid, ext_meta, ext_transcript);
    const future_dir = try seedCliSessionFiles(scratch, case.state, case.work, future_sid, future_meta, future_transcript);

    var server = try harness.MockServer.startCassette(&.{ REPLY_ONE, REPLY_TWO }, 0);
    defer server.stop();
    const url = try server.urlOwned(scratch);

    const legacy_run = try case.run(&.{
        "--session",
        legacy_sid,
        "--model",
        "test-model",
        "--base-url",
        url,
        "-p",
        "follow up legacy",
    });
    try std.testing.expectEqual(@as(i32, 0), legacy_run.exit_code);
    const legacy_req_body = server.requestAt(0).?.body();
    try std.testing.expect(std.mem.indexOf(u8, legacy_req_body, "follow up legacy") != null);
    const legacy_meta_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ legacy_dir, "meta.json" }), scratch, .limited(65536));
    try std.testing.expect(std.mem.indexOf(u8, legacy_meta_after, "\"format_version\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, legacy_meta_after, "\"writer_product\":\"metacodes\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, legacy_meta_after, core.version.semver) != null);

    const ext_run = try case.run(&.{
        "--session",
        ext_sid,
        "--model",
        "test-model",
        "--base-url",
        url,
        "-p",
        "follow up extended",
    });
    try std.testing.expectEqual(@as(i32, 0), ext_run.exit_code);
    const ext_req_body = server.requestAt(1).?.body();
    try std.testing.expect(std.mem.indexOf(u8, ext_req_body, "follow up extended") != null);

    const ext_meta_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ ext_dir, "meta.json" }), scratch, .limited(65536));
    const ext_t_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ ext_dir, "transcript.jsonl" }), scratch, .limited(65536));
    try std.testing.expect(std.mem.indexOf(u8, ext_meta_after, "\"workspace_label\":\"demo-ws\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ext_meta_after, "\"future_meta\":{\"flags\":[true,false],\"rev\":7}") != null);
    try std.testing.expect(std.mem.indexOf(u8, ext_meta_after, "\"writer_product\":\"metacodes\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ext_t_after, "\"trace_id\":\"tr-v1-01\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ext_t_after, "\"citation\":{\"source\":\"doc.md\",\"line\":12}") != null);
    try std.testing.expect(std.mem.indexOf(u8, ext_t_after, "\"audio_clip\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ext_t_after, "\"origin\":\"automation_bot\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ext_t_after, "\"citation_card\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ext_t_after, "\"telemetry_badge\"") != null);

    const future_headless = try case.run(&.{
        "--session",
        future_sid,
        "--model",
        "test-model",
        "--base-url",
        url,
        "-p",
        "must not mutate future session",
    });
    try std.testing.expectEqual(@as(i32, 1), future_headless.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, future_headless.stderr, "format_version 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, future_headless.stderr, "upgrade") != null);

    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expectEqual(@as(usize, 2), try countSessionDirEntries(future_dir));
    const future_meta_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ future_dir, "meta.json" }), scratch, .limited(65536));
    const future_t_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ future_dir, "transcript.jsonl" }), scratch, .limited(65536));
    try std.testing.expectEqualStrings(future_meta, future_meta_after);
    try std.testing.expectEqualStrings(future_transcript, future_t_after);

    const v0_sid = "11223344556677889900bb01";
    const v0_meta = "{\"format_version\":0,\"model\":\"test-model\"}\n";
    const v0_dir = try seedCliSessionFiles(scratch, case.state, case.work, v0_sid, v0_meta, future_transcript);
    const v0_headless = try case.run(&.{
        "--session",
        v0_sid,
        "--model",
        "test-model",
        "--base-url",
        url,
        "-p",
        "must not mutate invalid v0",
    });
    try std.testing.expectEqual(@as(i32, 1), v0_headless.exit_code);
    try std.testing.expectEqual(@as(usize, 2), try countSessionDirEntries(v0_dir));
    try std.testing.expectEqualStrings(v0_meta, try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ v0_dir, "meta.json" }), scratch, .limited(65536)));

    const v2c_sid = "11223344556677889900bb02";
    const v2c_meta = "{\"format_version\":2,\"writer_product\":\"future-cli\",\"broken";
    const v2c_dir = try seedCliSessionFiles(scratch, case.state, case.work, v2c_sid, v2c_meta, future_transcript);
    const v2c_headless = try case.run(&.{
        "--session",
        v2c_sid,
        "--model",
        "test-model",
        "--base-url",
        url,
        "-p",
        "must not mutate corrupt v2",
    });
    try std.testing.expectEqual(@as(i32, 1), v2c_headless.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, v2c_headless.stderr, "upgrade") != null);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expectEqual(@as(usize, 2), try countSessionDirEntries(v2c_dir));
    try std.testing.expectEqualStrings(v2c_meta, try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ v2c_dir, "meta.json" }), scratch, .limited(65536)));
}

fn buildCliArgvWithRoots(
    scratch: std.mem.Allocator,
    home: []const u8,
    cli: []const u8,
    state_dir: []const u8,
    env_sessions_dir: ?[]const u8,
    flag_sessions_dir: ?[]const u8,
    extra: []const []const u8,
) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(scratch, &.{
        "/usr/bin/env",
        "-i",
        try std.fmt.allocPrint(scratch, "HOME={s}", .{home}),
        "PATH=/usr/bin:/bin",
        "METACODES_KG_AUTOSTART=0",
        "METACODES_JEV_URL=off",
        "METACODES_NO_PROBE=1",
    });
    if (env_sessions_dir) |dir| {
        try list.append(scratch, try std.fmt.allocPrint(scratch, "METACODES_SESSIONS_DIR={s}", .{dir}));
    }
    try list.appendSlice(scratch, &.{ cli, "--state-dir", state_dir });
    if (flag_sessions_dir) |dir| {
        try list.appendSlice(scratch, &.{ "--sessions-dir", dir });
    }
    for (extra) |item| try list.append(scratch, item);
    return list.items;
}

fn runCliWithArgvAndStdin(
    scratch: std.mem.Allocator,
    work: []const u8,
    items: []const []const u8,
    stdin_data: ?[]const u8,
) !struct { exit_code: i32, stdout: []u8, stderr: []u8 } {
    var child = try std.process.spawn(std.testing.io, .{
        .argv = items,
        .cwd = .{ .path = work },
        .stdin = if (stdin_data != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    if (stdin_data) |data| {
        if (child.stdin) |stdin_file| {
            var written: usize = 0;
            while (written < data.len) {
                const n = pfs.write(stdin_file.handle, data[written..]);
                if (n <= 0) break;
                written += @intCast(n);
            }
            stdin_file.close(std.testing.io);
            child.stdin = null;
        }
    }
    var out_buf: std.ArrayList(u8) = .empty;
    var err_buf: std.ArrayList(u8) = .empty;
    var tmp: [4096]u8 = undefined;
    if (child.stdout) |f| {
        defer f.close(std.testing.io);
        while (true) {
            const n = pfs.read(f.handle, &tmp);
            if (n <= 0) break;
            try out_buf.appendSlice(scratch, tmp[0..@intCast(n)]);
        }
        child.stdout = null;
    }
    if (child.stderr) |f| {
        defer f.close(std.testing.io);
        while (true) {
            const n = pfs.read(f.handle, &tmp);
            if (n <= 0) break;
            try err_buf.appendSlice(scratch, tmp[0..@intCast(n)]);
        }
        child.stderr = null;
    }
    const term = try child.wait(std.testing.io);
    const exit_code: i32 = switch (term) {
        .exited => |code| @intCast(code),
        else => -1,
    };
    return .{
        .exit_code = exit_code,
        .stdout = try out_buf.toOwnedSlice(scratch),
        .stderr = try err_buf.toOwnedSlice(scratch),
    };
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch return false;
    return true;
}

test "L2 CLI shared sessions_dir across two isolated state_dirs: turns from both sides, artifact read, config isolation, cross-process lock, and v2 refusal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: CliProcessCase = undefined;
    if (!try case.init()) return error.SkipZigTest;
    defer case.deinit();
    const scratch = case.arena_state.allocator();

    for ([_][]const u8{ "state-a", "state-b", "state-solo", "shared-sessions", "override-sessions" }) |d| {
        try case.tmp.dir.createDirPath(std.testing.io, d);
    }
    const state_a = try std.fs.path.join(scratch, &.{ case.root, "state-a" });
    const state_b = try std.fs.path.join(scratch, &.{ case.root, "state-b" });
    const state_solo = try std.fs.path.join(scratch, &.{ case.root, "state-solo" });
    const shared_sessions = try std.fs.path.join(scratch, &.{ case.root, "shared-sessions" });
    const override_sessions = try std.fs.path.join(scratch, &.{ case.root, "override-sessions" });

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = try std.fs.path.join(scratch, &.{ state_a, ".env" }),
        .data = "METASK_API_KEY=key-product-a\n",
    });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = try std.fs.path.join(scratch, &.{ state_b, ".env" }),
        .data = "METASK_API_KEY=key-product-b\n",
    });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = try std.fs.path.join(scratch, &.{ state_solo, ".env" }),
        .data = "METASK_API_KEY=key-solo\n",
    });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = try std.fs.path.join(scratch, &.{ state_a, "config.json" }),
        .data = "{\"mcpServers\":{\"product-a-mcp\":{\"type\":\"http\",\"url\":\"https://a.example.com/mcp\"}}}\n",
    });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = try std.fs.path.join(scratch, &.{ state_b, "config.json" }),
        .data = "{\"mcpServers\":{\"product-b-mcp\":{\"type\":\"http\",\"url\":\"https://b.example.com/mcp\"}}}\n",
    });

    const artifact_payload = "cli-shared-session-artifact-494\n";
    const digest_hex = core.tool_result_artifact.sha256Hex(artifact_payload);
    const read_artifact_sse = try std.fmt.allocPrint(
        scratch,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"m_ra\",\"role\":\"assistant\",\"model\":\"test-model\",\"usage\":{{\"input_tokens\":5,\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"ra1\",\"name\":\"ReadArtifact\",\"input\":{{}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{{\\\"artifact_id\\\":\\\"sha256:{s}\\\",\\\"offset\\\":0,\\\"limit\\\":128}}\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":2}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{digest_hex},
    );

    var server = try harness.MockServer.startCassette(&.{
        REPLY_ONE,
        read_artifact_sse,
        REPLY_TWO,
        REPLY_FORK,
        REPLY_ONE,
        REPLY_TWO,
    }, 0);
    defer server.stop();
    const url = try server.urlOwned(scratch);

    const sid = "c494c494c494c494c4940001";
    const parsed_sid = core.session_id.SessionId.fromSlice(sid).?;
    const session_dir = try core.transcript.sessionDir(scratch, .{ .path = shared_sessions }, case.work, parsed_sid);
    const state_a_session_dir = try core.transcript.sessionDir(scratch, .{ .path = state_a }, case.work, parsed_sid);
    const state_b_session_dir = try core.transcript.sessionDir(scratch, .{ .path = state_b }, case.work, parsed_sid);

    const turn_a1 = try runCliWithArgvAndStdin(
        scratch,
        case.work,
        try buildCliArgvWithRoots(scratch, case.root, case.cli, state_a, null, shared_sessions, &.{
            "--session", sid, "--model", "test-model", "--base-url", url, "-p", "hello from product A",
        }),
        null,
    );
    try std.testing.expectEqual(@as(i32, 0), turn_a1.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(0).?.raw, "key-product-a") != null);
    try std.testing.expect(pathExists(try std.fs.path.join(scratch, &.{ session_dir, "meta.json" })));
    try std.testing.expect(pathExists(try std.fs.path.join(scratch, &.{ session_dir, "transcript.jsonl" })));
    try std.testing.expect(!pathExists(state_a_session_dir));

    const receipt = try core.tool_result_artifact.persist(scratch, session_dir, artifact_payload);
    try std.testing.expectEqualStrings(&digest_hex, &receipt.sha256);

    const turn_b = try runCliWithArgvAndStdin(
        scratch,
        case.work,
        try buildCliArgvWithRoots(scratch, case.root, case.cli, state_b, shared_sessions, null, &.{
            "--session", sid, "--model", "test-model", "--base-url", url, "-p", "continue from product B",
        }),
        null,
    );
    try std.testing.expectEqual(@as(i32, 0), turn_b.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(1).?.raw, "key-product-b") != null);
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(1).?.body(), "hello from product A") != null);
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(1).?.body(), "continue from product B") != null);
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(2).?.body(), "cli-shared-session-artifact-494") != null);
    try std.testing.expect(!pathExists(state_b_session_dir));

    const mcp_a = try runCliWithArgvAndStdin(
        scratch,
        case.work,
        try buildCliArgvWithRoots(scratch, case.root, case.cli, state_a, null, shared_sessions, &.{ "mcp", "list" }),
        null,
    );
    try std.testing.expectEqual(@as(i32, 0), mcp_a.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, mcp_a.stdout, "product-a-mcp") != null);
    try std.testing.expect(std.mem.indexOf(u8, mcp_a.stdout, "product-b-mcp") == null);

    const mcp_b = try runCliWithArgvAndStdin(
        scratch,
        case.work,
        try buildCliArgvWithRoots(scratch, case.root, case.cli, state_b, shared_sessions, null, &.{ "mcp", "list" }),
        null,
    );
    try std.testing.expectEqual(@as(i32, 0), mcp_b.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, mcp_b.stdout, "product-b-mcp") != null);
    try std.testing.expect(std.mem.indexOf(u8, mcp_b.stdout, "product-a-mcp") == null);

    const turn_a2 = try runCliWithArgvAndStdin(
        scratch,
        case.work,
        try buildCliArgvWithRoots(scratch, case.root, case.cli, state_a, null, shared_sessions, &.{
            "--session", sid, "--model", "test-model", "--base-url", url, "-p", "back to product A",
        }),
        null,
    );
    try std.testing.expectEqual(@as(i32, 0), turn_a2.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(3).?.raw, "key-product-a") != null);
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(3).?.body(), "back to product A") != null);

    const sid_lock = "c494c494c494c494c4940005";
    const lock_session_dir = try core.transcript.sessionDir(scratch, .{ .path = shared_sessions }, case.work, core.session_id.SessionId.fromSlice(sid_lock).?);
    var daemon = try std.process.spawn(std.testing.io, .{
        .argv = try buildCliArgvWithRoots(scratch, case.root, case.cli, state_a, null, shared_sessions, &.{
            "serve", "0", "--web-allow-unauth", "--session", sid_lock, "--model", "test-model", "--base-url", url,
        }),
        .cwd = .{ .path = case.work },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    defer if (daemon.stderr) |f| f.close(std.testing.io);
    const daemon_pid = daemon.id orelse return error.MissingChildPid;
    var daemon_reaped = false;
    defer if (!daemon_reaped) {
        std.posix.kill(daemon_pid, .KILL) catch {};
        _ = CliProcessCase.waitChildExit(daemon_pid, 15_000) catch {};
    };
    try CliProcessCase.waitForLockByPid(&daemon, lock_session_dir, @intCast(daemon_pid), 15_000);

    var daemon_pid_buf: [64]u8 = undefined;
    const daemon_pid_needle = try std.fmt.bufPrint(&daemon_pid_buf, "pid {d}", .{daemon_pid});
    const blocked_b = try runCliWithArgvAndStdin(
        scratch,
        case.work,
        try buildCliArgvWithRoots(scratch, case.root, case.cli, state_b, shared_sessions, null, &.{
            "--session", sid_lock, "--model", "test-model", "--base-url", url, "-p", "blocked by lock",
        }),
        null,
    );
    try std.testing.expect(blocked_b.exit_code != 0);
    try std.testing.expect(std.mem.indexOf(u8, blocked_b.stderr, daemon_pid_needle) != null);
    try std.testing.expectEqual(@as(usize, 4), server.requestCount());

    try std.posix.kill(daemon_pid, .INT);
    try std.testing.expectEqual(@as(i32, 0), try CliProcessCase.waitChildExit(daemon_pid, 15_000));
    daemon_reaped = true;

    const future_meta = try readSavedFixture(scratch, "v2_future", "meta.json");
    const future_transcript = try readSavedFixture(scratch, "v2_future", "transcript.jsonl");
    const future_sid = "d494d494d494d494d4940002";
    const future_dir = try seedCliSessionFiles(scratch, shared_sessions, case.work, future_sid, future_meta, future_transcript);
    const future_b = try runCliWithArgvAndStdin(
        scratch,
        case.work,
        try buildCliArgvWithRoots(scratch, case.root, case.cli, state_b, null, shared_sessions, &.{
            "--session", future_sid, "--model", "test-model", "--base-url", url, "-p", "must refuse v2",
        }),
        null,
    );
    try std.testing.expectEqual(@as(i32, 1), future_b.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, future_b.stderr, "format_version 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, future_b.stderr, "upgrade") != null);
    try std.testing.expectEqual(@as(usize, 2), try countSessionDirEntries(future_dir));

    const flag_wins_sid = "e494e494e494e494e4940003";
    const flag_wins = try runCliWithArgvAndStdin(
        scratch,
        case.work,
        try buildCliArgvWithRoots(scratch, case.root, case.cli, state_a, shared_sessions, override_sessions, &.{
            "--session", flag_wins_sid, "--model", "test-model", "--base-url", url, "-p", "flag overrides env",
        }),
        null,
    );
    try std.testing.expectEqual(@as(i32, 0), flag_wins.exit_code);
    try std.testing.expect(pathExists(try std.fs.path.join(scratch, &.{
        try core.transcript.sessionDir(scratch, .{ .path = override_sessions }, case.work, core.session_id.SessionId.fromSlice(flag_wins_sid).?),
        "meta.json",
    })));
    try std.testing.expect(!pathExists(try std.fs.path.join(scratch, &.{
        try core.transcript.sessionDir(scratch, .{ .path = shared_sessions }, case.work, core.session_id.SessionId.fromSlice(flag_wins_sid).?),
        "meta.json",
    })));

    const relative_refused = try runCliWithArgvAndStdin(
        scratch,
        case.work,
        try buildCliArgvWithRoots(scratch, case.root, case.cli, state_a, "relative/sessions", null, &.{
            "-p", "must fail",
        }),
        null,
    );
    try std.testing.expect(relative_refused.exit_code != 0);

    const solo_sid = "f494f494f494f494f4940004";
    const solo_run = try runCliWithArgvAndStdin(
        scratch,
        case.work,
        try buildCliArgvWithRoots(scratch, case.root, case.cli, state_solo, null, null, &.{
            "--session", solo_sid, "--model", "test-model", "--base-url", url, "-p", "solo fallback",
        }),
        null,
    );
    try std.testing.expectEqual(@as(i32, 0), solo_run.exit_code);
    try std.testing.expect(pathExists(try std.fs.path.join(scratch, &.{
        try core.transcript.sessionDir(scratch, .{ .path = state_solo }, case.work, core.session_id.SessionId.fromSlice(solo_sid).?),
        "meta.json",
    })));
}

test "L2 CLI session_migrate: two OS child processes racing default startup migration settle cleanly without corruption" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var case: CliProcessCase = undefined;
    if (!try case.init()) return error.SkipZigTest;
    defer case.deinit();
    const scratch = case.arena_state.allocator();

    const fake_home = try std.fs.path.join(scratch, &.{ case.root, "dual-proc-home" });
    const old_state = try std.fs.path.join(scratch, &.{ fake_home, ".metacodes" });
    const new_sessions = try std.fs.path.join(scratch, &.{ fake_home, ".metask", "sessions" });
    try core.util_fs.mkdirParents(old_state);

    const sid1_str = "a101a101a101a101a1010001";
    const sid2_str = "a101a101a101a101a1010002";
    const meta1 = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":1000,\"message_count\":1,\"title_guess\":\"dual proc 1\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr1 = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"dual proc one\"}]}\n";
    const meta2 = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":2000,\"message_count\":1,\"title_guess\":\"dual proc 2\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const tr2 = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"dual proc two\"}]}\n";

    const old_dir1 = try seedCliSessionFiles(scratch, old_state, case.work, sid1_str, meta1, tr1);
    const old_dir2 = try seedCliSessionFiles(scratch, old_state, case.work, sid2_str, meta2, tr2);

    const cwd_hash = try core.transcript.sessionCwdHash(scratch, case.work);
    const stale_staging = try std.fmt.allocPrint(scratch, "{s}/projects/{s}/.migrating-stale-99999-1", .{ new_sessions, cwd_hash[0..] });
    try core.util_fs.mkdirParents(stale_staging);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = try std.fs.path.join(scratch, &.{ stale_staging, "partial.tmp" }),
        .data = "stale",
    });

    const home_env = try std.fmt.allocPrint(scratch, "HOME={s}", .{fake_home});
    const argv = [_][]const u8{
        "/usr/bin/env",
        "-i",
        home_env,
        "PATH=/usr/bin:/bin",
        "METASK_API_KEY=test-key",
        "METACODES_KG_AUTOSTART=0",
        "METACODES_JEV_URL=off",
        "METACODES_NO_PROBE=1",
        "TTY_SKIP_MODEL=1",
        case.cli,
        "--check-providers",
    };

    var child1 = try std.process.spawn(std.testing.io, .{
        .argv = &argv,
        .cwd = .{ .path = case.work },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var child2 = try std.process.spawn(std.testing.io, .{
        .argv = &argv,
        .cwd = .{ .path = case.work },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });

    const term1 = try child1.wait(std.testing.io);
    const term2 = try child2.wait(std.testing.io);
    try std.testing.expectEqual(@as(u8, 0), term1.exited);
    try std.testing.expectEqual(@as(u8, 0), term2.exited);

    try std.testing.expect(!pathExists(stale_staging));

    const sid1 = core.session_id.SessionId.fromSlice(sid1_str).?;
    const sid2 = core.session_id.SessionId.fromSlice(sid2_str).?;
    const new_dir1 = try core.transcript.sessionDir(scratch, .{ .path = new_sessions }, case.work, sid1);
    const new_dir2 = try core.transcript.sessionDir(scratch, .{ .path = new_sessions }, case.work, sid2);

    const new_meta1 = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ new_dir1, "meta.json" }), scratch, .limited(64 * 1024));
    const new_meta2 = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ new_dir2, "meta.json" }), scratch, .limited(64 * 1024));
    try std.testing.expectEqualStrings(meta1, new_meta1);
    try std.testing.expectEqualStrings(meta2, new_meta2);

    const old_meta1 = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ old_dir1, "meta.json" }), scratch, .limited(64 * 1024));
    const old_meta2 = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ old_dir2, "meta.json" }), scratch, .limited(64 * 1024));
    try std.testing.expectEqualStrings(meta1, old_meta1);
    try std.testing.expectEqualStrings(meta2, old_meta2);
}

test "L2 CLI session_migrate: -p --resume while another process moves the saved sessions waits and writes only the shared copy, or refuses and writes nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]bool{ true, false }) |lets_go| {
        errdefer std.debug.print("the other process lets go: {}\n", .{lets_go});
        var case: CliProcessCase = undefined;
        if (!try case.init()) return error.SkipZigTest;
        defer case.deinit();
        const scratch = case.arena_state.allocator();
        const home = try std.fs.path.join(scratch, &.{ case.root, "home" });
        const old_state = try std.fs.path.join(scratch, &.{ home, ".metacodes" });
        const new_sessions = try std.fs.path.join(scratch, &.{ home, ".metask", "sessions" });
        try core.util_fs.mkdirParents(new_sessions);
        const sid = "a101a101a101a101a1010019";
        const meta = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":1000,\"message_count\":1,\"title_guess\":\"still here\",\"compact_boundary\":0,\"compact_summary\":null}\n";
        const saved = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"said before the update\"}]}\n";
        const old_dir = try seedCliSessionFiles(scratch, old_state, case.work, sid, meta, saved);
        const new_dir = try core.transcript.sessionDir(scratch, .{ .path = new_sessions }, case.work, core.session_id.SessionId.fromSlice(sid).?);

        const lock_path = try std.fmt.allocPrintSentinel(scratch, "{s}/{s}", .{ new_sessions, core.session_migrate.MIGRATION_LOCK_NAME }, 0);
        const lock = pfs.open(lock_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
        try std.testing.expect(lock >= 0);
        var held = true;
        defer if (held) pfs.close(lock);
        try pfs.tryLockExclusive(lock);

        var server = try harness.MockServer.startCassette(&.{REPLY_ONE}, 0);
        defer server.stop();
        var child = try std.process.spawn(std.testing.io, .{
            .argv = &.{
                "/usr/bin/env",
                "-i",
                try std.fmt.allocPrint(scratch, "HOME={s}", .{home}),
                "PATH=/usr/bin:/bin",
                "METASK_API_KEY=test-key",
                "METACODES_KG_AUTOSTART=0",
                "METACODES_JEV_URL=off",
                "METACODES_NO_PROBE=1",
                "TTY_SKIP_MODEL=1",
                case.cli,
                "--model",
                "test-model",
                "--base-url",
                try server.urlOwned(scratch),
                "--resume",
                sid,
                "-p",
                "said after the update",
            },
            .cwd = .{ .path = case.work },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
        });
        var told: std.ArrayList(u8) = .empty;
        {
            const stderr = child.stderr.?;
            defer {
                stderr.close(std.testing.io);
                child.stderr = null;
            }
            var buf: [4096]u8 = undefined;
            while (true) {
                const n = pfs.read(stderr.handle, &buf);
                if (n <= 0) break;
                try told.appendSlice(scratch, buf[0..@intCast(n)]);
                if (lets_go and held and std.mem.indexOf(u8, told.items, "Another process is moving saved sessions") != null) {
                    pfs.close(lock);
                    held = false;
                }
            }
        }
        const term = try child.wait(std.testing.io);
        errdefer std.debug.print("{s}\n", .{told.items});

        try std.testing.expectEqual(@as(usize, 2), try countSessionDirEntries(old_dir));
        try std.testing.expectEqualStrings(meta, try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ old_dir, "meta.json" }), scratch, .limited(65536)));
        try std.testing.expectEqualStrings(saved, try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ old_dir, "transcript.jsonl" }), scratch, .limited(65536)));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, told.items, "Another process is moving saved sessions"));
        if (lets_go) {
            try std.testing.expectEqual(@as(u8, 0), term.exited);
            const written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ new_dir, "transcript.jsonl" }), scratch, .limited(65536));
            for ([_][]const u8{ "said before the update", "said after the update", "first reply" }) |part|
                try std.testing.expect(std.mem.indexOf(u8, written, part) != null);
        } else {
            try std.testing.expectEqual(@as(u8, 1), term.exited);
            try std.testing.expect(std.mem.indexOf(u8, told.items, "saved sessions are being moved to the shared directory; try again in a moment") != null);
            try std.testing.expect(!pathExists(new_dir));
            try std.testing.expectEqual(@as(usize, 0), server.requestCount());
        }
    }
}

const ResumingCli = struct {
    child: std.process.Child,
    prompt: []const u8,
    told: std.ArrayList(u8) = .empty,
    waits: std.atomic.Value(bool) = .init(false),
    listener: std.Thread = undefined,

    fn start(self: *ResumingCli, case: *CliProcessCase, home: []const u8, url: []const u8, sid: []const u8, prompt: []const u8) !void {
        self.* = .{
            .prompt = prompt,
            .child = try std.process.spawn(std.testing.io, .{
                .argv = &.{
                    "/usr/bin/env",
                    "-i",
                    try std.fmt.allocPrint(case.arena_state.allocator(), "HOME={s}", .{home}),
                    "PATH=/usr/bin:/bin",
                    "METASK_API_KEY=test-key",
                    "METACODES_KG_AUTOSTART=0",
                    "METACODES_JEV_URL=off",
                    "METACODES_NO_PROBE=1",
                    "TTY_SKIP_MODEL=1",
                    case.cli,
                    "--model",
                    "test-model",
                    "--base-url",
                    url,
                    "--resume",
                    sid,
                    "-p",
                    prompt,
                },
                .cwd = .{ .path = case.work },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .pipe,
            }),
        };
        self.listener = try std.Thread.spawn(.{}, listen, .{self});
    }

    fn listen(self: *ResumingCli) void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = pfs.read(self.child.stderr.?.handle, &buf);
            if (n <= 0) return;
            self.told.appendSlice(std.heap.page_allocator, buf[0..@intCast(n)]) catch return;
            if (std.mem.indexOf(u8, self.told.items, "Another process is moving saved sessions") != null) self.waits.store(true, .release);
        }
    }

    fn finish(self: *ResumingCli) !u8 {
        self.listener.join();
        const term = try self.child.wait(std.testing.io);
        return switch (term) {
            .exited => |code| code,
            else => error.CliCrashed,
        };
    }
};

test "L2 CLI session_migrate: two processes that resume one earlier session at once leave one copy that is written, and it holds the turns of those that got it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var case: CliProcessCase = undefined;
    if (!try case.init()) return error.SkipZigTest;
    defer case.deinit();
    const scratch = case.arena_state.allocator();
    const home = try std.fs.path.join(scratch, &.{ case.root, "home" });
    const old_state = try std.fs.path.join(scratch, &.{ home, ".metacodes" });
    const new_sessions = try std.fs.path.join(scratch, &.{ home, ".metask", "sessions" });
    try core.util_fs.mkdirParents(new_sessions);
    const sid = "a101a101a101a101a1010020";
    const meta = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":1000,\"message_count\":1,\"title_guess\":\"for two\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const saved = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"said before the update\"}]}\n";
    const old_dir = try seedCliSessionFiles(scratch, old_state, case.work, sid, meta, saved);
    const new_dir = try core.transcript.sessionDir(scratch, .{ .path = new_sessions }, case.work, core.session_id.SessionId.fromSlice(sid).?);
    const lock_path = try std.fmt.allocPrintSentinel(scratch, "{s}/{s}", .{ new_sessions, core.session_migrate.MIGRATION_LOCK_NAME }, 0);
    const lock = pfs.open(lock_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(lock >= 0);
    var held = true;
    defer if (held) pfs.close(lock);
    try pfs.tryLockExclusive(lock);
    var server = try harness.MockServer.startCassette(&.{REPLY_ONE}, 100);
    defer server.stop();
    const url = try server.urlOwned(scratch);

    var clis: [2]ResumingCli = undefined;
    try clis[0].start(&case, home, url, sid, "said by the first");
    try clis[1].start(&case, home, url, sid, "said by the second");
    const deadline = core.util_time.nowMs() + 9_000;
    while (!(clis[0].waits.load(.acquire) and clis[1].waits.load(.acquire)) and core.util_time.nowMs() < deadline) core.util_time.sleepMs(10);
    const both_waited = clis[0].waits.load(.acquire) and clis[1].waits.load(.acquire);
    pfs.close(lock);
    held = false;
    var codes: [2]u8 = undefined;
    for (&clis, &codes) |*cli, *code| code.* = try cli.finish();
    defer for (&clis) |*cli| cli.told.deinit(std.heap.page_allocator);
    errdefer for (&clis, codes) |*cli, code| std.debug.print("exit {d}: {s}\n", .{ code, cli.told.items });

    try std.testing.expect(both_waited);
    try std.testing.expect(codes[0] == 0 or codes[1] == 0);
    try std.testing.expectEqual(@as(usize, 2), try countSessionDirEntries(old_dir));
    try std.testing.expectEqualStrings(saved, try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ old_dir, "transcript.jsonl" }), scratch, .limited(65536)));
    const written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(scratch, &.{ new_dir, "transcript.jsonl" }), scratch, .limited(65536));
    try std.testing.expect(std.mem.startsWith(u8, written, saved));
    for (&clis, codes) |*cli, code| {
        try std.testing.expect(code == 0 or code == 1);
        try std.testing.expectEqual(@as(usize, if (code == 0) 1 else 0), std.mem.count(u8, written, cli.prompt));
        if (code == 1) try std.testing.expect(std.mem.indexOf(u8, cli.told.items, "cannot resume session") != null);
    }
}

test "L2 CLI headless -p --resume stays restricted to the current folder even when another folder has folder.json" {
    var case: CliProcessCase = undefined;
    if (!try case.init()) return error.SkipZigTest;
    defer case.deinit();
    const scratch = case.arena_state.allocator();

    const other_work = try std.fs.path.join(scratch, &.{ case.root, "other-folder" });
    try core.util_fs.mkdirParents(other_work);
    const sid_other = "b202b202b202b202b2020001";
    const meta = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":2000,\"message_count\":1,\"title_guess\":\"only in other folder\",\"compact_boundary\":0,\"compact_summary\":null}\n";
    const saved = "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"only in other folder\"}]}\n";
    _ = try seedCliSessionFiles(scratch, case.state, other_work, sid_other, meta, saved);
    core.transcript.ensureFolderRecord(scratch, .{ .path = case.state }, other_work);

    var server = try harness.MockServer.startCassette(&.{REPLY_ONE}, 0);
    defer server.stop();
    const url = try server.urlOwned(scratch);

    const res = try case.run(&.{
        "--resume",
        "only in other folder",
        "--model",
        "test-model",
        "--base-url",
        url,
        "-p",
        "continue",
    });
    try std.testing.expect(res.exit_code != 0);
    try std.testing.expect(server.requestAt(0) == null);
}
