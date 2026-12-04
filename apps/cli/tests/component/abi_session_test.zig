const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const abi = @import("agentcore-abi");
const sdk = @import("agentcore-sdk");
const cc = @import("cc");
const state_root = @import("metacodes-base").util.state_root;
const wire = sdk.types;

const REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const Recorder = struct {
    events: usize = 0,
    text: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    session: ?*cc.abi_session.Session = null,
    poll_on_start: bool = false,
    poll_refused: bool = false,
    stream_begins: usize = 0,
    diagnostic_events: usize = 0,
    idle_events: usize = 0,
    mode_changes: usize = 0,

    fn onEvent(ctx: *anyopaque, run_id: u64, event: *const sdk.CoreEvent, _: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        if (event.* == .run_state and event.run_state.phase == .starting and self.poll_on_start) {
            self.poll_on_start = false;
            self.session.?.pollEvents() catch |err| {
                self.poll_refused = err == error.Refused;
            };
        }
        self.events += 1;
        if (run_id == 0) self.idle_events += 1;
        if (event.* == .stream_begin) self.stream_begins += 1;
        if (event.* == .diag_turn_begin) self.diagnostic_events += 1;
        if (event.* == .config_changed) self.mode_changes += 1;
        if (event.* == .text_chunk) self.text.appendSlice(self.gpa, event.text_chunk) catch {};
    }

    fn onUiRequest(_: *anyopaque, _: u64, _: *const sdk.UiRequest, _: std.mem.Allocator) cc.abi_session.UiResult {
        return .unavailable;
    }

    fn release(ctx: *anyopaque) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        const gpa = self.gpa;
        self.text.deinit(gpa);
        gpa.destroy(self);
    }
};

test "L2 abi_session: a host Session runs a prompt, mirrors model, id and usage, and saves its transcript" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    state_root.resetForTest();
    defer state_root.resetForTest();
    abi.runtime_settings.resetForTest();
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const state = try std.fs.path.join(a, &.{ root, "state" });
    defer a.free(state);
    defer abi.runtime_settings.resetForTest();

    var server = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    const raw_api = abi.metask_agentcore_get_api(wire.ABI_VERSION_V1) orelse return error.MissingApi;
    const api = try sdk.Api.validate(@ptrCast(@alignCast(raw_api)));
    var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
    settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
    settings.state_dir = sdk.bytesView(state);
    var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
    runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
    runtime_config.settings = &settings;
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    var runtime: ?*wire.RuntimeHandle = null;
    try std.testing.expectEqual(wire.STATUS_OK, api.runtime().create()(&runtime_config, null, &runtime, &diagnostic));
    defer _ = api.runtime().destroy()(runtime, &diagnostic);

    const recorder = try a.create(Recorder);
    recorder.* = .{ .gpa = a };
    const session = try cc.abi_session.Session.open(a, api, runtime.?, .{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
        .api_key = "test-key",
        .base_url = url,
        .workspace_root = root,
        .workspace_home = root,
        .model = "test-model",
        .run_policy_json = "{\"project_instructions\":true}",
        .reload_hooks = false,
        .callback_flags = wire.CALLBACK_FLAGS_ALL,
    }, .{ .callbacks = .{ .ctx = recorder, .on_event = Recorder.onEvent, .on_ui_request = Recorder.onUiRequest }, .release = Recorder.release });
    defer session.close() catch |err| std.debug.panic("Session destroy refused: {s}", .{@errorName(err)});
    recorder.session = session;
    recorder.poll_on_start = true;
    try std.testing.expectEqualStrings("test-model", session.model);
    try std.testing.expectEqual(@as(usize, 24), session.session_id.len);
    try std.testing.expectEqual(sdk.protocol.PermissionMode.full_access, session.permission_mode);

    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 2;
    const result = try session.runText(1, "hello", options);
    try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
    try std.testing.expect(recorder.events > 0);
    try std.testing.expectEqualStrings("done", recorder.text.items);
    try std.testing.expect(recorder.poll_refused);
    try std.testing.expect(recorder.stream_begins > 0);
    try std.testing.expect(recorder.diagnostic_events > 0);
    const usage = session.usageTotals();
    try std.testing.expectEqual(@as(u64, 7), usage.input_tokens);
    try std.testing.expect(usage.output_tokens > 0);

    try session.setPermissionMode(wire.PERMISSION_DONT_ASK);
    try std.testing.expectEqual(@as(usize, 1), recorder.mode_changes);
    try std.testing.expectEqual(@as(usize, 1), recorder.idle_events);
    try std.testing.expectEqual(.dont_ask, session.permission_mode);
    try session.setPermissionMode(wire.PERMISSION_DONT_ASK);
    try std.testing.expectEqual(@as(usize, 1), recorder.mode_changes);
    try session.setPermissionMode(wire.PERMISSION_FULL_ACCESS);
    try std.testing.expectEqual(@as(usize, 2), recorder.mode_changes);
    try session.pollEvents();
    const idle_after_poll = recorder.idle_events;
    try session.pollEvents();
    try std.testing.expectEqual(idle_after_poll, recorder.idle_events);

    var projects = try tmp.dir.openDir(std.testing.io, "state/projects", .{ .iterate = true });
    defer projects.close(std.testing.io);
    var walker = try projects.walk(a);
    defer walker.deinit();
    var saved = false;
    while (try walker.next(std.testing.io)) |entry| {
        if (std.mem.eql(u8, entry.basename, "transcript.jsonl") and std.mem.indexOf(u8, entry.path, session.session_id) != null) saved = true;
    }
    try std.testing.expect(saved);

    const muted_recorder = try a.create(Recorder);
    muted_recorder.* = .{ .gpa = a };
    const muted = try cc.abi_session.Session.open(a, api, runtime.?, .{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
        .api_key = "test-key",
        .base_url = url,
        .workspace_root = root,
        .workspace_home = root,
        .model = "test-model",
        .new_session_id = "333333333333333333333333",
        .reload_hooks = false,
    }, .{ .callbacks = .{ .ctx = muted_recorder, .on_event = Recorder.onEvent, .on_ui_request = Recorder.onUiRequest }, .release = Recorder.release });
    defer muted.close() catch |err| std.debug.panic("muted Session destroy refused: {s}", .{@errorName(err)});
    try muted.setPermissionMode(wire.PERMISSION_DONT_ASK);
    try muted.pollEvents();
    try std.testing.expectEqual(@as(usize, 0), muted_recorder.events);
    try std.testing.expect(server.requestAt(1) == null);
}

