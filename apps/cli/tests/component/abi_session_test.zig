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
    action: enum { none, abort, background } = .none,
    session: ?*cc.abi_session.Session = null,
    poll_on_start: bool = false,
    poll_refused: bool = false,
    stream_begins: usize = 0,
    diagnostic_events: usize = 0,
    idle_events: usize = 0,
    mode_changes: usize = 0,
    queued: ?[]const u8 = null,
    queued_run: u64 = 0,
    input_failure: ?anyerror = null,
    background_refused: bool = false,

    fn onEvent(ctx: *anyopaque, run_id: u64, event: *const sdk.CoreEvent, _: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        if (event.* == .run_state and event.run_state.phase == .starting) {
            if (self.poll_on_start) {
                self.poll_on_start = false;
                self.session.?.pollEvents() catch |err| {
                    self.poll_refused = err == error.Refused;
                };
            }
            const action = self.action;
            self.action = .none;
            switch (action) {
                .none => {},
                .abort => self.session.?.abort(run_id),
                .background => self.session.?.requestBackground(run_id) catch {
                    self.background_refused = true;
                },
            }
        }
        const terminal = event.* == .run_state and switch (event.run_state.phase) {
            .finalizing, .completed, .failed, .aborted, .poisoned => true,
            else => false,
        };
        if (!terminal and run_id == self.queued_run) if (self.queued) |text| {
            self.queued = null;
            _ = self.session.?.submitInput(run_id, 2, text) catch |err| {
                self.input_failure = err;
            };
        };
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
    recorder.queued = "queued input through ABI";
    recorder.queued_run = 1;
    const result = try session.runInputs(1, &.{ "hello", "batched input through ABI" }, options);
    recorder.queued_run = 0;
    try std.testing.expect(recorder.input_failure == null);
    try std.testing.expectEqual(@as(u32, 2), result.input_adopted_count);
    try std.testing.expectEqual(@as(u32, 2), session.last_input_counts.accepted);
    try std.testing.expectEqual(@as(u32, 2), session.last_input_counts.adopted);
    try std.testing.expect(recorder.queued == null);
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
    try std.testing.expectEqualStrings("hello", listing.value.sessions[0].display_label);
    try std.testing.expectEqualStrings("test-model", listing.value.sessions[0].model);

    var resolved_latest = try session.resolveSavedSession(a, root, .{ .latest = true });
    defer resolved_latest.deinit();
    try std.testing.expectEqualStrings(session.session_id, resolved_latest.value.session_id);
    try std.testing.expectEqualStrings("hello", resolved_latest.value.display_label);

    var resolved_title = try session.resolveSavedSession(a, root, .{ .query = "hello" });
    defer resolved_title.deinit();
    try std.testing.expectEqualStrings(session.session_id, resolved_title.value.session_id);

    var resolved_full_id = try session.resolveSavedSession(a, root, .{ .query = session.session_id });
    defer resolved_full_id.deinit();
    try std.testing.expectEqualStrings(session.session_id, resolved_full_id.value.session_id);

    try std.testing.expectError(error.Refused, session.resolveSavedSession(a, root, .{ .query = "1" }));
    try std.testing.expect(std.mem.indexOf(u8, session.lastRefusal(), session.session_id) == null);
    try std.testing.expectError(error.Refused, session.resolveSavedSession(a, root, .{ .query = session.session_id[0..12] }));
    try std.testing.expect(std.mem.indexOf(u8, session.lastRefusal(), session.session_id) == null);
    try std.testing.expectError(error.Refused, session.resolveSavedSession(a, root, .{ .query = "missing" }));
    try std.testing.expect(std.mem.indexOf(u8, session.lastRefusal(), session.session_id) == null);
    var snapshot = try cc.transcript.Snapshot.read(a, api, runtime.?, root, session.session_id, 1);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings(session.session_id, snapshot.session_id);
    try std.testing.expectEqual(@as(usize, 4), snapshot.messages.len);
    try std.testing.expectEqual(@as(usize, 2), snapshot.messages[0].blocks.len);
    try std.testing.expectEqualStrings("hello", snapshot.messages[0].blocks[1].text.text);
    try std.testing.expectEqualStrings("batched input through ABI", snapshot.messages[1].blocks[0].text.text);
    try std.testing.expectEqualStrings("queued input through ABI", snapshot.messages[2].blocks[0].text.text);
    try std.testing.expectEqualStrings("done", snapshot.messages[3].blocks[0].text.text);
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

    recorder.action = .abort;
    const interrupted = try session.runText(3, "interrupted input", options);
    try std.testing.expectEqual(wire.STOP_ABORTED, interrupted.stop_reason_code);

    recorder.action = .background;
    const backgrounded = try session.runText(4, "background input", options);
    try std.testing.expectEqual(wire.STOP_BACKGROUNDED, backgrounded.stop_reason_code);
    try std.testing.expect(!recorder.background_refused);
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

fn seedAbiVectorSession(
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    cwd: []const u8,
    id: []const u8,
    title_guess: []const u8,
    custom_title: []const u8,
    created_at_ms: i64,
    last_modified_ns: i64,
    creator_product: []const u8,
    writer_product: []const u8,
    archived: bool,
) !void {
    const core = @import("test_core");
    const sid = core.session_id.SessionId.fromSlice(id) orelse return error.InvalidSessionId;
    const canon_cwd = try core.transcript.canonicalSessionCwd(allocator, cwd);
    defer allocator.free(canon_cwd);
    const dir = try core.transcript.sessionDir(allocator, .{ .path = state_dir }, canon_cwd, sid);
    defer allocator.free(dir);
    try core.util_fs.mkdirParents(dir);

    const meta = try std.json.Stringify.valueAlloc(allocator, .{
        .format_version = @as(u32, 1),
        .writer_product = writer_product,
        .creator_product = creator_product,
        .kernel_version = "0.23.0",
        .model = "test-model",
        .created_at_ms = created_at_ms,
        .last_modified_ns = last_modified_ns,
        .message_count = @as(usize, 2),
        .title_guess = title_guess,
        .custom_title = custom_title,
        .archived = archived,
        .compact_boundary = @as(usize, 0),
        .compact_summary = @as(?[]const u8, null),
    }, .{});
    defer allocator.free(meta);

    const meta_path = try std.fs.path.join(allocator, &.{ dir, "meta.json" });
    defer allocator.free(meta_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = meta_path, .data = meta });

    const transcript_path = try std.fs.path.join(allocator, &.{ dir, "transcript.jsonl" });
    defer allocator.free(transcript_path);
    const body = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"hi\"}]}\n{\"role\":\"assistant\",\"blocks\":[{\"type\":\"text\",\"text\":\"ok\"}]}\n";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = transcript_path, .data = body });
}

