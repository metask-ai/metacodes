const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const abi = @import("agentcore-abi");
const sdk = @import("agentcore-sdk");
const cc = @import("cc");
const state_root = @import("metacodes-base").util.state_root;
const time = @import("metacodes-base").util.time;
const wire = sdk.types;
const a = std.testing.allocator;

fn reply(comptime text: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

fn toolSse(id: []const u8, name: []const u8, args: anytype) ![]u8 {
    const encoded = try std.json.Stringify.valueAlloc(a, args, .{});
    defer a.free(encoded);
    const quoted = try std.json.Stringify.valueAlloc(a, encoded, .{});
    defer a.free(quoted);
    return std.fmt.allocPrint(a, "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"tool\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
        "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
        "data: {{\"type\":\"message_stop\"}}\n\n", .{ id, name, quoted });
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,

    fn init(self: *Fixture) !void {
        return self.initWith(false);
    }

    fn initWith(self: *Fixture, teams: bool) !void {
        return self.initRuntime(teams, 0);
    }

    fn initRuntime(self: *Fixture, teams: bool, preview: @FieldType(wire.RuntimeConfigV1, "preview")) !void {
        state_root.resetForTest();
        abi.runtime_settings.resetForTest();
        self.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = std.heap.ArenaAllocator.init(a),
            .root = undefined,
            .api = undefined,
            .runtime = undefined,
        };
        errdefer self.tmp.cleanup();
        errdefer self.arena.deinit();
        const scratch = self.arena.allocator();
        var path: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try scratch.dupe(u8, path[0..try self.tmp.dir.realPath(std.testing.io, &path)]);
        self.api = try sdk.Api.discover();
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(try std.fs.path.join(scratch, &.{ self.root, "state" }));
        var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
        runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        runtime_config.settings = &settings;
        const tools = [_]wire.BytesViewV1{ sdk.bytesView("Bash"), sdk.bytesView("CronCreate") };
        runtime_config.builtin_tools = &tools;
        runtime_config.builtin_tool_count = tools.len;
        runtime_config.enable_teams = @intFromBool(teams);
        runtime_config.preview = preview;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        var runtime: ?*wire.RuntimeHandle = null;
        try std.testing.expectEqual(wire.STATUS_OK, self.api.runtime().create()(&runtime_config, null, &runtime, &diagnostic));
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

    fn open(self: *Fixture, server: *harness.MockServer, model: []const u8) !cc.repl_foreground.Frontend {
        return cc.repl_foreground.Frontend.open(a, self.api, self.runtime, try self.config(server, model, "00112233445566778899aabb", ""), .{ .ctx = self, .send = ignoreNotice });
    }

    fn config(self: *Fixture, server: *harness.MockServer, model: []const u8, new_id: []const u8, saved_id: []const u8) !cc.abi_session.Config {
        return .{
            .provider_kind_code = wire.PROVIDER_ANTHROPIC,
            .permission_mode_code = wire.PERMISSION_FULL_ACCESS,
            .api_key = "key-first",
            .base_url = try server.urlOwned(self.arena.allocator()),
            .workspace_root = self.root,
            .workspace_home = self.root,
            .model = model,
            .allowed_tools = &.{ "Bash", "CronCreate" },
            .new_session_id = new_id,
            .saved_session_id = saved_id,
            .reload_hooks = false,
        };
    }

    fn ignoreNotice(_: *anyopaque, _: []const u8) void {}
};

fn options() wire.RunOptionsV1 {
    var value = std.mem.zeroes(wire.RunOptionsV1);
    value.struct_size = @sizeOf(wire.RunOptionsV1);
    value.max_turns = 3;
    return value;
}

fn runText(frontend: *cc.repl_foreground.Frontend, text: []const u8) !wire.RunResultV1 {
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var region = cc.tui_render_region.RenderRegion.init(a, -1, cc.tui_theme.monochrome, .none);
    defer region.deinit();
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    region.sink = &output.writer;
    region.cols = 80;
    var backend = cc.tui_backend.TuiBackend.init(&region);
    defer backend.deinit();
    return frontend.run(.{ .text = &.{text} }, options(), &queue, .{ .backend = &backend });
}

const first_id = "00112233445566778899aabb";
const cleared_id = "aabbccddeeff001122334455";

test "L2 REPL /clear starts a new Session with empty context, closes the idle old one, and /resume brings its history back" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{ reply("before answer"), reply("cleared answer"), reply("resumed answer") }, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    _ = try runText(&frontend, "before clear");

    try frontend.replace(try fixture.config(server, "model-first", cleared_id, ""));
    try std.testing.expectEqualStrings(cleared_id, frontend.session().session_id);
    try std.testing.expectEqual(@as(u64, 0), frontend.session().message_count);
    try std.testing.expectEqual(@as(usize, 0), frontend.retiredCount());
    _ = try runText(&frontend, "after clear");
    const cleared = (server.requestAt(1) orelse return error.MissingRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, cleared, "after clear") != null);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "before clear") == null);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "before answer") == null);

    try frontend.replace(try fixture.config(server, "model-first", "", first_id));
    try std.testing.expectEqualStrings(first_id, frontend.session().session_id);
    try std.testing.expectEqual(@as(u64, 2), frontend.session().message_count);
    _ = try runText(&frontend, "after resume");
    const resumed = (server.requestAt(2) orelse return error.MissingRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, resumed, "before clear") != null);
    try std.testing.expect(std.mem.indexOf(u8, resumed, "before answer") != null);
    try std.testing.expect(std.mem.indexOf(u8, resumed, "after resume") != null);
    try std.testing.expect(std.mem.indexOf(u8, resumed, "after clear") == null);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
}

