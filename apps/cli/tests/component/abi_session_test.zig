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
    adapter: ?*cc.repl_abi_host.Adapter = null,
    control: ?*cc.repl_abi_host.RunControl = null,
    action: enum { none, abort, background } = .none,
    session: ?*cc.abi_session.Session = null,
    poll_on_start: bool = false,
    poll_refused: bool = false,
    stream_begins: usize = 0,
    diagnostic_events: usize = 0,
    idle_events: usize = 0,
    mode_changes: usize = 0,

    fn onEvent(ctx: *anyopaque, run_id: u64, event: *const sdk.CoreEvent, bytes: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        if (event.* == .run_state and event.run_state.phase == .starting) {
            if (self.poll_on_start) {
                self.poll_on_start = false;
                self.session.?.pollEvents() catch |err| {
                    self.poll_refused = err == error.Refused;
                };
            }
            if (self.control) |control| {
                const action = self.action;
                self.action = .none;
                const target = control.input();
                switch (action) {
                    .none => {},
                    .abort => target.abort(target.ctx),
                    .background => target.background(target.ctx),
                }
            }
        }
        if (self.adapter) |adapter| {
            const host = adapter.host();
            host.on_event(host.ctx, run_id, event, bytes);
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

    fn notify(_: *anyopaque, _: []const u8) void {}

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
    const builtins = [_]wire.BytesViewV1{sdk.bytesView("Bash")};
    runtime_config.builtin_tools = &builtins;
    runtime_config.builtin_tool_count = builtins.len;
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
        .allowed_tools = &.{"Bash"},
        .new_session_id = "111111111111111111111111",
        .run_control_flags = wire.RUN_CONTROL_RECORD_ABANDONED,
        .run_journal_mode_code = wire.RUN_JOURNAL_DURABLE_WORKSPACE,
        .run_policy_json = "{\"project_instructions\":true}",
        .reload_hooks = false,
        .callback_flags = wire.CALLBACK_FLAGS_ALL,
    }, .{ .callbacks = .{ .ctx = recorder, .on_event = Recorder.onEvent, .on_ui_request = Recorder.onUiRequest }, .release = Recorder.release });
    defer session.close() catch |err| std.debug.panic("Session destroy refused: {s}", .{@errorName(err)});
    recorder.session = session;
    recorder.poll_on_start = true;
    try std.testing.expectEqualStrings("test-model", session.model);
    try std.testing.expectEqual(@as(usize, 24), session.session_id.len);
    try std.testing.expectEqualStrings("111111111111111111111111", session.session_id);
    try std.testing.expectEqual(sdk.protocol.PermissionMode.full_access, session.permission_mode);

    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 2;
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    try std.testing.expect(queue.push("queued input through ABI"));
    var pending = cc.repl_run_inputs.Pending.init(a, &queue, 2);
    defer pending.deinit();
    var adapter: cc.repl_abi_host.Adapter = .{ .notifications = .{ .ctx = recorder, .send = Recorder.notify } };
    recorder.adapter = &adapter;
    defer recorder.adapter = null;
    adapter.beginRun(session, 1, &pending);
    const result = try session.runInputs(1, &.{ "hello", "batched input through ABI" }, options);
    try adapter.finishRun();
    try std.testing.expect(adapter.input_failure == null);
    try std.testing.expectEqual(@as(u32, 2), result.input_adopted_count);
    try std.testing.expectEqual(@as(u32, 2), session.last_input_counts.accepted);
    try std.testing.expectEqual(@as(u32, 2), session.last_input_counts.adopted);
    try std.testing.expectEqual(@as(usize, 0), queue.len());
    const request = server.requestAt(0) orelse return error.MissingRequest;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, request.body(), .{});
    defer parsed.deinit();
    const content = parsed.value.object.get("messages").?.array.items[0].object.get("content").?.array.items;
    const prompt_index = for (content, 0..) |block, index| {
        if (std.mem.eql(u8, "hello", block.object.get("text").?.string)) break index;
    } else return error.MissingPrompt;
    try std.testing.expect(prompt_index + 2 < content.len);
    try std.testing.expectEqualStrings("batched input through ABI", content[prompt_index + 1].object.get("text").?.string);
    try std.testing.expectEqualStrings("queued input through ABI", content[prompt_index + 2].object.get("text").?.string);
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

    const compacted = try session.compact(2);
    try std.testing.expectEqual(wire.COMPACT_NO_CHANGE, compacted.outcome_code);
    var listing = try session.savedSessions(a, root);
    defer listing.deinit();
    try std.testing.expectEqual(@as(usize, 1), listing.value.sessions.len);
    try std.testing.expectEqualStrings(session.session_id, listing.value.resolve("1").?);
    try std.testing.expectEqualStrings(session.session_id, listing.value.resolve(session.session_id[0..12]).?);
    try std.testing.expect(listing.value.resolve("missing") == null);
    try std.testing.expectEqualStrings("test-model", listing.value.sessions[0].model);
    var snapshot = try cc.transcript.Snapshot.read(a, api, runtime.?, root, session.session_id, 1);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings(session.session_id, snapshot.session_id);
    try std.testing.expectEqual(@as(usize, 4), snapshot.messages.len);
    try std.testing.expectEqual(@as(usize, 2), snapshot.messages[0].blocks.len);
    try std.testing.expectEqualStrings("hello", snapshot.messages[0].blocks[1].text.text);
    try std.testing.expectEqualStrings("batched input through ABI", snapshot.messages[1].blocks[0].text.text);
    try std.testing.expectEqualStrings("queued input through ABI", snapshot.messages[2].blocks[0].text.text);
    try std.testing.expectEqualStrings("done", snapshot.messages[3].blocks[0].text.text);
    var replay_arena = std.heap.ArenaAllocator.init(a);
    defer replay_arena.deinit();
    const replayed = try cc.repl_replay.planStored(replay_arena.allocator(), snapshot.messages);
    try std.testing.expectEqual(@as(usize, 4), replayed.len);
    try std.testing.expect(replayed[0] == .prompt);
    try std.testing.expect(replayed[3] == .stream);
    var region = cc.tui_render_region.RenderRegion.init(a, -1, cc.tui_theme.monochrome, .none);
    defer region.deinit();
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    region.sink = &output.writer;
    region.cols = 80;
    try cc.repl_replay.replayStored(a, .{ .region = &region, .theme = &cc.tui_theme.monochrome, .verbose = false }, snapshot.messages);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "done") != null);
    try std.testing.expectError(error.Refused, cc.transcript.Snapshot.read(a, api, runtime.?, root, "222222222222222222222222", 1));
    const shell = session.runShell(a, "printf abi-shell-output") catch |err| {
        std.debug.print("shell refused: {s}\n", .{session.lastRefusal()});
        return err;
    };
    defer a.free(shell);
    try std.testing.expect(std.mem.indexOf(u8, shell, "abi-shell-output") != null);
    var after_shell = try cc.transcript.Snapshot.read(a, api, runtime.?, root, session.session_id, 1);
    defer after_shell.deinit();
    try std.testing.expectEqual(@as(usize, 5), after_shell.messages.len);
    try std.testing.expectEqual(@as(u64, 5), session.message_count);
    try std.testing.expect(std.mem.indexOf(u8, after_shell.messages[4].blocks[0].text.text, "abi-shell-output") != null);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    try std.testing.expectError(error.Refused, session.rewindToUserMessage(0));
    try session.rewindToUserMessage(1);

    var interrupted_control: cc.repl_abi_host.RunControl = .{ .session = session, .id = 3 };
    recorder.control = &interrupted_control;
    defer recorder.control = null;
    recorder.action = .abort;
    const interrupted = try session.runText(3, "interrupted input", options);
    try std.testing.expectEqual(wire.STOP_ABORTED, interrupted.stop_reason_code);

    var background_control: cc.repl_abi_host.RunControl = .{ .session = session, .id = 4 };
    recorder.control = &background_control;
    recorder.action = .background;
    const backgrounded = try session.runText(4, "background input", options);
    try std.testing.expectEqual(wire.STOP_BACKGROUNDED, backgrounded.stop_reason_code);
    try std.testing.expect(!background_control.background_refused.load(.acquire));
    try std.testing.expect(server.requestAt(1) == null);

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