test "L2 abi_session: failed initialization retains callbacks on destroy refusal and Runtime shutdown retries them" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Gate = @import("../helpers/abi_destroy_gate.zig").Gate;
    const a = std.testing.allocator;
    state_root.resetForTest();
    defer state_root.resetForTest();
    abi.runtime_settings.resetForTest();
    defer abi.runtime_settings.resetForTest();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    var gate: Gate = undefined;
    defer gate.deinit();
    try cc.kernel_runtime.start(.{ .state_dir = root, .release_layout = false, .quiet_stderr = true });
    defer @import("platform").process.stopSharingSpawnLockForTest();
    defer cc.kernel_runtime.stop();
    const kernel = cc.kernel_runtime.started().?;
    gate.install(kernel.api, wire.STATUS_BUSY);
    defer gate.status = wire.STATUS_OK;
    const Resource = struct {
        journal: @import("metacodes-base").util.event_journal.EventJournal,
        releases: *usize,
        fn release(ctx: *anyopaque, gpa: std.mem.Allocator) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.releases.* += 1;
            self.journal.deinit();
            gpa.destroy(self);
        }
    };
    var releases: usize = 0;
    const resource = try a.create(Resource);
    resource.* = .{ .journal = @FieldType(Resource, "journal").init(a), .releases = &releases };
    const resources = try cc.web_abi_host.OwnedBackend.adopt(a, &resource.journal, resource, Resource.release);
    const wanted = "00000000000000aa00000010";
    try std.testing.expectError(error.Refused, cc.abi_session.Session.open(a, try gate.api(), kernel.runtime, .{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .permission_mode_code = wire.PERMISSION_DEFAULT,
        .api_key = "test-key",
        .workspace_root = root,
        .workspace_home = root,
        .model = "test-model",
        .run_policy_json = "[]",
        .new_session_id = wanted,
    }, resources.callbacks()));
    try std.testing.expectEqual(@as(usize, 0), releases);
    try std.testing.expect(cc.abi_session.hasDeferredSessionId(kernel.runtime, wanted));
    cc.kernel_runtime.stop();
    try std.testing.expect(cc.kernel_runtime.started() != null);
    try std.testing.expectEqual(@as(usize, 0), releases);
    gate.status = wire.STATUS_INVALID_STATE;
    try std.testing.expect(!cc.abi_session.retryDeferredCloses());
    try std.testing.expectEqual(@as(usize, 0), releases);
    const callbacks = gate.callbacks.?;
    const notification = try std.json.Stringify.valueAlloc(a, sdk.CoreEvent{ .notification = .{ .message = "retained callback" } }, .{});
    defer a.free(notification);
    const before = resource.journal.count();
    try std.testing.expectEqual(wire.EVENT_CONTINUE, callbacks.on_event.?(callbacks.ctx, null, sdk.bytesView(notification)));
    try std.testing.expectEqual(before + 1, resource.journal.count());
    gate.status = wire.STATUS_OK;
    cc.kernel_runtime.stop();
    try std.testing.expect(cc.kernel_runtime.started() == null);
    try std.testing.expectEqual(@as(usize, 1), releases);
    try std.testing.expect(!cc.abi_session.hasDeferredSessionId(kernel.runtime, wanted));
}