test "L2 REPL /clear keeps the old Session alive while its background shell job runs, and closing the REPL stops it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const start_job = try toolSse("b1", "Bash", .{ .command = "sleep 30", .run_in_background = true, .description = "long job" });
    defer a.free(start_job);
    var server = try harness.MockServer.startCassette(&.{ start_job, reply("started"), reply("fresh") }, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    var closed = false;
    defer if (!closed) frontend.close() catch unreachable;
    _ = try runText(&frontend, "start a long job");
    const old_session = frontend.session();
    const jobs = try old_session.readJobs(a);
    defer a.free(jobs);
    try std.testing.expect(std.mem.indexOf(u8, jobs, "\"status\":\"running\"") != null);

    try frontend.replace(try fixture.config(server, "model-first", cleared_id, ""));
    try std.testing.expectEqual(@as(usize, 1), frontend.retiredCount());
    try std.testing.expectEqualStrings(cleared_id, frontend.session().session_id);
    const still = try old_session.readJobs(a);
    defer a.free(still);
    try std.testing.expect(std.mem.indexOf(u8, still, "\"status\":\"running\"") != null);
    _ = try runText(&frontend, "fresh prompt");
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());

    closed = true;
    try frontend.close();
}

fn scheduledCount(session: *cc.abi_session.Session) !usize {
    const bytes = try session.readJobs(a);
    defer a.free(bytes);
    const parsed = try std.json.parseFromSlice(struct { scheduled: []const std.json.Value }, a, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    return parsed.value.scheduled.len;
}

test "L2 REPL /resume back to a Session that /clear kept alive for its running job reuses it: same id, its history, nothing left retired" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const start_job = try toolSse("b1", "Bash", .{ .command = "sleep 30", .run_in_background = true, .description = "long job" });
    defer a.free(start_job);
    var server = try harness.MockServer.startCassette(&.{ start_job, reply("job started"), reply("cleared answer"), reply("back again") }, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    _ = try runText(&frontend, "start a long job");
    const kept = frontend.session();
    try frontend.replace(try fixture.config(server, "model-first", cleared_id, ""));
    try std.testing.expectEqual(@as(usize, 1), frontend.retiredCount());
    _ = try runText(&frontend, "while cleared");

    try frontend.replace(try fixture.config(server, "model-first", "", first_id));
    try std.testing.expectEqual(kept, frontend.session());
    try std.testing.expectEqualStrings(first_id, frontend.session().session_id);
    try std.testing.expectEqual(@as(usize, 0), frontend.retiredCount());
    _ = try runText(&frontend, "after resume");
    const resumed = (server.requestAt(3) orelse return error.MissingRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, resumed, "start a long job") != null);
    try std.testing.expect(std.mem.indexOf(u8, resumed, "job started") != null);
    try std.testing.expect(std.mem.indexOf(u8, resumed, "after resume") != null);
    try std.testing.expect(std.mem.indexOf(u8, resumed, "while cleared") == null);
}

test "L2 REPL /clear cancels the scheduled tasks of a Session it keeps alive, and its running job goes on" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const schedule = try toolSse("c1", "CronCreate", .{ .prompt = "old reminder", .delaySeconds = 3600, .recurring = false });
    defer a.free(schedule);
    const start_job = try toolSse("b1", "Bash", .{ .command = "sleep 30", .run_in_background = true, .description = "long job" });
    defer a.free(start_job);
    var server = try harness.MockServer.startCassette(&.{ schedule, start_job, reply("both started") }, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    _ = try runText(&frontend, "schedule and start");
    const kept = frontend.session();
    try std.testing.expectEqual(@as(usize, 1), try scheduledCount(kept));

    try frontend.replace(try fixture.config(server, "model-first", cleared_id, ""));
    try std.testing.expectEqual(@as(usize, 1), frontend.retiredCount());
    try std.testing.expectEqual(@as(usize, 0), try scheduledCount(kept));
    const jobs = try kept.readJobs(a);
    defer a.free(jobs);
    try std.testing.expect(std.mem.indexOf(u8, jobs, "\"status\":\"running\"") != null);
    try std.testing.expectEqual(@as(usize, 0), try scheduledCount(frontend.session()));
}