test "L2 abi_session: thin consumer forwards list and resolve to rev 37 ABI matching resume_resolve_vectors.json" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    state_root.resetForTest();
    defer state_root.resetForTest();
    abi.runtime_settings.resetForTest();
    defer abi.runtime_settings.resetForTest();

    const a = std.testing.allocator;
    const fixture_bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "tests/fixtures/resume_resolve_vectors.json", a, .limited(2 * 1024 * 1024));
    defer a.free(fixture_bytes);
    var fixture = try std.json.parseFromSlice(std.json.Value, a, fixture_bytes, .{});
    defer fixture.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const state = try std.fs.path.join(a, &.{ root, "state" });
    defer a.free(state);
    const work = try std.fs.path.join(a, &.{ root, "work" });
    defer a.free(work);
    try tmp.dir.createDirPath(std.testing.io, "state");
    try tmp.dir.createDirPath(std.testing.io, "work");

    var id_by_name = std.StringHashMap([]const u8).init(a);
    defer id_by_name.deinit();
    for (fixture.value.object.get("dataset").?.array.items) |item_v| {
        const obj = item_v.object;
        try id_by_name.put(obj.get("name").?.string, obj.get("session_id").?.string);
        try seedAbiVectorSession(
            a,
            state,
            work,
            obj.get("session_id").?.string,
            obj.get("title_guess").?.string,
            obj.get("custom_title").?.string,
            @intCast(obj.get("created_at_ms").?.integer),
            @intCast(obj.get("updated_ns").?.integer),
            obj.get("creator_product").?.string,
            obj.get("writer_product").?.string,
            obj.get("archived").?.bool,
        );
    }

    const raw_api = abi.metask_agentcore_get_api(wire.ABI_VERSION_V1) orelse return error.MissingApi;
    const api = try sdk.Api.validate(@ptrCast(@alignCast(raw_api)));
    var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
    settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
    settings.state_dir = sdk.bytesView(state);
    settings.sessions_dir = sdk.bytesView(state);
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
        .workspace_root = work,
        .workspace_home = work,
        .model = "test-model",
        .reload_hooks = false,
    }, .{ .callbacks = .{ .ctx = recorder, .on_event = Recorder.onEvent, .on_ui_request = Recorder.onUiRequest }, .release = Recorder.release });
    defer session.close() catch |err| std.debug.panic("Session destroy refused: {s}", .{@errorName(err)});

    var listed_all = try session.savedSessions(a, work);
    defer listed_all.deinit();
    try std.testing.expectEqual(@as(usize, 19), listed_all.value.sessions.len);
    for (listed_all.value.sessions) |entry| {
        try std.testing.expect(!entry.diverged);
    }

    {
        const s6_id = id_by_name.get("S6").?;
        const legacy_copy = try std.fs.path.join(a, &.{ root, "legacy-s6" });
        defer a.free(legacy_copy);
        try tmp.dir.createDirPath(std.testing.io, "legacy-s6");
        const state_body = try std.fmt.allocPrint(
            a,
            "metacodes-session-migration-v1\nlegacy={s}\nfingerprint=0000000000000001\ndiverged={s}:{s}\n",
            .{ legacy_copy, s6_id, legacy_copy },
        );
        defer a.free(state_body);
        const state_file = try std.fs.path.join(a, &.{ state, ".migration-state" });
        defer a.free(state_file);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = state_file, .data = state_body });
        defer std.Io.Dir.cwd().deleteFile(std.testing.io, state_file) catch {};

        var listed_div = try session.savedSessionsFiltered(a, work, .{ .source = "metawork", .query = "build" });
        defer listed_div.deinit();
        try std.testing.expectEqual(@as(usize, 1), listed_div.value.sessions.len);
        try std.testing.expectEqualStrings(s6_id, listed_div.value.sessions[0].session_id);
        try std.testing.expect(listed_div.value.sessions[0].diverged);

        try tmp.dir.deleteDir(std.testing.io, "legacy-s6");
        var listed_cleared = try session.savedSessionsFiltered(a, work, .{ .source = "metawork", .query = "build" });
        defer listed_cleared.deinit();
        try std.testing.expectEqual(@as(usize, 1), listed_cleared.value.sessions.len);
        try std.testing.expect(!listed_cleared.value.sessions[0].diverged);
    }

    var listed_metawork = try session.savedSessionsFiltered(a, work, .{ .source = "metawork", .query = "build" });
    defer listed_metawork.deinit();
    try std.testing.expectEqual(@as(usize, 1), listed_metawork.value.sessions.len);
    try std.testing.expectEqualStrings(id_by_name.get("S6").?, listed_metawork.value.sessions[0].session_id);

    for (fixture.value.object.get("resolve_vectors").?.array.items) |vec_v| {
        const obj = vec_v.object;
        if (obj.get("empty_dataset")) |ed| if (ed.bool) continue;
        const vid = obj.get("id").?.string;
        if (std.mem.eql(u8, vid, "V5") or std.mem.eql(u8, vid, "V6") or std.mem.eql(u8, vid, "V7") or
            std.mem.eql(u8, vid, "V15") or std.mem.eql(u8, vid, "V19") or std.mem.eql(u8, vid, "V22")) continue;
        const latest = if (obj.get("latest")) |v| v.bool else false;
        const query = if (obj.get("query")) |v| v.string else "";
        const include_archived = if (obj.get("include_archived")) |v| v.bool else false;
        const expect_kind = obj.get("expect_kind").?.string;

        if (std.mem.eql(u8, expect_kind, "one")) {
            var resolved = try session.resolveSavedSession(a, work, .{
                .query = query,
                .latest = latest,
                .include_archived = include_archived,
            });
            defer resolved.deinit();
            const want_id = id_by_name.get(obj.get("expect_name").?.string).?;
            try std.testing.expectEqualStrings(want_id, resolved.value.session_id);
        } else {
            try std.testing.expectError(error.Refused, session.resolveSavedSession(a, work, .{
                .query = query,
                .latest = latest,
                .include_archived = include_archived,
            }));
            if (std.mem.eql(u8, expect_kind, "ambiguous")) {
                if (obj.get("expect_error_contains")) |subs| {
                    if (!std.mem.eql(u8, vid, "V4")) {
                        for (subs.array.items) |sub| {
                            try std.testing.expect(std.mem.indexOf(u8, session.lastRefusal(), sub.string) != null);
                        }
                    }
                }
                try std.testing.expect(std.mem.indexOf(u8, session.lastRefusal(), id_by_name.get("S5").?) == null);
            }
        }
    }
}