test "L2 abi_session: stored replay respects kernel host markers and joins a truncated answer" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const messages: []const cc.transcript.Message = &.{
        .{ .index = 0, .role = .user, .origin = .participant, .blocks = &.{
            .{ .unknown = "future block" },
            .{ .text = .{ .text = "a question", .host_injected = false } },
            .{ .text = .{ .text = "hidden context", .host_injected = true } },
        } },
        .{ .index = 1, .role = .user, .origin = .participant, .blocks = &.{.{ .text = .{ .text = "hidden by the kernel", .host_injected = true } }} },
        .{ .index = 2, .role = .assistant, .origin = .participant, .blocks = &.{.{ .text = .{ .text = "The answer", .host_injected = false } }} },
        .{ .index = 3, .role = .user, .origin = .host, .blocks = &.{.{ .text = .{ .text = "Your previous response was cut off by the token limit. Continue exactly where you left off, without repeating.", .host_injected = true } }} },
        .{ .index = 4, .role = .assistant, .origin = .participant, .blocks = &.{.{ .text = .{ .text = " continues.", .host_injected = false } }} },
    };
    const steps = try cc.repl_replay.planStored(arena.allocator(), messages);
    try std.testing.expectEqual(@as(usize, 4), steps.len);
    try std.testing.expect(steps[0] == .prompt);
    try std.testing.expectEqual(@as(usize, 1), steps[0].prompt.len);
    try std.testing.expectEqualStrings("a question", steps[0].prompt[0].text.text);
    try std.testing.expect(steps[1] == .stream);
    try std.testing.expect(steps[2] == .continuation);
    try std.testing.expect(steps[3] == .stream);
}