test "L2 REPL Ctrl+B cancels the scheduled tasks of the Session it sends to the background" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const schedule = try toolSse("c1", "CronCreate", .{ .prompt = "old reminder", .delaySeconds = 3600, .recurring = false });
    defer a.free(schedule);
    var server = try harness.MockServer.startCassette(&.{ schedule, reply("scheduled"), reply("background answer") }, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    _ = try runText(&frontend, "schedule it");
    const old = frontend.session();
    try std.testing.expectEqual(@as(usize, 1), try scheduledCount(old));

    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var region = cc.tui_render_region.RenderRegion.init(a, -1, cc.tui_theme.monochrome, .none);
    defer region.deinit();
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    region.sink = &output.writer;
    region.cols = 80;
    var backend = cc.tui_backend.TuiBackend.init(&region);
    defer backend.deinit();
    const Control = struct {
        fn background(_: *anyopaque, control: *cc.repl_abi_host.RunControl) !void {
            const input = control.input();
            input.background(input.ctx);
        }
    };
    const stopped = try frontend.run(.{ .text = &.{"go to the background"} }, options(), &queue, .{
        .backend = &backend,
        .start_input = .{ .ctx = &fixture, .start = Control.background },
    });
    try std.testing.expectEqual(wire.STOP_BACKGROUNDED, stopped.stop_reason_code);
    try frontend.handoff(try fixture.config(server, "model-first", cleared_id, ""), options(), "");
    try std.testing.expectEqual(@as(usize, 1), frontend.backgroundCount());
    try waitBackground(&frontend);
    try std.testing.expect(frontend.background(0) == .completed);
    try std.testing.expectEqual(@as(usize, 0), try scheduledCount(old));
    try std.testing.expectEqual(@as(usize, 0), try scheduledCount(frontend.session()));
}

fn backgroundRun(frontend: *cc.repl_foreground.Frontend, fixture: *Fixture, text: []const u8) !void {
    var queue = cc.repl_msg_queue.MsgQueue.init(a);
    defer queue.deinit();
    var region = cc.tui_render_region.RenderRegion.init(a, -1, cc.tui_theme.monochrome, .none);
    defer region.deinit();
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    region.sink = &output.writer;
    region.cols = 80;
    var backend = cc.tui_backend.TuiBackend.init(&region);
    defer backend.deinit();
    const Control = struct {
        fn background(_: *anyopaque, control: *cc.repl_abi_host.RunControl) !void {
            const input = control.input();
            input.background(input.ctx);
        }
    };
    const stopped = try frontend.run(.{ .text = &.{text} }, options(), &queue, .{
        .backend = &backend,
        .start_input = .{ .ctx = fixture, .start = Control.background },
    });
    try std.testing.expectEqual(wire.STOP_BACKGROUNDED, stopped.stop_reason_code);
}

fn waitBackground(frontend: *cc.repl_foreground.Frontend) !void {
    const deadline = time.nowMs() + 10_000;
    while (frontend.background(0) == .running) {
        if (time.nowMs() >= deadline) return error.BackgroundRunDidNotFinish;
        time.sleepMs(10);
    }
}

test "L2 REPL /resume of a Session that cannot be opened changes nothing: same foreground, its scheduled task kept" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const schedule = try toolSse("c1", "CronCreate", .{ .prompt = "keep me", .delaySeconds = 3600, .recurring = false });
    defer a.free(schedule);
    const start_job = try toolSse("b1", "Bash", .{ .command = "sleep 30", .run_in_background = true, .description = "long job" });
    defer a.free(start_job);
    var server = try harness.MockServer.startCassette(&.{ schedule, start_job, reply("both started") }, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    _ = try runText(&frontend, "schedule and start");
    const current = frontend.session();
    try std.testing.expect(std.meta.isError(frontend.replace(try fixture.config(server, "model-first", "", "ffffffffffffffffffffffff"))));
    try std.testing.expectEqual(current, frontend.session());
    try std.testing.expectEqual(@as(usize, 1), try scheduledCount(current));
    try std.testing.expectEqual(@as(usize, 0), frontend.retiredCount());
}

test "L2 REPL /resume of a kept-alive Session applies the given settings: permission mode, model, endpoint and key" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const start_job = try toolSse("b1", "Bash", .{ .command = "sleep 30", .run_in_background = true, .description = "long job" });
    defer a.free(start_job);
    var first = try harness.MockServer.startCassette(&.{ start_job, reply("job started") }, 0);
    defer first.stop();
    var second = try harness.MockServer.startCassette(&.{reply("on the new route")}, 0);
    defer second.stop();
    var frontend = try fixture.open(first, "model-first");
    defer frontend.close() catch unreachable;
    _ = try runText(&frontend, "start a long job");
    const kept = frontend.session();
    try std.testing.expectEqual(sdk.protocol.PermissionMode.full_access, kept.permission_mode);
    try frontend.replace(try fixture.config(first, "model-first", cleared_id, ""));
    try std.testing.expectEqual(@as(usize, 1), frontend.retiredCount());

    var resume_config = try fixture.config(second, "model-second", "", first_id);
    resume_config.permission_mode_code = wire.PERMISSION_ACCEPT_EDITS;
    resume_config.api_key = "key-second";
    try frontend.replace(resume_config);
    try std.testing.expectEqual(kept, frontend.session());
    try std.testing.expectEqual(sdk.protocol.PermissionMode.accept_edits, kept.permission_mode);
    try std.testing.expectEqualStrings("model-second", kept.model);
    _ = try runText(&frontend, "after resume");
    try std.testing.expectEqual(@as(usize, 1), second.requestCount());
    const sent = second.requestAt(0) orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("\"model-second\"", sent.jsonField("model") orelse return error.MissingModel);
    try std.testing.expect(std.mem.indexOf(u8, sent.raw, "key-second") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent.raw, "test-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, sent.body(), "job started") != null);
}

