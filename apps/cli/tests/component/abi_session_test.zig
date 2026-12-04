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

    fn onEvent(ctx: *anyopaque, _: u64, event: *const sdk.CoreEvent, _: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.events += 1;
        if (event.* == .text_chunk) self.text.appendSlice(self.gpa, event.text_chunk) catch {};
    }

    fn onUiRequest(_: *anyopaque, _: u64, _: *const sdk.UiRequest, _: std.mem.Allocator) cc.abi_session.UiResult {
        return .unavailable;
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

    var recorder: Recorder = .{ .gpa = a };
    defer recorder.text.deinit(a);
    const session = cc.abi_session.Session.open(a, api, runtime.?, .{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
        .api_key = "test-key",
        .base_url = url,
        .workspace_root = root,
        .workspace_home = root,
        .model = "test-model",
        .run_policy_json = "{\"project_instructions\":true}",
        .reload_hooks = false,
    }, .{ .ctx = &recorder, .on_event = Recorder.onEvent, .on_ui_request = Recorder.onUiRequest }) catch |err| {
        std.debug.print("refused: {s}\n", .{diagnostic.ptr.?[0..diagnostic.len]});
        return err;
    };
    defer session.close();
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
    const usage = session.usageTotals();
    try std.testing.expectEqual(@as(u64, 7), usage.input_tokens);
    try std.testing.expect(usage.output_tokens > 0);

    var projects = try tmp.dir.openDir(std.testing.io, "state/projects", .{ .iterate = true });
    defer projects.close(std.testing.io);
    var walker = try projects.walk(a);
    defer walker.deinit();
    var saved = false;
    while (try walker.next(std.testing.io)) |entry| {
        if (std.mem.eql(u8, entry.basename, "transcript.jsonl") and std.mem.indexOf(u8, entry.path, session.session_id) != null) saved = true;
    }
    try std.testing.expect(saved);
}