fn refusedInput(_: ?*wire.SessionHandle, run_id: u64, _: ?*const wire.RunInputV1, _: ?*const wire.RunOptionsV1, out: ?*wire.RunResultV1, diagnostic: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    out.?.* = std.mem.zeroes(wire.RunResultV1);
    if (run_id == 1) {
        out.?.input_accepted_count = 2;
        out.?.input_adopted_count = 1;
    }
    diagnostic.?.* = .{ .ptr = null, .len = 0 };
    return wire.STATUS_CORE_ERROR;
}

test "L2 abi_session: a refused Run preserves input counts without carrying them into the next Run" {
    const a = std.testing.allocator;
    const raw_api = abi.metask_agentcore_get_api(wire.ABI_VERSION_V1) orelse return error.MissingApi;
    const api = try sdk.Api.validate(@ptrCast(@alignCast(raw_api)));
    var session_api = api.session().raw.*;
    session_api.run_input = refusedInput;
    var table = api.raw.*;
    table.session = &session_api;
    var recorder: Recorder = .{ .gpa = a };
    defer recorder.text.deinit(a);
    var storage: u8 = 0;
    var session: cc.abi_session.Session = .{
        .gpa = a,
        .api = .{ .raw = &table },
        .runtime = @ptrCast(&storage),
        .handle = @ptrCast(&storage),
        .host = .{ .callbacks = .{ .ctx = &recorder, .on_event = Recorder.onEvent, .on_ui_request = Recorder.onUiRequest }, .release = Recorder.release },
    };
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    try std.testing.expectError(error.Refused, session.runText(1, "input", options));
    try std.testing.expectEqual(@as(u32, 2), session.last_input_counts.accepted);
    try std.testing.expectEqual(@as(u32, 1), session.last_input_counts.adopted);
    try std.testing.expectError(error.Refused, session.runText(2, "input", options));
    try std.testing.expectEqual(@as(u32, 0), session.last_input_counts.accepted);
    try std.testing.expectEqual(@as(u32, 0), session.last_input_counts.adopted);
    session.last_input_counts = .{ .accepted = 2, .adopted = 1 };
    try std.testing.expectError(error.Refused, session.runInputs(3, &.{}, options));
    try std.testing.expectEqual(@as(u32, 0), session.last_input_counts.accepted);
    try std.testing.expectEqual(@as(u32, 0), session.last_input_counts.adopted);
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