test "L2 REPL /resume of a Session sent to the background with Ctrl+B: refused while it runs, taken back once it finished" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{ reply("background answer"), reply("after return") }, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    defer server.releaseGatedResponse();
    try backgroundRun(&frontend, &fixture, "long background question");
    const old = frontend.session();
    server.gateResponseAt(0);
    try frontend.handoff(try fixture.config(server, "model-first", cleared_id, ""), options(), "");
    try server.waitUntilResponseGated();
    const foreground = frontend.session();

    try std.testing.expectError(error.SessionRunningInBackground, frontend.replace(try fixture.config(server, "model-first", "", first_id)));
    try std.testing.expectEqual(foreground, frontend.session());
    try std.testing.expectEqual(@as(usize, 1), frontend.backgroundCount());

    server.releaseGatedResponse();
    try waitBackground(&frontend);
    try frontend.replace(try fixture.config(server, "model-first", "", first_id));
    try std.testing.expectEqual(old, frontend.session());
    try std.testing.expectEqualStrings(first_id, frontend.session().session_id);
    try std.testing.expectEqual(@as(usize, 0), frontend.backgroundCount());
    _ = try runText(&frontend, "back in front");
    const sent = (server.requestAt(1) orelse return error.MissingRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, sent, "long background question") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "background answer") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "back in front") != null);
}

test "L2 REPL /resume of a Session still running in the background reports that, not an earlier refusal of the foreground Session" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply("background answer")}, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    defer server.releaseGatedResponse();
    try backgroundRun(&frontend, &fixture, "long background question");
    server.gateResponseAt(0);
    try frontend.handoff(try fixture.config(server, "model-first", cleared_id, ""), options(), "");
    try server.waitUntilResponseGated();
    try std.testing.expectError(error.Refused, frontend.session().setPermissionMode(std.math.maxInt(u32)));
    const earlier = frontend.session().lastRefusal();
    try std.testing.expect(earlier.len > 0);

    try std.testing.expectError(error.SessionRunningInBackground, frontend.replace(try fixture.config(server, "model-first", "", first_id)));
    try std.testing.expectEqualStrings(cc.repl_foreground.failureText(error.SessionRunningInBackground), frontend.lastFailure());
    try std.testing.expect(std.mem.indexOf(u8, frontend.lastFailure(), "background") != null);
    server.releaseGatedResponse();
    try waitBackground(&frontend);
}

test "L2 REPL a permission mode the Session refuses is reported to the caller and leaves the Session's own refusal alone" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply("unused")}, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    var reason: cc.abi_session.Refusal = .{};
    try std.testing.expectError(error.Refused, frontend.session().setPermissionModeReporting(std.math.maxInt(u32), &reason));
    try std.testing.expect(reason.len > 0);
    try std.testing.expectEqualStrings("", frontend.session().lastRefusal());
}

test "L2 REPL /resume of the foreground Session's own id succeeds without opening another" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply("unused")}, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    const current = frontend.session();
    try frontend.replace(try fixture.config(server, "model-first", "", first_id));
    try std.testing.expectEqual(current, frontend.session());
    try std.testing.expectEqual(@as(usize, 0), frontend.retiredCount());
}

test "L2 REPL a refreshed credential reaches the foreground Session and a background Session that is still running" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const echo = try toolSse("b1", "Bash", .{ .command = "echo hi", .description = "echo" });
    defer a.free(echo);
    var server = try harness.MockServer.startCassette(&.{ echo, reply("background done"), reply("foreground done") }, 0);
    defer server.stop();
    var frontend = try fixture.open(server, "model-first");
    defer frontend.close() catch unreachable;
    defer server.releaseGatedResponse();
    try backgroundRun(&frontend, &fixture, "work in the background");
    server.gateResponseAt(0);
    try frontend.handoff(try fixture.config(server, "model-first", cleared_id, ""), options(), "");
    try server.waitUntilResponseGated();
    try std.testing.expect(std.mem.indexOf(u8, (server.requestAt(0) orelse return error.MissingRequest).raw, "key-first") != null);

    try frontend.updateCredential(.{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .base_url = try server.urlOwned(fixture.arena.allocator()),
        .api_key = "refreshed-key",
        .model = "model-first",
    }, "refreshed-key");
    server.releaseGatedResponse();
    try waitBackground(&frontend);
    _ = try runText(&frontend, "in front");
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    for (1..3) |index| {
        const sent = server.requestAt(index) orelse return error.MissingRequest;
        try std.testing.expect(std.mem.indexOf(u8, sent.raw, "refreshed-key") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent.raw, "key-first") == null);
    }
}

test "L2 REPL a refreshed credential for the foreground route never reaches a background Session left on another route" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const echo = try toolSse("b1", "Bash", .{ .command = "echo hi", .description = "echo" });
    defer a.free(echo);
    var first = try harness.MockServer.startCassette(&.{ echo, reply("background done") }, 0);
    defer first.stop();
    var second = try harness.MockServer.startCassette(&.{reply("foreground done")}, 0);
    defer second.stop();
    var frontend = try fixture.open(first, "model-first");
    defer frontend.close() catch unreachable;
    defer first.releaseGatedResponse();
    try backgroundRun(&frontend, &fixture, "work in the background");
    first.gateResponseAt(0);
    try frontend.handoff(try fixture.config(first, "model-first", cleared_id, ""), options(), "");
    try first.waitUntilResponseGated();

    const route_two: cc.abi_session.Route = .{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .base_url = try second.urlOwned(fixture.arena.allocator()),
        .api_key = "key-two",
        .model = "model-two",
    };
    try frontend.syncForeground(.{ .route = route_two, .effort = null });
    var refreshed = route_two;
    refreshed.api_key = "token-two";
    try frontend.updateCredential(refreshed, "token-two");

    first.releaseGatedResponse();
    try waitBackground(&frontend);
    _ = try runText(&frontend, "in front");
    try std.testing.expectEqual(@as(usize, 2), first.requestCount());
    for (0..2) |index| {
        const sent = first.requestAt(index) orelse return error.MissingRequest;
        try std.testing.expect(std.mem.indexOf(u8, sent.raw, "key-first") != null);
        try std.testing.expect(std.mem.indexOf(u8, sent.raw, "token-two") == null);
        try std.testing.expect(std.mem.indexOf(u8, sent.raw, "key-two") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), second.requestCount());
    const front = second.requestAt(0) orelse return error.MissingRequest;
    try std.testing.expect(std.mem.indexOf(u8, front.raw, "token-two") != null);
    try std.testing.expect(std.mem.indexOf(u8, front.raw, "key-first") == null);
}

test "L2 REPL a saved session reopened on a placeholder route runs with its history once the real route is synced" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{ reply("first answer"), reply("second answer") }, 0);
    defer server.stop();
    {
        var first = try fixture.open(server, "model-first");
        _ = try runText(&first, "first question");
        try first.close();
    }
    var placeholder = try fixture.config(server, "unbound", "", first_id);
    placeholder.api_key = "none";
    var frontend = try cc.repl_foreground.Frontend.open(a, fixture.api, fixture.runtime, placeholder, .{ .ctx = &fixture, .send = Fixture.ignoreNotice });
    defer frontend.close() catch unreachable;
    try std.testing.expectEqualStrings(first_id, frontend.session().session_id);
    try std.testing.expectEqual(@as(u64, 2), frontend.session().message_count);
    try frontend.syncForeground(.{ .route = .{
        .provider_kind_code = wire.PROVIDER_ANTHROPIC,
        .base_url = try server.urlOwned(fixture.arena.allocator()),
        .api_key = "key-real",
        .model = "model-real",
    }, .effort = null });
    _ = try runText(&frontend, "second question");
    try std.testing.expectEqualStrings(first_id, frontend.session().session_id);
    const sent = server.requestAt(1) orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("\"model-real\"", sent.jsonField("model") orelse return error.MissingModel);
    try std.testing.expect(std.mem.indexOf(u8, sent.raw, "key-real") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent.raw, "x-api-key: none") == null);
    try std.testing.expect(std.mem.indexOf(u8, sent.body(), "first question") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent.body(), "first answer") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent.body(), "second question") != null);
}

const SkillSwitch = struct {
    off: []const u8 = "",

    const State = enum { on, name_only, user_invocable_only, off };

    pub fn overrideState(self: *const SkillSwitch, name: []const u8) State {
        return if (std.mem.eql(u8, name, self.off)) .off else .on;
    }
};

test "L2 REPL a Session taken back after a Skill was turned off elsewhere does not offer it to the model" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "kept-skill", "gone-skill" }) |name| {
        const dir = try std.fs.path.join(a, &.{ ".agents", "skills", name });
        defer a.free(dir);
        try fixture.tmp.dir.createDirPath(std.testing.io, dir);
        const file = try std.fs.path.join(a, &.{ dir, "SKILL.md" });
        defer a.free(file);
        const body = try std.fmt.allocPrint(a, "---\nname: {s}\ndescription: {s} description\n---\nSteps.\n", .{ name, name });
        defer a.free(body);
        try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file, .data = body });
    }
    var switches: SkillSwitch = .{};
    const catalog = try cc.repl_skill_catalog.Catalog.resolve(a, fixture.api, fixture.runtime, .{
        .workspace_root = fixture.root,
        .workspace_home = fixture.root,
        .cwd = fixture.root,
        .repo_root = fixture.root,
        .state_root = "",
    }, &switches);
    defer catalog.destroy(a);
    try std.testing.expect(catalog.find("gone-skill") != null);

    const start_job = try toolSse("b1", "Bash", .{ .command = "sleep 30", .run_in_background = true, .description = "long job" });
    defer a.free(start_job);
    var server = try harness.MockServer.startCassette(&.{ start_job, reply("job started"), reply("cleared answer"), reply("back again") }, 0);
    defer server.stop();
    var first_config = try fixture.config(server, "model-first", first_id, "");
    first_config.skill_catalog = catalog.handle;
    first_config.skill_policy = &catalog.policy;
    first_config.skill_policy_version = catalog.version;
    var frontend = try cc.repl_foreground.Frontend.open(a, fixture.api, fixture.runtime, first_config, .{ .ctx = &fixture, .send = Fixture.ignoreNotice });
    defer frontend.close() catch unreachable;
    _ = try runText(&frontend, "start a long job");
    try std.testing.expect(std.mem.indexOf(u8, (server.requestAt(0) orelse return error.MissingRequest).body(), "gone-skill") != null);

    var cleared = try fixture.config(server, "model-first", cleared_id, "");
    cleared.skill_catalog = catalog.handle;
    cleared.skill_policy = &catalog.policy;
    cleared.skill_policy_version = catalog.version;
    try frontend.replace(cleared);
    try std.testing.expectEqual(@as(usize, 1), frontend.retiredCount());
    switches.off = "gone-skill";
    catalog.regrant(&switches);
    var reason: cc.repl_skill_catalog.Reason = .{};
    try std.testing.expect(frontend.syncSkills(catalog, &reason));
    _ = try runText(&frontend, "while cleared");

    var resumed = try fixture.config(server, "model-first", "", first_id);
    resumed.skill_catalog = catalog.handle;
    resumed.skill_policy = &catalog.policy;
    resumed.skill_policy_version = catalog.version;
    try frontend.replace(resumed);
    try std.testing.expectEqualStrings(first_id, frontend.session().session_id);
    try std.testing.expect(frontend.syncSkills(catalog, &reason));
    _ = try runText(&frontend, "after resume");
    const back = (server.requestAt(3) orelse return error.MissingRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, back, "kept-skill") != null);
    try std.testing.expect(std.mem.indexOf(u8, back, "gone-skill") == null);
}

test "L2 REPL a Skill catalog that cannot be resolved again keeps the one the session already has" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const dir = try std.fs.path.join(a, &.{ ".agents", "skills", "kept-skill" });
    defer a.free(dir);
    try fixture.tmp.dir.createDirPath(std.testing.io, dir);
    const file = try std.fs.path.join(a, &.{ dir, "SKILL.md" });
    defer a.free(file);
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file, .data = "---\nname: kept-skill\ndescription: kept\n---\nSteps.\n" });
    var switches: SkillSwitch = .{};
    const inputs: cc.repl_skill_catalog.Inputs = .{
        .workspace_root = fixture.root,
        .workspace_home = fixture.root,
        .cwd = fixture.root,
        .repo_root = fixture.root,
        .state_root = "",
    };
    var current = try cc.repl_skill_catalog.Catalog.resolve(a, fixture.api, fixture.runtime, inputs, &switches);
    defer current.destroy(a);
    const first = current;

    var unresolved = inputs;
    unresolved.workspace_root = "";
    const failed = try cc.repl_skill_catalog.Catalog.resolve(a, fixture.api, fixture.runtime, unresolved, &switches);
    try std.testing.expect(!cc.repl_skill_catalog.Catalog.replace(a, &current, failed));
    try std.testing.expectEqual(first, current);
    try std.testing.expectEqual(@as(u64, 1), current.version);
    try std.testing.expect(current.find("kept-skill") != null);

    var turn = std.heap.ArenaAllocator.init(a);
    defer turn.deinit();
    const selected = current.find("kept-skill").?;
    const request = try current.invocation(turn.allocator(), selected, null);
    const expected_id = try turn.allocator().dupe(u8, selected.skill_id);
    const expected_revision = try turn.allocator().dupe(u8, current.revision);
    try std.testing.expect(request.skill_id.ptr != selected.skill_id.ptr);
    try std.testing.expect(request.catalog_revision.ptr != current.revision.ptr);
    const again = try cc.repl_skill_catalog.Catalog.resolve(a, fixture.api, fixture.runtime, inputs, &switches);
    try std.testing.expect(cc.repl_skill_catalog.Catalog.replace(a, &current, again));
    try std.testing.expectEqualStrings(expected_id, try sdk.borrowedBytes(request.skill_id));
    try std.testing.expectEqualStrings(expected_revision, try sdk.borrowedBytes(request.catalog_revision));
    try std.testing.expectEqual(@as(u64, 2), current.version);
    try std.testing.expect(current.find("kept-skill") != null);
}

test "L2 REPL a turn refused because another process holds the Run lease leaves the Session usable" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var server = try harness.MockServer.startCassette(&.{reply("once the lease is free")}, 0);
    defer server.stop();
    var config = try fixture.config(server, "model-first", first_id, "");
    config.run_journal_mode_code = wire.RUN_JOURNAL_DURABLE_WORKSPACE;
    config.run_control_flags = wire.RUN_CONTROL_ALL;
    var frontend = try cc.repl_foreground.Frontend.open(a, fixture.api, fixture.runtime, config, .{ .ctx = &fixture, .send = Fixture.ignoreNotice });
    defer frontend.close() catch unreachable;

    const session_dir = try frontend.session().sessionDirectory();
    defer a.free(session_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, session_dir);
    const lease_path = try std.fs.path.join(a, &.{ session_dir, "tool-observations.lock" });
    defer a.free(lease_path);
    {
        const lease = try std.Io.Dir.cwd().createFile(std.testing.io, lease_path, .{});
        defer lease.close(std.testing.io);
        try @import("platform").fs.tryLockExclusive(lease.handle);
        try std.testing.expectError(error.Refused, runText(&frontend, "held elsewhere"));
        try std.testing.expect(std.mem.indexOf(u8, frontend.session().lastRefusal(), "another metacodes process") != null);
        try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    }
    _ = try runText(&frontend, "now it is free");
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

test "L2 REPL a teammate the kernel refuses to open is recorded with the kernel's reason, and nothing runs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.initWith(true);
    defer fixture.deinit();
    const create = try toolSse("t1", "TeamCreate", .{ .name = "crew", .description = "x" });
    defer a.free(create);
    const spawn = try toolSse("t2", "SpawnTeammate", .{ .name = "worker", .prompt = "do the work" });
    defer a.free(spawn);
    var server = try harness.MockServer.startCassette(&.{ create, spawn, reply("delegated") }, 0);
    defer server.stop();
    var config = try fixture.config(server, "model-first", first_id, "");
    var lead_team = std.mem.zeroes(wire.TeamConfigV1);
    lead_team.struct_size = @sizeOf(wire.TeamConfigV1);
    lead_team.role_code = wire.TEAM_ROLE_LEAD;
    config.team = &lead_team;
    config.allowed_tools = &.{ "Bash", "TeamCreate", "SendMessage", "SpawnTeammate" };
    var frontend = try cc.repl_foreground.Frontend.open(a, fixture.api, fixture.runtime, config, .{ .ctx = &fixture, .send = Fixture.ignoreNotice });
    defer frontend.close() catch unreachable;
    _ = try runText(&frontend, "make a team and delegate");
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());

    var team: cc.teammates.Team = .{ .gpa = a, .api = fixture.api, .runtime = fixture.runtime };
    defer team.close();
    var refused = config;
    refused.team = null;
    refused.provider_kind_code = 9999;
    try team.fulfil(.{ .lead = frontend.session(), .config = refused, .placement = .shared, .max_turns = 3 });
    const failures = try team.takeFailures();
    defer team.freeFailures(failures);
    try std.testing.expectEqual(@as(usize, 1), failures.len);
    try std.testing.expectEqualStrings("worker", failures[0].name);
    try std.testing.expect(failures[0].reason.len > 0);
    try std.testing.expect(!std.mem.eql(u8, failures[0].reason, "Refused"));
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
}

test "L2 REPL a teammate stays while its lead runs in the background or its team cannot be read" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.initWith(true);
    defer fixture.deinit();
    const create = try toolSse("t1", "TeamCreate", .{ .name = "crew", .description = "x" });
    defer a.free(create);
    const spawn = try toolSse("t2", "SpawnTeammate", .{ .name = "worker", .prompt = "do the work" });
    defer a.free(spawn);
    var server = try harness.MockServer.startCassette(&.{ create, spawn, reply("delegated"), reply("member done"), reply("background done") }, 0);
    defer server.stop();
    var config = try fixture.config(server, "model-first", first_id, "");
    var lead_team = std.mem.zeroes(wire.TeamConfigV1);
    lead_team.struct_size = @sizeOf(wire.TeamConfigV1);
    lead_team.role_code = wire.TEAM_ROLE_LEAD;
    config.team = &lead_team;
    config.allowed_tools = &.{ "Bash", "TeamCreate", "SendMessage", "SpawnTeammate" };
    var frontend = try cc.repl_foreground.Frontend.open(a, fixture.api, fixture.runtime, config, .{ .ctx = &fixture, .send = Fixture.ignoreNotice });
    defer frontend.close() catch unreachable;
    _ = try runText(&frontend, "make a team and delegate");

    var team: cc.teammates.Team = .{ .gpa = a, .api = fixture.api, .runtime = fixture.runtime };
    defer team.close();
    var member_config = config;
    member_config.team = null;
    try team.fulfil(.{ .lead = frontend.session(), .config = member_config, .placement = .shared, .max_turns = 3 });
    try std.testing.expectEqual(@as(usize, 1), team.members.items.len);
    const deadline = time.nowMs() + 10_000;
    while (server.requestCount() < 4) {
        if (time.nowMs() >= deadline) return error.TeammateNeverRan;
        time.sleepMs(10);
    }

    team.retain(&frontend, .unknown);
    try std.testing.expectEqual(@as(usize, 1), team.members.items.len);

    try backgroundRun(&frontend, &fixture, "keep going in the background");
    try frontend.handoff(try fixture.config(server, "model-first", cleared_id, ""), options(), "");
    team.retain(&frontend, .none);
    try std.testing.expectEqual(@as(usize, 1), team.members.items.len);
    try waitBackground(&frontend);
    team.retain(&frontend, .none);
    try std.testing.expectEqual(@as(usize, 1), team.members.items.len);
}

fn teamworkResult(arena: std.mem.Allocator, session: *cc.abi_session.Session, slot: wire.SessionJsonRequestFnV1, request: anytype) !std.json.ObjectMap {
    const bytes = try std.json.Stringify.valueAlloc(arena, request, .{});
    var result = std.mem.zeroes(wire.OwnedBytesV1);
    defer session.api.bufferRelease()(&result);
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer session.api.bufferRelease()(&diagnostic);
    const status = slot(session.handle, sdk.bytesView(bytes), &result, &diagnostic);
    const body = if (result.ptr) |ptr| ptr[0..@intCast(result.len)] else "";
    if (status != wire.STATUS_OK) {
        if (std.mem.indexOf(u8, body, "SandboxUnavailable") != null) return error.SkipZigTest;
        std.debug.print("teamwork request failed ({d}): {s}\n", .{ status, body });
        return error.TeamworkRequestFailed;
    }
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .allocate = .alloc_always });
    return value.object;
}

test "REPL teamwork board renders interview and polled snapshots from the foreground Session" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.initRuntime(false, wire.PREVIEW_TEAMWORK);
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    try fixture.tmp.dir.createDirPath(std.testing.io, "state");
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "state/config.json", .data = "{\"teamwork\":{\"budget_usd\":2,\"max_rounds\":1}}" });
    const repo = try std.fs.path.join(arena, &.{ fixture.root, "repo" });
    for ([_][]const []const u8{
        &.{ "git", "init", "-q", repo },
        &.{ "git", "-C", repo, "-c", "user.name=test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgSign=false", "commit", "--allow-empty", "-qm", "fixture" },
    }) |argv| {
        const result = try std.process.run(arena, std.testing.io, .{ .argv = argv });
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    }
    var server = try harness.MockServer.startCassette(&.{reply("draft")}, 0);
    defer server.stop();
    var config = try fixture.config(server, "test-model", first_id, "");
    config.workspace_root = repo;
    config.callback_flags = wire.CALLBACK_FLAG_EXTENDED_EVENTS;
    var board = cc.repl_abi_host.TeamworkBoard.init(a);
    defer board.deinit();
    var frontend = try cc.repl_foreground.Frontend.open(a, fixture.api, fixture.runtime, config, .{ .ctx = &fixture, .send = Fixture.ignoreNotice, .teamwork = &board });
    defer frontend.close() catch unreachable;
    const session = frontend.session();
    const api = fixture.api.teamwork();
    const interviewed = try teamworkResult(arena, session, api.prepare(), .{ .request = "Add feature.txt" });
    _ = try teamworkResult(arena, session, api.interview(), .{ .run_id = interviewed.get("run_id").?.string });
    const interview = (try board.render(arena, cc.tui_theme.monochrome, null, false)) orelse return error.MissingInterview;
    try std.testing.expect(std.mem.indexOf(u8, interview, "interviewing") != null);

    board.clear();
    const prepared = try teamworkResult(arena, session, api.prepare(), .{ .request = "[skip-interview] Add feature.txt" });
    const id = prepared.get("run_id").?.string;
    _ = try teamworkResult(arena, session, api.interview(), .{ .run_id = id });
    const started = try teamworkResult(arena, session, api.start(), .{ .run_id = id, .decision = "approve" });
    try std.testing.expectEqualStrings("started", started.get("outcome").?.string);
    try std.testing.expect((try board.render(arena, cc.tui_theme.monochrome, null, false)) == null);
    try session.pollEvents();
    const live = (try board.render(arena, cc.tui_theme.monochrome, null, false)) orelse return error.MissingSnapshot;
    try std.testing.expect(std.mem.indexOf(u8, live, "Teamwork · Add feature.txt") != null);
}
