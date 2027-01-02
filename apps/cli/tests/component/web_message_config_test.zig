//! L2: per-message runtime configuration on web and daemon messages (#255).
//!
//! `POST /message` (and the UDS `message` op) may carry `model` and
//! `permission_mode`. The session's driver applies them right before the turn
//! that message starts; the journal shows `config_changed` for each given field,
//! then the turn's `user_message`, then the turn. The provider request carries
//! the new model, `/state` reports the new mode, and the login's saved model
//! selection (what `/model` writes) is left alone. A bad `permission_mode` is
//! refused with 400 before anything is queued; a model the provider cannot
//! serve applies neither field, runs no turn and journals `message_rejected`.
//!
//! A real App (temporary HOME, a MockServer provider) under the daemon driver:
//! `metacodes serve` itself (`daemon_serve.serve`) and its wiring in place
//! (`daemon/app_driver.zig` behind a SessionHost, reached over HTTP and UDS).
//!
//! The same drivers write every journal line as wire v1 (#444,
//! doc/WIRE_PROTOCOL.md): a session's whole journal, through a Run with a
//! permission prompt, a command, a refused message and a Run a `/command`
//! planned, parses line by line as `{"v":1,"type":...}` of a known type, and
//! every line of a Run carries that Run's `run_id` (`expectWireJournal`); the
//! SSE stream and the UDS attachment carry exactly the journal's lines.

const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const App = @import("metacodes-runner").app_root.App;
const core = @import("test_core");
const pnet = @import("platform").net;
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;
const sdk = @import("agentcore-sdk");

const START_MODEL = "claude-sonnet-4-20250514";
const TURN_MODEL = "claude-opus-4-6";
/// Inferred as an OpenAI model: not available to this Anthropic session.
const FOREIGN_MODEL = "gpt-5.6-luna";

const TEXT_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done here\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const ASK_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_a\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_ask\",\"name\":\"AskUserQuestion\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"questions\\\":[{\\\"question\\\":\\\"Favorite color?\\\",\\\"header\\\":\\\"Color\\\",\\\"options\\\":[{\\\"label\\\":\\\"Red\\\",\\\"description\\\":\\\"r\\\"},{\\\"label\\\":\\\"Blue\\\",\\\"description\\\":\\\"b\\\"}],\\\"multiSelect\\\":false}]}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const BACKGROUND_SHELL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_bg\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_bg\",\"name\":\"Bash\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\\\"sleep 30\\\",\\\"run_in_background\\\":true}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn toolTurn(comptime id: []const u8, comptime name: []const u8, comptime input_json: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"" ++ id ++ "\",\"name\":\"" ++ name ++ "\",\"input\":{}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"" ++ input_json ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

fn textTurn(comptime text: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try std.testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            std.testing.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
        self.* = undefined;
    }
};

fn resetKernelProcess() void {
    @import("agentcore-abi").runtime_settings.resetForTest();
    @import("metacodes-base").util.state_root.resetForTest();
    @import("metacodes-base").util.toolchain.resetLayoutForTest();
    @import("metacodes-internal").core.context_caps.configureStateRoot("");
}

fn stopKernel() void {
    cc.kernel_runtime.stop();
    @import("platform").process.stopSharingSpawnLockForTest();
    resetKernelProcess();
}

/// A real App over a temporary HOME/state root, talking to a MockServer.
/// Set up in place: the App keeps pointers to `arena` and `io_rt`.
const AppFixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    io_rt: std.Io.Threaded,
    guards: [6]EnvGuard,
    guard_count: usize,
    mock: *harness.MockServer,
    app: *App,

    fn setup(self: *AppFixture, responses: []const []const u8) !void {
        return self.setupWithSettings(responses, null);
    }

    /// `settings_json`, when given, is the session's `--settings` layer.
    fn setupWithSettings(self: *AppFixture, responses: []const []const u8, settings_json: ?[]const u8) !void {
        return self.setupConfigured(responses, settings_json, false, false);
    }

    fn setupTeams(self: *AppFixture, responses: []const []const u8) !void {
        return self.setupConfigured(responses, null, false, true);
    }

    fn setupConfigured(self: *AppFixture, responses: []const []const u8, settings_json: ?[]const u8, telemetry: bool, teams: bool) !void {
        self.guard_count = 0;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena.deinit();
        const allocator = self.arena.allocator();

        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = try allocator.dupe(u8, root_buf[0..try self.tmp.dir.realPath(std.testing.io, &root_buf)]);
        errdefer self.restoreGuards();
        try self.guard("HOME", (try allocator.dupeZ(u8, root)).ptr);
        try self.guard("METACODES_NO_PROBE", "1");
        try self.guard("METACODES_KG_AUTOSTART", "0");
        // The saved login lives at <state root>/auth.json, not wherever the developer points it.
        try self.guard("METACODES_AUTH_FILE", null);
        if (telemetry) {
            try self.guard("METACODES_SPANS", "on");
            try self.guard("OTEL_TRACES_EXPORTER", "none");
        }

        self.mock = try harness.MockServer.startCassette(responses, 0);
        errdefer self.mock.stop();
        const url_z = try allocator.dupeZ(u8, try self.mock.urlOwned(allocator));

        const argv = [_][*:0]const u8{ "metacodes", "--base-url", url_z.ptr, "--model", START_MODEL, "--permission", "default" };
        const teams_argv = [_][*:0]const u8{ "metacodes", "serve", "--base-url", url_z.ptr, "--model", START_MODEL, "--permission", "bypassPermissions", "--agent-teams" };
        var config = cli_args.parse(if (teams) &teams_argv else &argv, allocator);
        try std.testing.expect(config.parse_error == null);
        config.state_root = root;
        config.long_horizon_arm = .codex_style; // no TinyKG service in a unit of this size
        if (settings_json) |bytes| {
            try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cli-settings.json", .data = bytes });
            config.settings_path = try std.fs.path.join(allocator, &.{ root, "cli-settings.json" });
        }

        self.io_rt = @import("platform").signal.threadedIo(allocator, .{});
        errdefer self.io_rt.deinit();
        resetKernelProcess();
        try cc.kernel_runtime.start(.{ .state_dir = root, .release_layout = false, .quiet_stderr = true, .builtin_tools = &cc.host_tools.builtin, .progress_updates = config.progress_updates, .telemetry_on = telemetry, .enable_teams = teams });
        errdefer stopKernel();
        self.app = try App.init(allocator, self.io_rt.io(), config, "test-key");
    }

    fn guard(self: *AppFixture, name: [*:0]const u8, value: ?[*:0]const u8) !void {
        self.guards[self.guard_count] = try EnvGuard.set(name, value);
        self.guard_count += 1;
    }

    fn restoreGuards(self: *AppFixture) void {
        while (self.guard_count > 0) {
            self.guard_count -= 1;
            self.guards[self.guard_count].restore();
        }
    }

    fn deinit(self: *AppFixture) void {
        self.app.deinit();
        stopKernel();
        self.io_rt.deinit();
        self.mock.stop();
        self.restoreGuards();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// Save a login whose selected model is `model`, as `/model` would.
    fn saveLoginModel(self: *AppFixture, model: []const u8) !void {
        const a = std.testing.allocator;
        var stored: core.core_auth.StoredCredentials = .{ .selected_model = try a.dupe(u8, model) };
        defer stored.deinit(a);
        try core.core_auth.saveDefault(a, self.app.stateRoot(), stored);
    }

    fn expectLoginModel(self: *AppFixture, model: []const u8) !void {
        const a = std.testing.allocator;
        var stored = try core.core_auth.loadDefault(a, self.app.stateRoot());
        defer stored.deinit(a);
        try std.testing.expectEqualStrings(model, stored.selected_model orelse return error.TestExpectedSavedModel);
    }

    fn providerSaw(self: *AppFixture, text: []const u8) bool {
        for (0..self.mock.requestCount()) |index| {
            const captured = self.mock.requestAt(index) orelse continue;
            if (std.mem.indexOf(u8, captured.body(), text) != null) return true;
        }
        return false;
    }
};

// ── HTTP helpers ─────────────────────────────────────────────────────────────

fn request(a: std.mem.Allocator, port: u16, method: []const u8, path: []const u8, body: []const u8, until: ?[]const u8) ![]u8 {
    var buf: [1024]u8 = undefined;
    const raw = try std.fmt.bufPrint(&buf, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}", .{ method, path, body.len, body });
    return roundtrip(a, port, raw, until);
}

/// Send `raw`, read until `until` appears (null: until the server closes),
/// for at most 10 s: each recv waits 500 ms and a timed-out one is retried, so
/// a reply that arrives only when the driver gets to the message is still read.
fn roundtrip(a: std.mem.Allocator, port: u16, raw: []const u8, until: ?[]const u8) ![]u8 {
    const deadline = core.util_time.nowMs() + 10_000;
    const conn = pnet.connectLoopback(port) catch return error.ConnectFailed;
    defer pnet.closeSocket(conn);
    pnet.setRecvTimeoutMs(conn, 500);
    var pos: usize = 0;
    while (pos < raw.len) {
        const n = pnet.send(conn, raw[pos..]);
        if (n > 0) {
            pos += @intCast(n);
        } else if (n == 0 or !pnet.recvRetriable() or core.util_time.nowMs() > deadline) {
            return error.WriteFailed;
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var chunk: [4096]u8 = undefined;
    while (core.util_time.nowMs() <= deadline) {
        const n = pnet.recv(conn, &chunk);
        if (n == 0) break;
        if (n < 0) {
            if (!pnet.recvRetriable()) break; // the 500 ms timeout: keep waiting
            continue;
        }
        try out.appendSlice(a, chunk[0..@intCast(n)]);
        if (until) |u| {
            if (std.mem.indexOf(u8, out.items, u) != null) break;
        }
    }
    return out.toOwnedSlice(a);
}

fn responseBody(resp: []const u8) []const u8 {
    const sep = std.mem.indexOf(u8, resp, "\r\n\r\n") orelse return "";
    return resp[sep + 4 ..];
}

const DefaultRunHost = struct {
    resources: *cc.web_abi_host.OwnedBackend,
    abi: cc.web_session.WebAbi,

    fn open(app: *App, saved: bool) !DefaultRunHost {
        const a = std.testing.allocator;
        app.releaseTranscriptWriterForAbi();
        const resources = try cc.web_abi_host.OwnedBackend.create(a);
        resources.backend.abort = &app.abort;
        const session = try openDefaultRunSession(app, saved, resources.callbacks());
        const product = app.sessionHost();
        return .{ .resources = resources, .abi = try cc.web_session.WebAbi.init(a, session, try product.driver(product.ctx, a)) };
    }

    fn close(self: *DefaultRunHost) !void {
        try self.abi.session.close();
        self.abi.deinit();
    }
};

const RUN_ID_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"resume\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":0}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn openDefaultRunSession(app: *App, saved: bool, host: cc.abi_session.OwnedHost) !*cc.abi_session.Session {
    const kernel = cc.kernel_runtime.started() orelse {
        host.release(host.callbacks.ctx);
        return error.RuntimeNotStarted;
    };
    return cc.abi_session.Session.open(std.testing.allocator, kernel.api, kernel.runtime, .{
        .provider_kind_code = sdk.types.PROVIDER_ANTHROPIC,
        .permission_mode_code = sdk.types.PERMISSION_DEFAULT,
        .api_key = app.api_key,
        .base_url = app.api_client.base_url,
        .workspace_root = app.cwdAbs(),
        .workspace_home = app.homeDir(),
        .model = app.activeModel(),
        .allowed_tools = &cc.host_tools.builtin,
        .saved_session_id = if (saved) app.session_id.asSlice() else "",
        .new_session_id = if (saved) "" else app.session_id.asSlice(),
        .reload_hooks = false,
        .callback_flags = sdk.types.CALLBACK_FLAGS_ALL,
    }, host);
}

fn runGoal(session: *cc.abi_session.Session, arena: std.mem.Allocator) !sdk.protocol.Goal {
    var out = std.mem.zeroes(sdk.types.OwnedBytesV1);
    defer session.api.bufferRelease()(&out);
    var diagnostic = std.mem.zeroes(sdk.types.OwnedBytesV1);
    defer session.api.bufferRelease()(&diagnostic);
    try std.testing.expectEqual(sdk.types.STATUS_OK, session.api.goal().get()(session.handle, &out, &diagnostic));
    return (try sdk.protocol.decodeGoalDocument(arena, out.ptr.?[0..@intCast(out.len)])).goal orelse error.MissingGoal;
}

fn setRunGoal(session: *cc.abi_session.Session) !void {
    var request_goal = std.mem.zeroes(sdk.types.GoalSetV1);
    request_goal.struct_size = @sizeOf(sdk.types.GoalSetV1);
    request_goal.objective = sdk.bytesView("final objective");
    var diagnostic = std.mem.zeroes(sdk.types.OwnedBytesV1);
    defer session.api.bufferRelease()(&diagnostic);
    try std.testing.expectEqual(sdk.types.STATUS_OK, session.api.goal().set()(session.handle, &request_goal, &diagnostic));
}

fn expectRunHistory(app: *App, expected: u64) !void {
    const kernel = cc.kernel_runtime.started() orelse return error.RuntimeNotStarted;
    const a = std.testing.allocator;
    for (0..@intCast(expected)) |offset| {
        const request_json = try std.json.Stringify.valueAlloc(a, .{ .cwd = app.cwdAbs(), .session_id = app.session_id.asSlice(), .offset = offset, .limit = 1 }, .{});
        defer a.free(request_json);
        var out = std.mem.zeroes(sdk.types.OwnedBytesV1);
        defer kernel.api.bufferRelease()(&out);
        var diagnostic = std.mem.zeroes(sdk.types.OwnedBytesV1);
        defer kernel.api.bufferRelease()(&diagnostic);
        try std.testing.expectEqual(sdk.types.STATUS_OK, kernel.api.transcript().readMessages()(kernel.runtime, sdk.bytesView(request_json), &out, &diagnostic));
        var doc = try std.json.parseFromSlice(std.json.Value, a, out.ptr.?[0..@intCast(out.len)], .{});
        defer doc.deinit();
        try std.testing.expectEqual(@as(i64, @intCast(expected)), doc.value.object.get("total").?.integer);
        const messages = doc.value.object.get("messages").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), messages.len);
        if (offset == 0) {
            const blocks = messages[0].object.get("blocks").?.array.items;
            try std.testing.expectEqualStrings("user", messages[0].object.get("role").?.string);
            try std.testing.expectEqualStrings("participant", messages[0].object.get("origin").?.string);
            var input_count: usize = 0;
            for (blocks) |block| {
                if (block.object.get("text")) |text| {
                    if (std.mem.eql(u8, text.string, "first input")) input_count += 1;
                }
            }
            try std.testing.expectEqual(@as(usize, 1), input_count);
        }
    }
}

const RestoredInput = enum { message, batch, history, history_only };

fn finishDefaultRun(host: *DefaultRunHost, app: *App, kind: RestoredInput, text: []const u8) !void {
    const wb = &host.resources.backend;
    var batch: cc.web_session.CommandBatch = .{};
    defer batch.deinit(std.testing.allocator);
    switch (kind) {
        .message => try std.testing.expect(cc.web_session.startAbiSubmission(&host.abi, wb, std.testing.allocator, &.{ .text = @constCast(text) })),
        .batch, .history => {
            cc.web_session.execAbiCommand(&host.abi, wb, std.testing.allocator, text, &batch);
            if (kind == .history) batch.run_kind = .history;
            try std.testing.expect(cc.web_session.startAbiPlannedRun(&host.abi, wb, std.testing.allocator, &batch));
        },
        .history_only => {
            batch.run_planned = true;
            batch.run_kind = .history;
            try std.testing.expect(cc.web_session.startAbiPlannedRun(&host.abi, wb, std.testing.allocator, &batch));
        },
    }
    const result = (if (kind == .history or kind == .history_only)
        cc.web_session.runAbiHistory(host.abi.session, &app.abort, wb.runId())
    else if (kind == .batch)
        cc.web_session.runAbiInputs(host.abi.session, &app.abort, wb.runId(), batch.inputs.items)
    else
        cc.web_session.runAbi(host.abi.session, &app.abort, wb.runId(), text)) catch |err| {
        std.debug.print("real restored Run refused: {s}: {s}\n", .{ @errorName(err), host.abi.session.lastRefusal() });
        cc.web_session.announceRunFailed(wb, @errorName(err));
        return err;
    };
    wb.endRun(.{ .stop_reason = "end_turn" });
    try std.testing.expectEqual(sdk.types.STOP_END_TURN, result.stop_reason_code);
}

fn expectRestoredRun(kind: RestoredInput, local_floor: u64) !void {
    var fx: AppFixture = undefined;
    try fx.setup(&.{ RUN_ID_SSE, RUN_ID_SSE });
    defer fx.deinit();
    var live: ?DefaultRunHost = try DefaultRunHost.open(fx.app, false);
    defer if (live) |*host| host.close() catch unreachable;
    try setRunGoal(live.?.abi.session);
    try finishDefaultRun(&live.?, fx.app, .message, "first input");
    const before = try runGoal(live.?.abi.session, fx.arena.allocator());
    try std.testing.expectEqual(@as(u64, 10), before.tokens_used);
    try std.testing.expectEqual(sdk.protocol.GoalStatus.active, before.status);
    try std.testing.expect(before.token_budget == null);
    try expectRunHistory(fx.app, 2);
    try std.testing.expectEqual(@as(usize, 1), fx.mock.requestCount());
    try live.?.close();
    live = null;
    live = try DefaultRunHost.open(fx.app, true);
    const restored = try runGoal(live.?.abi.session, fx.arena.allocator());
    try std.testing.expectEqualStrings(before.id, restored.id);
    try std.testing.expectEqual(@as(u64, 10), restored.tokens_used);
    try std.testing.expectEqual(@as(u64, 1), live.?.abi.session.last_run_id);
    live.?.resources.backend.runs = local_floor;
    try finishDefaultRun(&live.?, fx.app, kind, "continue");
    const run_id = @max(@as(u64, 1), local_floor) + 1;
    try std.testing.expectEqual(run_id, live.?.abi.session.last_run_id);
    try std.testing.expectEqual(@as(u64, 0), live.?.resources.backend.runId());
    const continued = try runGoal(live.?.abi.session, fx.arena.allocator());
    try std.testing.expectEqualStrings(before.id, continued.id);
    try std.testing.expectEqualStrings("final objective", continued.objective);
    try std.testing.expectEqual(@as(u64, 20), continued.tokens_used);
    try std.testing.expectEqual(sdk.protocol.GoalStatus.active, continued.status);
    try std.testing.expect(continued.token_budget == null);
    try expectRunHistory(fx.app, if (kind == .history_only) 3 else 4);
    try std.testing.expectEqual(@as(usize, 2), fx.mock.requestCount());
    const lines = (try live.?.resources.backend.journal.waitSince(std.testing.allocator, 0, 0)).?;
    defer freeLines(std.testing.allocator, lines);
    var user_count: usize = 0;
    var done_count: usize = 0;
    var core_count: usize = 0;
    for (lines) |line| {
        var doc = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        defer doc.deinit();
        if (doc.value.object.get("run_id")) |value| {
            try std.testing.expectEqual(@as(i64, @intCast(run_id)), value.integer);
            core_count += 1;
        }
        const tag = doc.value.object.get("type").?.string;
        if (std.mem.eql(u8, tag, "user_message") or std.mem.eql(u8, tag, "run_done")) {
            try std.testing.expectEqual(@as(i64, @intCast(run_id)), doc.value.object.get("data").?.object.get("run_id").?.integer);
            if (std.mem.eql(u8, tag, "user_message")) user_count += 1 else done_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, if (kind == .history_only) 0 else 1), user_count);
    try std.testing.expectEqual(@as(usize, 1), done_count);
    try std.testing.expect(core_count > 0);
    try live.?.close();
    live = null;
    live = try DefaultRunHost.open(fx.app, true);
    try std.testing.expectEqual(run_id, live.?.abi.session.last_run_id);
    const reopened = try runGoal(live.?.abi.session, fx.arena.allocator());
    try std.testing.expectEqualStrings(before.id, reopened.id);
    try std.testing.expectEqual(@as(u64, 20), reopened.tokens_used);
    try expectRunHistory(fx.app, if (kind == .history_only) 3 else 4);
    try std.testing.expectEqual(@as(usize, 2), fx.mock.requestCount());
}

test "L2 restored Run ids: resumes normal Web messages with the same Goal and event identity" {
    try expectRestoredRun(.message, 0);
}

test "L2 restored Run ids: resumes planned Web batches with the same Goal and event identity" {
    try expectRestoredRun(.batch, 0);
}

test "L2 restored Run ids: resumes current history with the same Goal and event identity" {
    try expectRestoredRun(.history, 0);
}

test "L2 restored Run ids: continues history without fabricating a user record" {
    try expectRestoredRun(.history_only, 0);
}

test "L2 restored Run ids: respects the larger local counter on all submission paths" {
    for ([_]RestoredInput{ .message, .batch, .history, .history_only }) |kind| try expectRestoredRun(kind, 7);
}

fn expectExhaustedRun(kind: RestoredInput, restored_maximum: bool) !void {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{RUN_ID_SSE});
    defer fx.deinit();
    var live: ?DefaultRunHost = try DefaultRunHost.open(fx.app, false);
    defer if (live) |*host| host.close() catch unreachable;
    try setRunGoal(live.?.abi.session);
    if (restored_maximum) live.?.resources.backend.runs = std.math.maxInt(u64) - 1;
    try finishDefaultRun(&live.?, fx.app, .message, "first input");
    const before = try runGoal(live.?.abi.session, fx.arena.allocator());
    try live.?.close();
    live = null;
    live = try DefaultRunHost.open(fx.app, true);
    const session = live.?.abi.session;
    const wb = &live.?.resources.backend;
    const saved_id: u64 = if (restored_maximum) std.math.maxInt(u64) else 1;
    try std.testing.expectEqual(saved_id, session.last_run_id);
    if (!restored_maximum) wb.runs = std.math.maxInt(u64);
    const local = wb.runs;
    const directory = try session.sessionDirectory();
    defer a.free(directory);
    var file = try cc.session_checkpoint.File.init(a, directory);
    defer file.deinit();
    const bytes = try file.load();
    defer a.free(bytes);
    var batch: cc.web_session.CommandBatch = .{};
    defer batch.deinit(a);
    switch (kind) {
        .message => try std.testing.expect(!cc.web_session.startAbiSubmission(&live.?.abi, wb, a, &.{ .text = @constCast("refused") })),
        .batch, .history, .history_only => {
            if (kind != .history_only) cc.web_session.execAbiCommand(&live.?.abi, wb, a, "refused", &batch);
            batch.run_planned = true;
            if (kind != .batch) batch.run_kind = .history;
            try std.testing.expect(!cc.web_session.startAbiPlannedRun(&live.?.abi, wb, a, &batch));
        },
    }
    try std.testing.expectEqual(local, wb.runs);
    try std.testing.expectEqual(@as(u64, 0), wb.runId());
    try std.testing.expectEqual(saved_id, session.last_run_id);
    try session.refresh();
    try std.testing.expectEqual(@as(u64, 2), session.message_count);
    const after = try runGoal(session, fx.arena.allocator());
    try std.testing.expectEqualStrings(before.id, after.id);
    try std.testing.expectEqual(@as(u64, 10), after.tokens_used);
    try expectRunHistory(fx.app, 2);
    try std.testing.expectEqual(@as(usize, 1), fx.mock.requestCount());
    const unchanged = try file.load();
    defer a.free(unchanged);
    try std.testing.expectEqualSlices(u8, bytes, unchanged);
    const lines = (try wb.journal.waitSince(a, 0, 0)).?;
    defer freeLines(a, lines);
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "\"type\":\"user_message\""));
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "\"type\":\"run_done\""));
    try std.testing.expectEqual(@as(usize, 1), countLines(lines, "RunIdExhausted"));
}

test "L2 restored Run ids: refuses exhausted message IDs before user history or network changes" {
    for ([_]bool{ false, true }) |restored| try expectExhaustedRun(.message, restored);
}

test "L2 restored Run ids: refuses exhausted batch IDs before user history or network changes" {
    for ([_]bool{ false, true }) |restored| try expectExhaustedRun(.batch, restored);
}

test "L2 restored Run ids: refuses exhausted history IDs before appending pending text" {
    for ([_]RestoredInput{ .history, .history_only }) |kind| {
        for ([_]bool{ false, true }) |restored| try expectExhaustedRun(kind, restored);
    }
}

fn postMessage(a: std.mem.Allocator, port: u16, body: []const u8) ![]u8 {
    return request(a, port, "POST", "/message", body, null);
}

const State = struct {
    parsed: std.json.Parsed(std.json.Value),

    fn deinit(self: *State) void {
        self.parsed.deinit();
    }
    fn field(self: *const State, key: []const u8) std.json.Value {
        return self.parsed.value.object.get(key) orelse .null;
    }
    fn int(self: *const State, key: []const u8) i64 {
        return switch (self.field(key)) {
            .integer => |i| i,
            else => -1,
        };
    }
    fn str(self: *const State, key: []const u8) []const u8 {
        return switch (self.field(key)) {
            .string => |s| s,
            else => "",
        };
    }
};

fn getState(a: std.mem.Allocator, port: u16) !State {
    const resp = try request(a, port, "GET", "/state", "", null);
    defer a.free(resp);
    if (std.mem.indexOf(u8, resp, "200 OK") == null) return error.TestStateUnavailable;
    return .{ .parsed = try std.json.parseFromSlice(std.json.Value, a, responseBody(resp), .{}) };
}

/// The SSE stream from the position `/state` reported, read until `until`.
fn eventsFrom(a: std.mem.Allocator, port: u16, from: *const State, until: []const u8) ![]u8 {
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/events?since={d}&epoch={s}", .{ from.int("seq"), from.str("epoch") });
    return request(a, port, "GET", path, "", until);
}

fn idleState(a: std.mem.Allocator, port: u16) !State {
    const deadline = core.util_time.nowMs() + 10_000;
    while (true) {
        var state = try getState(a, port);
        if (!state.field("generating").bool) return state;
        state.deinit();
        if (core.util_time.nowMs() > deadline) return error.TestStillGenerating;
        core.util_time.sleepMs(10);
    }
}

/// The `data:` payloads of an SSE body, in order (slices borrow `sse`).
fn dataLines(a: std.mem.Allocator, sse: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(a);
    var it = std.mem.splitScalar(u8, sse, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "data: ")) try out.append(a, line["data: ".len..]);
    }
    return out.toOwnedSlice(a);
}

fn find(lines: []const []const u8, needle: []const u8) ?usize {
    for (lines, 0..) |l, i| if (std.mem.indexOf(u8, l, needle) != null) return i;
    return null;
}

fn expectLine(lines: []const []const u8, needle: []const u8) !usize {
    return find(lines, needle) orelse {
        std.debug.print("no journal line contains {s}; lines:\n", .{needle});
        for (lines) |l| std.debug.print("  {s}\n", .{l});
        return error.TestExpectedJournalLine;
    };
}

fn isJsonU64(digits: []const u8) bool {
    if (digits.len == 0) return false;
    if (digits.len > 1 and digits[0] == '0') return false;
    for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    _ = std.fmt.parseInt(u64, digits, 10) catch return false;
    return true;
}

fn expectLineWithU64Tail(lines: []const []const u8, prefix: []const u8, suffix: []const u8) !usize {
    for (lines, 0..) |l, i| {
        if (!std.mem.startsWith(u8, l, prefix)) continue;
        if (!std.mem.endsWith(u8, l, suffix)) continue;
        if (l.len <= prefix.len + suffix.len) continue;
        if (isJsonU64(l[prefix.len .. l.len - suffix.len])) return i;
    }
    std.debug.print("no journal line matches {s}<u64>{s}; lines:\n", .{ prefix, suffix });
    for (lines) |l| std.debug.print("  {s}\n", .{l});
    return error.TestExpectedJournalLine;
}

fn countLines(lines: []const []const u8, needle: []const u8) usize {
    var n: usize = 0;
    for (lines) |l| {
        if (std.mem.indexOf(u8, l, needle) != null) n += 1;
    }
    return n;
}

/// The model field of provider request `index`, quotes included.
fn requestModel(mock: *harness.MockServer, index: usize) ![]const u8 {
    const captured = mock.requestAt(index) orelse return error.TestExpectedProviderRequest;
    return captured.jsonField("model") orelse error.TestExpectedModelField;
}

// ── `metacodes serve` on its own thread ───────────────────────────────────────

const WebRun = struct {
    app: *App,
    port: u16,
    thread: std.Thread = undefined,
    exit_code: u8 = 255,
    failure: ?anyerror = null,
    ended: std.atomic.Value(bool) = .init(false),

    fn start(self: *WebRun) !void {
        self.thread = try std.Thread.spawn(.{}, main, .{self});
        // run() binds the port itself; wait until /state answers.
        var waited: usize = 0;
        while (waited < 10_000 and !self.ended.load(.acquire)) : (waited += 20) {
            var st = getState(std.testing.allocator, self.port) catch {
                core.util_time.sleepMs(20);
                continue;
            };
            st.deinit();
            return;
        }
        if (self.ended.load(.acquire)) {
            std.debug.print("the web run ended before it listened: {s}; added directories:", .{if (self.failure) |err| @errorName(err) else "no error"});
            for (self.app.additionalDirs()) |directory| std.debug.print(" [{s}]", .{directory});
            std.debug.print("\n", .{});
            self.printOpenRefusal();
        }
        // Stop the loop before reporting: the caller tears the App down next,
        // and a serve() still serving on it would read freed memory.
        cc.host_shutdown.request();
        self.thread.join();
        cc.host_shutdown.resetForTesting();
        if (self.failure) |err| return err;
        return error.TestWebRunDidNotListen;
    }

    fn printOpenRefusal(self: *WebRun) void {
        const a = std.testing.allocator;
        const kernel = cc.kernel_runtime.started() orelse return;
        const resources = cc.web_abi_host.OwnedBackend.create(a) catch return;
        var reason: cc.abi_session.Refusal = .{};
        var host = resources.callbacks();
        host.open_refusal = &reason;
        const session = cc.abi_session.Session.open(a, kernel.api, kernel.runtime, .{
            .provider_kind_code = sdk.types.PROVIDER_ANTHROPIC,
            .permission_mode_code = sdk.types.PERMISSION_DEFAULT,
            .api_key = self.app.api_key,
            .base_url = self.app.api_client.base_url,
            .workspace_root = self.app.cwdAbs(),
            .workspace_home = self.app.homeDir(),
            .model = self.app.activeModel(),
            .allowed_tools = &cc.host_tools.builtin,
            .additional_directories = self.app.additionalDirs(),
            .reload_hooks = false,
            .callback_flags = sdk.types.CALLBACK_FLAGS_ALL,
        }, host) catch |err| {
            std.debug.print("a Session opened with the same directories is refused too: {s}: {s}\n", .{ @errorName(err), reason.text() });
            return;
        };
        std.debug.print("a Session opened with the same directories is accepted\n", .{});
        session.close() catch {};
    }

    fn main(self: *WebRun) void {
        defer self.ended.store(true, .release);
        var binding = cc.web_session.SessionBinding{ .product = self.app.sessionHost() };
        self.exit_code = cc.daemon_serve.serve(&binding, .{ .address = pnet.loopback(self.port), .version = "0.0.0-test" }) catch |err| {
            self.failure = err;
            return;
        };
    }

    /// The process's shutdown request, as SIGINT makes it: serve() tears down.
    fn stop(self: *WebRun) !void {
        cc.host_shutdown.request();
        self.thread.join();
        cc.host_shutdown.resetForTesting();
        if (self.failure) |err| return err;
        try std.testing.expectEqual(@as(u8, 0), self.exit_code);
    }
};

fn freePort() !u16 {
    const listener = try pnet.listenLoopback(0, 1);
    defer pnet.closeSocket(listener.sock);
    return listener.port;
}

/// One message with configuration, its order on the stream, the provider
/// request, /state afterwards and the saved login; then a bare message that
/// keeps it all. Shared by `serve` and the daemon wiring in place.
fn expectAppliedBeforeTurn(a: std.mem.Allocator, fx: *AppFixture, port: u16) !void {
    var before = try getState(a, port);
    defer before.deinit();
    try std.testing.expectEqualStrings(START_MODEL, before.str("model"));
    try std.testing.expectEqualStrings("default", before.str("permission_mode"));

    const requests_before = fx.mock.requestCount();
    const ack = try postMessage(a, port, "{\"text\":\"turn one\",\"model\":\"" ++ TURN_MODEL ++ "\",\"permission_mode\":\"accept-edits\"}");
    defer a.free(ack);
    try std.testing.expect(std.mem.indexOf(u8, ack, "200 OK") != null);

    const sse = try eventsFrom(a, port, &before, "\"run_done\"");
    defer a.free(sse);
    const lines = try dataLines(a, sse);
    defer a.free(lines);
    // config_changed for each given field, then the turn's user_message, then the turn.
    const user = try expectLine(lines, "{\"v\":1,\"type\":\"user_message\",\"data\":{\"run_id\":1,\"trace_id\":null,\"text\":\"turn one\",\"replaces\":null}}");
    const model_changed = try expectLine(lines, "{\"v\":1,\"type\":\"config_changed\",\"data\":{\"model\":\"" ++ TURN_MODEL ++ "\"}}");
    const mode_changed = try expectLine(lines, "{\"v\":1,\"type\":\"config_changed\",\"data\":{\"mode\":\"accept_edits\"}}");
    try std.testing.expectEqual(user, model_changed + 2);
    try std.testing.expectEqual(user, mode_changed + 1);
    try std.testing.expect(user < try expectLine(lines, "\"type\":\"text_chunk\""));
    try std.testing.expect(user < try expectLine(lines, "\"run_done\""));
    try std.testing.expectEqual(@as(usize, 2), countLines(lines, "\"type\":\"config_changed\""));

    // The turn ran on the message's model.
    try std.testing.expect(fx.mock.requestCount() > requests_before);
    try std.testing.expectEqualStrings("\"" ++ TURN_MODEL ++ "\"", try requestModel(fx.mock, requests_before));

    var after = try getState(a, port);
    defer after.deinit();
    try std.testing.expectEqualStrings("accept_edits", after.str("permission_mode"));
    try std.testing.expectEqualStrings(TURN_MODEL, after.str("model"));
    try std.testing.expect(after.int("seq") > before.int("seq"));

    // A per-message model is not the user's new default.
    try fx.expectLoginModel(START_MODEL);

    // Omitted fields keep what is in force: nothing is reset, nothing announced.
    const requests_bare = fx.mock.requestCount();
    const ack2 = try postMessage(a, port, "{\"text\":\"turn two\"}");
    defer a.free(ack2);
    try std.testing.expect(std.mem.indexOf(u8, ack2, "200 OK") != null);
    const sse2 = try eventsFrom(a, port, &after, "\"run_done\"");
    defer a.free(sse2);
    const lines2 = try dataLines(a, sse2);
    defer a.free(lines2);
    _ = try expectLine(lines2, "{\"v\":1,\"type\":\"user_message\",\"data\":{\"run_id\":2,\"trace_id\":null,\"text\":\"turn two\",\"replaces\":null}}");
    try std.testing.expectEqual(@as(usize, 0), countLines(lines2, "\"type\":\"config_changed\""));
    try std.testing.expectEqualStrings("\"" ++ TURN_MODEL ++ "\"", try requestModel(fx.mock, requests_bare));
    var after2 = try getState(a, port);
    defer after2.deinit();
    try std.testing.expectEqualStrings("accept_edits", after2.str("permission_mode"));
    try std.testing.expectEqualStrings(TURN_MODEL, after2.str("model"));
    try std.testing.expect(after2.int("seq") > after.int("seq"));

    // Fields that name what is already in force are still announced for the turn.
    const ack3 = try postMessage(a, port, "{\"text\":\"turn three\",\"model\":\"" ++ TURN_MODEL ++ "\",\"permission_mode\":\"acceptEdits\"}");
    defer a.free(ack3);
    try std.testing.expect(std.mem.indexOf(u8, ack3, "200 OK") != null);
    const sse3 = try eventsFrom(a, port, &after2, "\"run_done\"");
    defer a.free(sse3);
    const lines3 = try dataLines(a, sse3);
    defer a.free(lines3);
    const user3 = try expectLine(lines3, "{\"v\":1,\"type\":\"user_message\",\"data\":{\"run_id\":3,\"trace_id\":null,\"text\":\"turn three\",\"replaces\":null}}");
    try std.testing.expectEqual(user3, 2 + try expectLine(lines3, "{\"v\":1,\"type\":\"config_changed\",\"data\":{\"model\":\"" ++ TURN_MODEL ++ "\"}}"));
    try std.testing.expectEqual(user3, 1 + try expectLine(lines3, "{\"v\":1,\"type\":\"config_changed\",\"data\":{\"mode\":\"accept_edits\"}}"));
    try fx.expectLoginModel(START_MODEL);

    var after3 = try getState(a, port);
    defer after3.deinit();
    const saved = try commandResult(a, port, "/model " ++ TURN_MODEL, &after3);
    defer a.free(saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"ok\":true") != null);
    try fx.expectLoginModel(TURN_MODEL);
}

test "L2 web: message model/permission_mode apply before the turn, in order, without saving the login model" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    try fx.saveLoginModel(START_MODEL);

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    var stopped = false;
    defer if (!stopped) web.stop() catch {};

    try expectAppliedBeforeTurn(a, &fx, web.port);

    try web.stop();
    stopped = true;
    try std.testing.expect(fx.providerSaw("turn one"));
    try std.testing.expect(fx.providerSaw("turn two"));
    try std.testing.expect(fx.providerSaw("turn three"));
}

test "L2 web over ABI: run() answers a posted message on an ABI Session with user_message, its text and run_done" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    var stopped = false;
    defer if (!stopped) web.stop() catch {};

    var before = try getState(a, web.port);
    defer before.deinit();
    try std.testing.expectEqual(@as(usize, 24), before.str("session_id").len);
    const ack = try postMessage(a, web.port, "{\"text\":\"hello abi\"}");
    defer a.free(ack);
    try std.testing.expect(std.mem.indexOf(u8, ack, "200 OK") != null);

    const sse = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(sse);
    const lines = try dataLines(a, sse);
    defer a.free(lines);
    const user = try expectLine(lines, "{\"v\":1,\"type\":\"user_message\",\"data\":{\"run_id\":1,\"trace_id\":null,\"text\":\"hello abi\",\"replaces\":null}}");
    const text = try expectLine(lines, "{\"v\":1,\"type\":\"text_chunk\",\"run_id\":1,\"data\":\"done here\"}");
    const done = try expectLine(lines, "{\"v\":1,\"type\":\"run_done\",\"data\":{\"run_id\":1,\"trace_id\":null,\"stop_reason\":\"end_turn\",\"error_name\":null,\"model_error\":null}}");
    try std.testing.expect(user < text and text < done);

    var after = try idleState(a, web.port);
    defer after.deinit();
    try std.testing.expectEqualStrings(before.str("session_id"), after.str("session_id"));
    try std.testing.expectEqual(@as(i64, 7), after.int("input_tokens"));
    try std.testing.expect(fx.providerSaw("hello abi"));

    try web.stop();
    stopped = true;
}

test "L2 web ABI controls: startup effort and slash effort change the provider request" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    try fx.app.setReasoningEffort(.low);
    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};

    for ([_][]const u8{ "low", "high" }, 0..) |expected, index| {
        var before = try getState(a, web.port);
        defer before.deinit();
        if (index == 1) {
            const changed = try commandResult(a, web.port, "/effort high", &before);
            defer a.free(changed);
            try std.testing.expect(std.mem.indexOf(u8, changed, "\"message\":\"high\"") != null);
            try postCommand(a, web.port, "/effort invalid");
        }
        const ack = try postMessage(a, web.port, "{\"text\":\"use the selected effort\"}");
        defer a.free(ack);
        const done = try eventsFrom(a, web.port, &before, "\"run_done\"");
        defer a.free(done);
        if (index == 1) try std.testing.expect(std.mem.indexOf(u8, done, "invalid effort") != null);
        const captured = fx.mock.requestAt(index) orelse return error.TestExpectedProviderRequest;
        var body = try std.json.parseFromSlice(std.json.Value, a, captured.body(), .{});
        defer body.deinit();
        try std.testing.expectEqualStrings(expected, body.value.object.get("output_config").?.object.get("effort").?.string);
    }
}

test "L2 web ABI controls: added directories authorize writes and snapshots keep the accepted set" {
    const a = std.testing.allocator;
    var external = std.testing.tmpDir(.{});
    defer external.cleanup();
    try external.dir.createDirPath(std.testing.io, "initial");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try external.dir.realPath(std.testing.io, &root_buf)];
    const initial = try std.fs.path.join(a, &.{ root, "initial" });
    defer a.free(initial);
    const requested_path = try wireWritePath(a);
    defer a.free(requested_path);
    const parent = try a.dupeZ(u8, std.fs.path.dirname(requested_path).?);
    defer a.free(parent);
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const added = std.mem.span(pfs.realpath(parent.ptr, &real_buf) orelse return error.TestTempDirectoryUnavailable);
    const write_path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ added, std.fs.path.basename(requested_path) }, 0);
    defer a.free(write_path);
    defer pfs.unlinkPath(write_path.ptr) catch {};
    const write_sse = try writeToolSse(a, write_path);
    defer a.free(write_sse);
    var fx: AppFixture = undefined;
    try fx.setup(&.{ write_sse, TEXT_SSE });
    defer fx.deinit();
    try fx.app.addDirectory(initial);
    var svc = cc.session_service.SessionService.init(fx.app.sessionCommands());
    try std.testing.expect(svc.setPermModeNamed("accept-edits").ok);

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};
    var before = try getState(a, web.port);
    defer before.deinit();
    try std.testing.expectEqualStrings(initial, before.field("additional_dirs").array.items[0].string);
    const command = try std.fmt.allocPrint(a, "/add-dir {s}", .{added});
    defer a.free(command);
    const changed = try commandResult(a, web.port, command, &before);
    defer a.free(changed);
    try std.testing.expect(std.mem.indexOf(u8, changed, "\"ok\":true") != null);
    const missing = try std.fmt.allocPrint(a, "/add-dir {s}/missing", .{root});
    defer a.free(missing);
    try postCommand(a, web.port, missing);
    const ack = try postMessage(a, web.port, "{\"text\":\"write in the added directory\"}");
    defer a.free(ack);
    const done = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(done);
    if (!pfs.exists(write_path.ptr)) std.debug.print("added-directory write did not complete; journal: {s}\n", .{done});
    try std.testing.expect(pfs.exists(write_path.ptr));
    try std.testing.expect(std.mem.indexOf(u8, done, "\"kind\":\"permission\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, done, "\"ok\":false") != null);
    var after = try getState(a, web.port);
    defer after.deinit();
    const directories = after.field("additional_dirs").array.items;
    try std.testing.expectEqual(@as(usize, 2), directories.len);
    try std.testing.expectEqualStrings(initial, directories[0].string);
    try std.testing.expectEqualStrings(added, directories[1].string);
}

fn settingsRulePath(a: std.mem.Allocator, dir: std.Io.Dir) ![:0]u8 {
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try dir.realPath(std.testing.io, &root_buf)];
    const path = try std.fmt.allocPrintSentinel(a, "{s}/rule.txt", .{root}, 0);
    for (path) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return path;
}

fn expectSettingsRule(settings_json: []const u8, written: bool) !void {
    const a = std.testing.allocator;
    var target = std.testing.tmpDir(.{});
    defer target.cleanup();
    const path = try settingsRulePath(a, target.dir);
    defer a.free(path);
    const write_sse = try writeToolSse(a, path);
    defer a.free(write_sse);
    var fx: AppFixture = undefined;
    try fx.setupWithSettings(&.{ write_sse, TEXT_SSE }, settings_json);
    defer fx.deinit();

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};
    var before = try getState(a, web.port);
    defer before.deinit();
    const ack = try postMessage(a, web.port, "{\"text\":\"write the file\"}");
    defer a.free(ack);
    const done = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(done);
    if (std.mem.indexOf(u8, done, "\"run_done\"") == null) std.debug.print("the run did not finish; journal: {s}\n", .{done});
    try std.testing.expect(std.mem.indexOf(u8, done, "\"run_done\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, done, "\"kind\":\"permission\"") == null);
    try std.testing.expectEqual(written, pfs.exists(path.ptr));
    try std.testing.expectEqual(@as(usize, 2), fx.mock.requestCount());
}

test "L2 web ABI permissions: an allow rule in the settings runs the tool without asking and a deny rule refuses it without asking" {
    try expectSettingsRule("{\"permissions\":{\"allow\":[\"Write\"]}}", true);
    try expectSettingsRule("{\"permissions\":{\"deny\":[\"Write\"]}}", false);
}

test "L2 web ABI permissions: always allow is written to the project's local settings and covers the tool's later calls in the session" {
    const a = std.testing.allocator;
    var target = std.testing.tmpDir(.{});
    defer target.cleanup();
    const path = try settingsRulePath(a, target.dir);
    defer a.free(path);
    const write_sse = try writeToolSse(a, path);
    defer a.free(write_sse);
    const other_path = try std.fmt.allocPrintSentinel(a, "{s}.other", .{path}, 0);
    defer a.free(other_path);
    const other_write_sse = try writeToolSse(a, other_path);
    defer a.free(other_write_sse);
    var fx: AppFixture = undefined;
    try fx.setup(&.{ write_sse, TEXT_SSE, other_write_sse, TEXT_SSE });
    defer fx.deinit();
    var project_buf: [std.fs.max_path_bytes]u8 = undefined;
    fx.app.permission_ctx.match_ctx.project_root = try fx.arena.allocator().dupe(u8, project_buf[0..try target.dir.realPath(std.testing.io, &project_buf)]);

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};
    var before = try getState(a, web.port);
    defer before.deinit();
    const ack = try postMessage(a, web.port, "{\"text\":\"write the file\"}");
    defer a.free(ack);
    const asked = try eventsFrom(a, web.port, &before, "\"type\":\"ui_request\"");
    defer a.free(asked);
    const key = "\"type\":\"ui_request\",\"id\":";
    const at = std.mem.indexOf(u8, asked, key) orelse return error.TestExpectedUiRequest;
    const rest = asked[at + key.len ..];
    const id = try std.fmt.parseInt(i64, rest[0 .. std.mem.indexOfScalar(u8, rest, ',') orelse return error.TestExpectedUiRequest], 10);
    var answer_buf: [96]u8 = undefined;
    const answer = try std.fmt.bufPrint(&answer_buf, "{{\"id\":{d},\"choice\":\"allow_always\"}}", .{id});
    const resp = try request(a, web.port, "POST", "/respond", answer, null);
    defer a.free(resp);
    const done = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(done);
    try std.testing.expect(std.mem.indexOf(u8, done, "\"run_done\"") != null);
    try std.testing.expect(pfs.exists(path.ptr));
    const settings = try target.dir.readFileAlloc(std.testing.io, ".claude/settings.local.json", a, .limited(1 << 16));
    defer a.free(settings);
    try std.testing.expect(std.mem.indexOf(u8, settings, "\"Write\"") != null);

    var between = try getState(a, web.port);
    defer between.deinit();
    const again = try postMessage(a, web.port, "{\"text\":\"write another file\"}");
    defer a.free(again);
    const second = try eventsFrom(a, web.port, &between, "\"run_done\"");
    defer a.free(second);
    if (std.mem.indexOf(u8, second, "\"run_done\"") == null) std.debug.print("the second run did not finish; journal: {s}\n", .{second});
    try std.testing.expect(std.mem.indexOf(u8, second, "\"run_done\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "\"type\":\"ui_request\"") == null);
    try std.testing.expect(pfs.exists(other_path.ptr));
}

fn runOneWebMessage(fx: *AppFixture) !void {
    return runWebMessage(fx, "hello");
}

fn runWebMessage(fx: *AppFixture, text: []const u8) !void {
    const a = std.testing.allocator;
    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};
    var before = try getState(a, web.port);
    defer before.deinit();
    const body = try std.fmt.allocPrint(a, "{{\"text\":{f}}}", .{std.json.fmt(text, .{})});
    defer a.free(body);
    const ack = try postMessage(a, web.port, body);
    defer a.free(ack);
    const done = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(done);
    if (std.mem.indexOf(u8, done, "\"run_done\"") == null) std.debug.print("the run did not finish; journal: {s}\n", .{done});
    try std.testing.expect(std.mem.indexOf(u8, done, "\"run_done\"") != null);
}

test "L2 web ABI session: request overrides from the configuration reach the provider request" {
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    fx.app.config.max_tokens = 1234;
    try runOneWebMessage(&fx);
    try std.testing.expect(fx.providerSaw("\"max_tokens\":1234,"));
}

test "L2 web ABI session: --rsi with --rsi-policy opens the Session and runs a turn" {
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    const instruction = "RSI web fixture";
    const hash = core.harnessmm.sha256(instruction);
    const policy = try std.fmt.allocPrint(fx.arena.allocator(),
        \\{{"schema_version":1,"feature_schema":"{s}","model":"test-model","seed":{{"instruction":"{s}","sha256":"{s}","router":{{"instruction_sha256":"{s}","intercept":1,"weights":[0,0,0,0,0],"threshold":0.5,"minimum":[0,0,0,0,0],"maximum":[100,100,1,1,1]}}}}}}
    , .{ core.skill_rsi.FEATURE_SCHEMA, instruction, &hash, &hash });
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "rsi-policy.json", .data = policy });
    fx.app.config.rsi = true;
    fx.app.config.harnessmm = true;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try fx.tmp.dir.realPath(std.testing.io, &root_buf)];
    fx.app.config.rsi_policy_path = try std.fs.path.join(fx.arena.allocator(), &.{ root, "rsi-policy.json" });
    try runWebMessage(&fx, "read before editing");
    try std.testing.expectEqual(@as(usize, 1), fx.mock.requestCount());
}

test "L2 session run policy: the provider's model tiers are sent, and a Session accepts them" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    fx.app.model_tiers_table = (try core.model_tiers.parseTableFromConfig(fx.app.allocator,
        \\{"model_tiers":{"anthropic":{"low":{"model":"tier-low-model","effort":"medium"},"high":{"effort":"high"}}}}
    )).?;
    const policy = try cc.session_open.runPolicyJson(fx.app.sessionPolicy(), a, .{ .configured_mcp = false });
    defer a.free(policy);
    try std.testing.expect(std.mem.indexOf(u8, policy, "\"model_tiers\":{\"low\":{\"model\":\"tier-low-model\",\"effort\":\"medium\"},\"mid\":{},\"high\":{\"effort\":\"high\"}}") != null);
    try runOneWebMessage(&fx);
}

test "L2 web ABI session: a sub-agent asked for the low tier gets the tier in force when its run starts" {
    const a = std.testing.allocator;
    const delegate = try taskToolSse(a, "Task", "{\"description\":\"tiered child\",\"prompt\":\"answer\",\"model\":\"low\"}");
    defer a.free(delegate);
    var fx: AppFixture = undefined;
    try fx.setup(&.{ delegate, TEXT_SSE, TEXT_SSE, delegate, TEXT_SSE, TEXT_SSE });
    defer fx.deinit();
    fx.app.model_tiers_table = (try core.model_tiers.parseTableFromConfig(fx.app.allocator,
        \\{"model_tiers":{"anthropic":{"low":{"model":"tier-low-model"}}}}
    )).?;

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};
    const message = "{\"text\":\"delegate\",\"permission_mode\":\"bypassPermissions\"}";
    var before = try getState(a, web.port);
    defer before.deinit();
    const first_ack = try postMessage(a, web.port, message);
    defer a.free(first_ack);
    const first = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"run_done\"") != null);
    try std.testing.expectEqual(@as(usize, 3), fx.mock.requestCount());
    try std.testing.expectEqualStrings("\"tier-low-model\"", try requestModel(fx.mock, 1));

    fx.app.model_tiers_table.?.deinit();
    fx.app.model_tiers_table = null;
    var between = try getState(a, web.port);
    defer between.deinit();
    const second_ack = try postMessage(a, web.port, message);
    defer a.free(second_ack);
    const second = try eventsFrom(a, web.port, &between, "\"run_done\"");
    defer a.free(second);
    try std.testing.expect(std.mem.indexOf(u8, second, "\"run_done\"") != null);
    try std.testing.expectEqual(@as(usize, 6), fx.mock.requestCount());
    try std.testing.expectEqualStrings("\"" ++ START_MODEL ++ "\"", try requestModel(fx.mock, 4));
}

test "L2 web ABI session: the route owns the complete authentication scheme or refuses it" {
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var name = [_]u8{'x'} ** 250;
    fx.app.config.auth_scheme = .{ .api_key_header = name[0..249] };
    const route = try cc.session_open.route(fx.app.sessionRoute());
    name[0] = 'y';
    try std.testing.expectEqualStrings("header:" ++ ("x" ** 249), route.auth_scheme.text().?);
    fx.app.config.auth_scheme = .{ .api_key_header = &name };
    try std.testing.expectError(error.ProviderNotOnAbi, cc.session_open.target(fx.app.sessionRoute()));
}

test "L2 web ABI session: the route's authentication scheme decides the header the credential travels in" {
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    fx.app.config.auth_scheme = .{ .api_key_header = "x-relay-key" };
    try runOneWebMessage(&fx);
    const sent = fx.mock.requestAt(0) orelse return error.TestExpectedProviderRequest;
    try std.testing.expect(std.ascii.indexOfIgnoreCase(sent.raw, "x-relay-key: test-key") != null);
}

test "L2 web ABI session: a credential the session replaced between runs is the one the next request carries" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};
    var before = try getState(a, web.port);
    defer before.deinit();
    const first_ack = try postMessage(a, web.port, "{\"text\":\"first\"}");
    defer a.free(first_ack);
    const first = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(first);
    var idle = try getState(a, web.port);
    defer idle.deinit();
    fx.app.api_key = "rotated-test-key";
    const second_ack = try postMessage(a, web.port, "{\"text\":\"second\"}");
    defer a.free(second_ack);
    const second = try eventsFrom(a, web.port, &idle, "\"run_done\"");
    defer a.free(second);
    try std.testing.expectEqual(@as(usize, 2), fx.mock.requestCount());
    const earlier = fx.mock.requestAt(0) orelse return error.TestExpectedProviderRequest;
    const later = fx.mock.requestAt(1) orelse return error.TestExpectedProviderRequest;
    try std.testing.expect(std.mem.indexOf(u8, earlier.raw, "Bearer test-key") != null);
    try std.testing.expect(std.mem.indexOf(u8, later.raw, "Bearer rotated-test-key") != null);
    try std.testing.expect(std.mem.indexOf(u8, later.body(), "first") != null);
}

test "L2 web ABI session: a Skill installed for the user is offered to the model" {
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(std.testing.io, ".agents/skills/web-offered");
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".agents/skills/web-offered/SKILL.md", .data = "---\nname: web-offered\ndescription: WEB_SKILL_SENTINEL for the web session\n---\nFollow the web skill.\n" });
    try runOneWebMessage(&fx);
    try std.testing.expect(fx.providerSaw("WEB_SKILL_SENTINEL"));
}

test "L2 web ABI session: a Skill installed between two runs is offered to the model on the next run" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{ TEXT_SSE, TEXT_SSE });
    defer fx.deinit();
    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};
    var before = try getState(a, web.port);
    defer before.deinit();
    const first_ack = try postMessage(a, web.port, "{\"text\":\"hello\"}");
    defer a.free(first_ack);
    const first = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"run_done\"") != null);
    try std.testing.expect(!fx.providerSaw("WEB_LATE_SKILL_SENTINEL"));

    try fx.tmp.dir.createDirPath(std.testing.io, ".agents/skills/web-late");
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".agents/skills/web-late/SKILL.md", .data = "---\nname: web-late\ndescription: WEB_LATE_SKILL_SENTINEL for the web session\n---\nFollow the late web skill.\n" });
    var between = try getState(a, web.port);
    defer between.deinit();
    const second_ack = try postMessage(a, web.port, "{\"text\":\"hello again\"}");
    defer a.free(second_ack);
    const second = try eventsFrom(a, web.port, &between, "\"run_done\"");
    defer a.free(second);
    try std.testing.expect(std.mem.indexOf(u8, second, "\"run_done\"") != null);
    try std.testing.expect(fx.providerSaw("WEB_LATE_SKILL_SENTINEL"));
}

test "L2 web ABI session: a configured MCP server is connected through the Session and its tools are offered to the model" {
    const mock_mcp = "zig-out/bin/mock_mcp_server";
    if (!pfs.exists(mock_mcp)) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = pfs.getCwd(&cwd_buffer) orelse return error.TestNoCwd;
    const servers = try std.fmt.allocPrint(a, "{{\"mcpServers\":{{\"webmock\":{{\"command\":\"{s}/{s}\"}}}}}}", .{ cwd, mock_mcp });
    defer a.free(servers);
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.json", .data = servers });
    fx.app.config.mcp_connect = .disabled;
    try runOneWebMessage(&fx);
    try std.testing.expect(fx.providerSaw("mcp__webmock__"));
}

test "U6 A4: /state 快照含 agent roster(attach 见已 spawn 的 agent)" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var host = try DefaultRunHost.open(fx.app, false);
    defer host.close() catch unreachable;
    try host.abi.publish();
    const session = host.abi.session;
    const original_api = session.api;
    var jobs = original_api.jobs().raw.*;
    jobs.list = struct {
        fn list(_: ?*sdk.types.SessionHandle, _: sdk.types.BytesViewV1, out: ?*sdk.types.OwnedBytesV1, _: ?*sdk.types.OwnedBytesV1) callconv(.c) u32 {
            const json = std.heap.c_allocator.dupe(u8,
                \\{"agent":[{"id":"agent_1","agent_type":"Explore","status":"running","turns":1,"tool_calls":3,"foreground":false}]}
            ) catch return sdk.types.STATUS_OUT_OF_MEMORY;
            out.?.* = .{ .ptr = json.ptr, .len = json.len };
            return sdk.types.STATUS_OK;
        }
    }.list;
    var table = original_api.raw.*;
    table.jobs = &jobs;
    session.api = try sdk.Api.validate(&table);
    defer session.api = original_api;
    const wb = &host.resources.backend;
    var inbox = cc.web_submission.SubmissionQueue.init(a);
    defer inbox.deinit();
    var generating = std.atomic.Value(bool).init(false);
    var src: cc.web_session.StateSource = .{ .wb = wb, .inbox = &inbox, .journal = wb.journal, .generating = &generating, .abi = &host.abi };
    const json = try cc.web_session.StateSource.snapshot(&src, a);
    defer a.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"agents\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"agent_type\":\"Explore\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"state\":\"running\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"tool_calls\":3") != null);
    // seq 与它所属的 journal epoch 也在(附着握手:?since=seq&epoch=epoch)。
    try std.testing.expect(std.mem.indexOf(u8, json, "\"seq\":") != null);
    var epoch_buf: [40]u8 = undefined;
    const epoch_field = try std.fmt.bufPrint(&epoch_buf, "\"epoch\":\"{s}\"", .{&wb.journal.epochHex()});
    try std.testing.expect(std.mem.indexOf(u8, json, epoch_field) != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"plugin_inventory\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "metacodes.plugin-inventory/v1") != null);
}

fn unregisteredNoteWithSuggestion(a: std.mem.Allocator, name: []const u8, suggestion: ?[]const u8) ![]u8 {
    if (suggestion) |s| {
        return std.fmt.allocPrint(a, "{{\"v\":1,\"type\":\"command_result\",\"data\":{{\"command\":\"{s}\",\"ok\":true,\"error_name\":null,\"message\":\"/{s} is not a registered command or skill, so it was sent as a message. Did you mean /{s}?\"}}}}", .{ name, name, s });
    }
    return std.fmt.allocPrint(a, "{{\"v\":1,\"type\":\"command_result\",\"data\":{{\"command\":\"{s}\",\"ok\":true,\"error_name\":null,\"message\":\"/{s} is not a registered command or skill, so it was sent as a message.\"}}}}", .{ name, name });
}

fn unregisteredNote(a: std.mem.Allocator, name: []const u8) ![]u8 {
    return unregisteredNoteWithSuggestion(a, name, null);
}

fn expectSentAsTyped(host: *DefaultRunHost, line: []const u8, expected: []const u8) !void {
    const a = std.testing.allocator;
    const wb = &host.resources.backend;
    const cursor = wb.journal.count();
    var batch: cc.web_session.CommandBatch = .{};
    defer batch.deinit(a);
    cc.web_session.execAbiCommand(&host.abi, wb, a, line, &batch);
    const lines = (try wb.journal.waitSince(a, cursor, 1)) orelse return error.NoJournal;
    defer {
        for (lines) |journal_line| a.free(journal_line);
        a.free(lines);
    }
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqualStrings(expected, lines[0]);
    try std.testing.expect(batch.run_planned);
    try std.testing.expectEqual(@as(usize, 1), batch.inputs.items.len);
    try std.testing.expectEqualStrings(line, batch.inputs.items[0]);
    try std.testing.expectEqual(@as(usize, 1), batch.echoes.items.len);
    try std.testing.expectEqualStrings(line, batch.echoes.items[0].text);
}

fn expectUnsupported(host: *DefaultRunHost, line: []const u8, command: []const u8) !void {
    const a = std.testing.allocator;
    const wb = &host.resources.backend;
    const cursor = wb.journal.count();
    var batch: cc.web_session.CommandBatch = .{};
    defer batch.deinit(a);
    cc.web_session.execAbiCommand(&host.abi, wb, a, line, &batch);
    try std.testing.expect(!batch.run_planned);
    try std.testing.expectEqual(@as(usize, 0), batch.inputs.items.len);
    const lines = (try wb.journal.waitSince(a, cursor, 1)) orelse return error.NoJournal;
    defer {
        for (lines) |journal_line| a.free(journal_line);
        a.free(lines);
    }
    const unsupported = try std.fmt.allocPrint(a, "{{\"v\":1,\"type\":\"command_result\",\"data\":{{\"command\":\"{s}\",\"ok\":false,\"error_name\":\"CommandUnsupported\",\"message\":\"unsupported here: {s}\"}}}}", .{ command, line });
    defer a.free(unsupported);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqualStrings(unsupported, lines[0]);
}

test "parity: /vim is no command or Skill, so web/daemon queue it for the model as typed with the TUI's note" {
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var host = try DefaultRunHost.open(fx.app, false);
    defer host.close() catch unreachable;
    const a = std.testing.allocator;
    const session_intent = cc.session_intent;

    for (session_intent.BUILTIN_VERBS) |spec| try std.testing.expect(!std.mem.eql(u8, spec.name, "vim"));
    try std.testing.expect(session_intent.parse("/vim") == .skill);

    const note = try unregisteredNote(a, "vim");
    defer a.free(note);
    try expectSentAsTyped(&host, "/vim", note);
    const with_arguments = try unregisteredNote(a, "frobnicate");
    defer a.free(with_arguments);
    try expectSentAsTyped(&host, "/frobnicate the widget", with_arguments);
    try std.testing.expectEqual(@as(usize, 0), fx.mock.requestCount());
}

test "parity: web/daemon queue /theme and the other names metacodes-tui does not register for the model, with its note, and save no theme" {
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var host = try DefaultRunHost.open(fx.app, false);
    defer host.close() catch unreachable;
    const a = std.testing.allocator;

    const Case = struct { line: []const u8, name: []const u8, suggestion: ?[]const u8 = null };
    for ([_]Case{
        .{ .line = "/theme light", .name = "theme" },
        .{ .line = "/theme", .name = "theme" },
        .{ .line = "/kg", .name = "kg" },
        .{ .line = "/cost", .name = "cost" },
        .{ .line = "/models", .name = "models", .suggestion = "model" },
        .{ .line = "/tools", .name = "tools", .suggestion = "hooks" },
        .{ .line = "/loop on 3", .name = "loop" },
        .{ .line = "/doctor", .name = "doctor" },
        .{ .line = "/config path", .name = "config" },
        .{ .line = "/btw what changed", .name = "btw", .suggestion = "bug" },
        .{ .line = "/recap", .name = "recap" },
        .{ .line = "/alias", .name = "alias" },
        .{ .line = "/providers", .name = "providers" },
        .{ .line = "/md-test", .name = "md-test" },
        .{ .line = "/task-test:a label", .name = "task-test:a" },
        .{ .line = "/model:deploy prod", .name = "model:deploy" },
    }) |case| {
        const note = try unregisteredNoteWithSuggestion(a, case.name, case.suggestion);
        defer a.free(note);
        try expectSentAsTyped(&host, case.line, note);
    }
    try std.testing.expectEqual(@as(usize, 0), fx.mock.requestCount());
    if (fx.tmp.dir.readFileAlloc(std.testing.io, "config.json", a, .limited(1 << 16))) |config| {
        defer a.free(config);
        try std.testing.expect(std.mem.indexOf(u8, config, "theme") == null);
    } else |err| try std.testing.expectEqual(error.FileNotFound, err);
}

test "parity: a / line whose name metacodes-tui cannot read as a command is queued as plain text without a note" {
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var host = try DefaultRunHost.open(fx.app, false);
    defer host.close() catch unreachable;
    const queued = "{\"v\":1,\"type\":\"command_result\",\"data\":{\"command\":\"prompt\",\"ok\":true,\"error_name\":null,\"message\":\"queued for run\"}}";
    for ([_][]const u8{ "/usr/local/bin/tool --help", "/ spaced", "/-dash", "/a.b" }) |line| try expectSentAsTyped(&host, line, queued);
}

test "parity: web/daemon still answer a command metacodes-tui registers but they cannot run, and a Skill, as unsupported" {
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(std.testing.io, ".agents/skills/web-offered");
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".agents/skills/web-offered/SKILL.md", .data = "---\nname: web-offered\ndescription: offered to the web session\n---\nFollow the web skill.\n" });
    try fx.tmp.dir.createDirPath(std.testing.io, ".agents/skills/background-only");
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".agents/skills/background-only/SKILL.md", .data = "---\nname: background-only\ndescription: only the model calls it\nuser-invocable: false\n---\nModel only.\n" });
    var host = try DefaultRunHost.open(fx.app, false);
    defer host.close() catch unreachable;
    const a = std.testing.allocator;

    const Case = struct { line: []const u8, command: []const u8 };
    for ([_]Case{
        .{ .line = "/login", .command = "login" },
        .{ .line = "/status", .command = "status" },
        .{ .line = "/help", .command = "help" },
        .{ .line = "/teamwork build it", .command = "teamwork" },
        .{ .line = "/model", .command = "model" },
        .{ .line = "/web-offered", .command = "web-offered" },
        .{ .line = "/web-offered with words", .command = "web-offered" },
    }) |case| try expectUnsupported(&host, case.line, case.command);

    const model_only = try unregisteredNote(a, "background-only");
    defer a.free(model_only);
    try expectSentAsTyped(&host, "/background-only", model_only);
    try std.testing.expectEqual(@as(usize, 0), fx.mock.requestCount());
}

test "L2 serve parity: an unregistered /name reaches the model as typed and the Host gets the TUI's note first" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};
    var before = try getState(a, web.port);
    defer before.deinit();
    try postCommand(a, web.port, "/frobnicate the widget");
    const sse = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(sse);
    const lines = try dataLines(a, sse);
    defer a.free(lines);
    const note = try unregisteredNote(a, "frobnicate");
    defer a.free(note);
    const noted = try expectLine(lines, note);
    const echoed = try expectLine(lines, "\"type\":\"user_message\"");
    try std.testing.expect(std.mem.indexOf(u8, lines[echoed], "\"text\":\"/frobnicate the widget\"") != null);
    try std.testing.expect(noted < echoed);
    _ = try expectLine(lines, "\"type\":\"run_done\"");
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "CommandUnsupported"));
    try std.testing.expectEqual(@as(usize, 1), fx.mock.requestCount());
    try std.testing.expect(fx.providerSaw("/frobnicate the widget"));
}

test "L2 serve parity: a typoed slash command includes Did you mean in the Host note" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};
    var before = try getState(a, web.port);
    defer before.deinit();
    try postCommand(a, web.port, "/modle");
    const sse = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(sse);
    const lines = try dataLines(a, sse);
    defer a.free(lines);
    const note = try unregisteredNoteWithSuggestion(a, "modle", "model");
    defer a.free(note);
    const noted = try expectLine(lines, note);
    const echoed = try expectLine(lines, "\"type\":\"user_message\"");
    try std.testing.expect(noted < echoed);
    _ = try expectLine(lines, "\"type\":\"run_done\"");
    try std.testing.expectEqual(@as(usize, 1), fx.mock.requestCount());
}

test "L2 web ABI commands: edit rewinds the real history and a refused edit starts no run" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};
    var before = try getState(a, web.port);
    defer before.deinit();
    const ack = try postMessage(a, web.port, "{\"text\":\"original-before-edit-unique\"}");
    defer a.free(ack);
    const first = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(first);
    var idle = try getState(a, web.port);
    defer idle.deinit();
    const refused = try commandResult(a, web.port, "/edit 2 cannot-edit-an-assistant", &idle);
    defer a.free(refused);
    try std.testing.expect(std.mem.indexOf(u8, refused, "\"ok\":false") != null);
    const edited = try commandResult(a, web.port, "/edit 1 replacement-after-edit-unique", &idle);
    defer a.free(edited);
    const second = try eventsFrom(a, web.port, &idle, "\"run_done\"");
    defer a.free(second);
    try std.testing.expect(std.mem.indexOf(u8, second, "\"replaces\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "\"run_id\":2") != null);
    try std.testing.expectEqual(@as(usize, 2), fx.mock.requestCount());
    const body = (fx.mock.requestAt(1) orelse return error.TestExpectedProviderRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, body, "replacement-after-edit-unique") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "original-before-edit-unique") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "done here") == null);
}

test "L2 web ABI commands: retry reruns the last user message without the answer it replaces, and refuses an empty history" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};
    var before = try getState(a, web.port);
    defer before.deinit();
    const empty = try commandResult(a, web.port, "/retry", &before);
    defer a.free(empty);
    try std.testing.expect(std.mem.indexOf(u8, empty, "\"ok\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty, "no user message to retry") != null);
    try std.testing.expectEqual(@as(usize, 0), fx.mock.requestCount());

    var asked = try getState(a, web.port);
    defer asked.deinit();
    const ack = try postMessage(a, web.port, "{\"text\":\"question-to-retry-unique\"}");
    defer a.free(ack);
    const first = try eventsFrom(a, web.port, &asked, "\"run_done\"");
    defer a.free(first);
    var idle = try getState(a, web.port);
    defer idle.deinit();
    const retried = try commandResult(a, web.port, "/retry", &idle);
    defer a.free(retried);
    try std.testing.expect(std.mem.indexOf(u8, retried, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, retried, "queued for run") != null);
    const second = try eventsFrom(a, web.port, &idle, "\"run_done\"");
    defer a.free(second);
    try std.testing.expect(std.mem.indexOf(u8, second, "\"run_id\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "\"type\":\"user_message\"") == null);
    try std.testing.expectEqual(@as(usize, 2), fx.mock.requestCount());
    const body = (fx.mock.requestAt(1) orelse return error.TestExpectedProviderRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, body, "question-to-retry-unique") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "done here") == null);
}

test "L2 web ABI state: tasks created and updated by the kernel appear in the HTTP snapshot" {
    const a = std.testing.allocator;
    const create = try taskToolSse(a, "TaskCreate", "{\"subject\":\"original ABI task\",\"description\":\"from the kernel\",\"activeForm\":\"working\"}");
    defer a.free(create);
    const update = try taskToolSse(a, "TaskUpdate", "{\"taskId\":\"1\",\"subject\":\"updated ABI task\",\"status\":\"in_progress\",\"owner\":\"worker\"}");
    defer a.free(update);
    var fx: AppFixture = undefined;
    try fx.setup(&.{ create, update, TEXT_SSE });
    defer fx.deinit();
    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};
    var before = try getState(a, web.port);
    defer before.deinit();
    try std.testing.expectEqual(@as(usize, 0), before.field("tasks").array.items.len);
    const ack = try postMessage(a, web.port, "{\"text\":\"create a task and update it\"}");
    defer a.free(ack);
    const done = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(done);
    var after = try getState(a, web.port);
    defer after.deinit();
    const tasks = after.field("tasks").array.items;
    try std.testing.expectEqual(@as(usize, 1), tasks.len);
    try std.testing.expectEqualStrings("1", tasks[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("updated ABI task", tasks[0].object.get("subject").?.string);
    try std.testing.expectEqualStrings("in_progress", tasks[0].object.get("state").?.string);
    try std.testing.expectEqual(@as(usize, 3), fx.mock.requestCount());
}

test "L2 web ABI state: trace reads the kernel Session when launched from a project subdirectory" {
    const a = std.testing.allocator;
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const previous = try a.dupeZ(u8, pfs.getCwd(&cwd_buf) orelse return error.TestCwdUnavailable);
    defer a.free(previous);
    const nested = try std.fmt.allocPrintSentinel(a, "{s}/apps/cli", .{previous}, 0);
    defer a.free(nested);
    if (pfs.chdir(nested.ptr) != 0) return error.TestChdirFailed;
    defer _ = pfs.chdir(previous.ptr);
    var fx: AppFixture = undefined;
    try fx.setupConfigured(&.{TEXT_SSE}, null, true, false);
    defer fx.deinit();
    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};
    var before = try getState(a, web.port);
    defer before.deinit();
    const ack = try postMessage(a, web.port, "{\"text\":\"record this provider turn\"}");
    defer a.free(ack);
    const done = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(done);
    const response = try request(a, web.port, "GET", "/spans", "", null);
    defer a.free(response);
    try std.testing.expect(std.mem.indexOf(u8, response, "200 OK") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, responseBody(response), .{});
    defer parsed.deinit();
    const spans = parsed.value.object.get("resourceSpans").?.array.items[0].object.get("scopeSpans").?.array.items[0].object.get("spans").?.array.items;
    try std.testing.expect(spans.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, response, "chat ") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "invoke_agent") != null);
}

fn taskToolSse(a: std.mem.Allocator, name: []const u8, input: []const u8) ![]u8 {
    const escaped = try std.json.Stringify.valueAlloc(a, input, .{});
    defer a.free(escaped);
    return std.fmt.allocPrint(a, "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_task\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":0}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_{s}\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
        "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
        "data: {{\"type\":\"message_stop\"}}\n\n", .{ name, name, escaped });
}

/// A stream frame carrying a business code this codebase has never heard of.
const BUSINESS_ERROR_SSE = "data: {\"type\":\"error\",\"error\":{\"type\":\"billing_error\",\"code\":\"insufficient_balance\",\"message\":\"Balance too low\"},\"request_id\":\"req-web-1\"}\n\n";

/// The completion notification of issue #408: a failed turn says why in the
/// journal line a frontend already reads, and the next turn's line is clean.
fn expectModelFailureOnRunDone(a: std.mem.Allocator, port: u16) !void {
    var before = try getState(a, port);
    defer before.deinit();
    const ack = try postMessage(a, port, "{\"text\":\"fails\"}");
    defer a.free(ack);
    const failed = try eventsFrom(a, port, &before, "\"run_done\"");
    defer a.free(failed);
    const failed_lines = try dataLines(a, failed);
    defer a.free(failed_lines);
    _ = try expectLineWithU64Tail(
        failed_lines,
        "{\"v\":1,\"type\":\"run_done\",\"data\":{\"run_id\":1,\"trace_id\":null,\"stop_reason\":\"api_error\",\"error_name\":null,\"model_error\":{\"category\":\"unknown\",\"code\":\"insufficient_balance\",\"type\":\"billing_error\",\"message\":\"Balance too low\",\"http_status\":200,\"request_id\":\"req-web-1\",\"retry\":\"unknown\",\"retry_after_ms\":null,\"attempts\":1,\"truncated\":false,\"synthetic_message\":false,\"elapsed_ms\":",
        "}}}",
    );

    var after = try getState(a, port);
    defer after.deinit();
    const ack2 = try postMessage(a, port, "{\"text\":\"succeeds\"}");
    defer a.free(ack2);
    const clean = try eventsFrom(a, port, &after, "\"run_done\"");
    defer a.free(clean);
    const clean_lines = try dataLines(a, clean);
    defer a.free(clean_lines);
    _ = try expectLine(clean_lines, "{\"v\":1,\"type\":\"run_done\",\"data\":{\"run_id\":2,\"trace_id\":null,\"stop_reason\":\"end_turn\",\"error_name\":null,\"model_error\":null}}");
}

test "L2 web: run_done carries the model failure's detail and a later success carries none (#408)" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{ BUSINESS_ERROR_SSE, TEXT_SSE });
    defer fx.deinit();
    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    var stopped = false;
    defer if (!stopped) web.stop() catch {};
    try expectModelFailureOnRunDone(a, web.port);
    try web.stop();
    stopped = true;
}

test "L2 web: a refused field queues nothing; an unusable model applies neither field and runs no turn" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    try fx.saveLoginModel(START_MODEL);

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    var stopped = false;
    defer if (!stopped) web.stop() catch {};

    var before = try getState(a, web.port);
    defer before.deinit();

    // Refused at the transport: 400, nothing queued.
    for ([_][]const u8{
        "{\"text\":\"bad mode\",\"permission_mode\":\"plan\"}",
        "{\"text\":\"bad mode\",\"permission_mode\":\"\"}",
        "{\"text\":\"bad model\",\"model\":\"\"}",
        "{\"text\":\"bad model\",\"model\":7}",
        // Refused, not ignored: this host does not de-duplicate (#447).
        "{\"text\":\"bad key\",\"idempotency_key\":\"im:evt-0001\"}",
    }) |body| {
        const resp = try postMessage(a, web.port, body);
        defer a.free(resp);
        std.testing.expect(std.mem.indexOf(u8, resp, "400 Bad Request") != null) catch |err| {
            std.debug.print("expected 400 for {s}, got:\n{s}\n", .{ body, resp });
            return err;
        };
    }
    {
        const resp = try postMessage(a, web.port, "{\"text\":\"bad mode\",\"permission_mode\":\"plan\"}");
        defer a.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, responseBody(resp), "invalid permission_mode") != null);
    }
    {
        const resp = try postMessage(a, web.port, "{\"text\":\"bad key\",\"idempotency_key\":\"im:evt-0001\"}");
        defer a.free(resp);
        try std.testing.expectEqualStrings("{\"error\":\"idempotency_key not supported: this host does not de-duplicate messages\"}", responseBody(resp));
    }

    // Accepted, but the model is not this provider's: neither field applies, no turn runs.
    const requests_before = fx.mock.requestCount();
    const ack = try postMessage(a, web.port, "{\"text\":\"turn three\",\"model\":\"" ++ FOREIGN_MODEL ++ "\",\"permission_mode\":\"bypassPermissions\"}");
    defer a.free(ack);
    try std.testing.expect(std.mem.indexOf(u8, ack, "200 OK") != null);
    const sse = try eventsFrom(a, web.port, &before, "\"message_rejected\"");
    defer a.free(sse);
    const lines = try dataLines(a, sse);
    defer a.free(lines);
    const rejected = lines[try expectLine(lines, "\"message_rejected\"")];
    try std.testing.expectEqualStrings(
        "{\"v\":1,\"type\":\"message_rejected\",\"data\":{\"message\":\"model not available for current provider\",\"text\":\"turn three\",\"model\":\"" ++ FOREIGN_MODEL ++ "\",\"permission_mode\":\"bypass_permissions\"}}",
        rejected,
    );
    // FIFO: the refused bodies would have been taken before this one.
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "\"user_message\""));
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "\"type\":\"config_changed\""));
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "bad mode"));
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "bad model"));
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "bad key"));

    var after = try getState(a, web.port);
    defer after.deinit();
    try std.testing.expectEqualStrings("default", after.str("permission_mode"));
    try std.testing.expectEqualStrings(START_MODEL, after.str("model"));
    try std.testing.expect(!after.field("generating").bool);
    try std.testing.expectEqual(requests_before, fx.mock.requestCount());
    try fx.expectLoginModel(START_MODEL);

    try web.stop();
    stopped = true;
    try std.testing.expect(!fx.providerSaw("turn three"));
    try std.testing.expect(!fx.providerSaw("bad mode"));
    try std.testing.expect(!fx.providerSaw("bad model"));
    try std.testing.expect(!fx.providerSaw("bad key"));
}

test "L2 web: /state seq grows across a run; pending_request_id names the open question, then 0" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{ ASK_SSE, TEXT_SSE });
    defer fx.deinit();

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    var stopped = false;
    defer if (!stopped) web.stop() catch {};

    var idle = try getState(a, web.port);
    defer idle.deinit();
    try std.testing.expectEqual(@as(i64, 0), idle.int("pending_request_id"));

    const ack = try postMessage(a, web.port, "{\"text\":\"ask me\",\"permission_mode\":\"bypassPermissions\"}");
    defer a.free(ack);
    try std.testing.expect(std.mem.indexOf(u8, ack, "200 OK") != null);

    const asked = try eventsFrom(a, web.port, &idle, "\"type\":\"ui_request\"");
    defer a.free(asked);
    const key = "\"type\":\"ui_request\",\"id\":";
    const at = std.mem.indexOf(u8, asked, key) orelse return error.TestExpectedUiRequest;
    const rest = asked[at + key.len ..];
    const id = try std.fmt.parseInt(i64, rest[0 .. std.mem.indexOfScalar(u8, rest, ',') orelse return error.TestExpectedUiRequest], 10);
    try std.testing.expect(id > 0);

    var pending = try getState(a, web.port);
    defer pending.deinit();
    try std.testing.expectEqual(id, pending.int("pending_request_id"));
    try std.testing.expect(pending.field("generating").bool);
    try std.testing.expectEqualStrings("bypass_permissions", pending.str("permission_mode"));
    try std.testing.expect(pending.int("seq") > idle.int("seq"));

    var answer_buf: [64]u8 = undefined;
    const answer = try std.fmt.bufPrint(&answer_buf, "{{\"id\":{d},\"answers\":[\"Red\"]}}", .{id});
    const resp = try request(a, web.port, "POST", "/respond", answer, null);
    defer a.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "200 OK") != null);

    const finished = try eventsFrom(a, web.port, &pending, "\"run_done\"");
    defer a.free(finished);
    var done = try getState(a, web.port);
    defer done.deinit();
    try std.testing.expectEqual(@as(i64, 0), done.int("pending_request_id"));
    try std.testing.expect(done.int("seq") > pending.int("seq"));
    try std.testing.expectEqualStrings(idle.str("epoch"), done.str("epoch"));

    try web.stop();
    stopped = true;
}

// ── modes the settings disable (disableBypassPermissionsMode, disableAutoMode) ─

fn postCommand(a: std.mem.Allocator, port: u16, cmd: []const u8) !void {
    const body = try std.json.Stringify.valueAlloc(a, .{ .cmd = cmd }, .{});
    defer a.free(body);
    const resp = try request(a, port, "POST", "/command", body, null);
    defer a.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "200 OK") != null);
}

/// The `command_result` line for `cmd`, posted after `from` (caller frees). A
/// refused command must not have announced a change on the way.
fn commandResult(a: std.mem.Allocator, port: u16, cmd: []const u8, from: *const State) ![]u8 {
    try postCommand(a, port, cmd);
    const sse = try eventsFrom(a, port, from, "\"command_result\"");
    defer a.free(sse);
    const lines = try dataLines(a, sse);
    defer a.free(lines);
    const result = lines[try expectLine(lines, "\"command_result\"")];
    if (std.mem.indexOf(u8, result, "\"ok\":false") != null)
        try std.testing.expectEqual(@as(usize, 0), countLines(lines, "\"type\":\"config_changed\""));
    return a.dupe(u8, result);
}

const ESCALATE = "{\"text\":\"escalate\",\"model\":\"" ++ TURN_MODEL ++ "\",\"permission_mode\":\"bypassPermissions\"}";

test "L2 web: a mode the settings disable is refused on a message and by /mode, and nothing else applies" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setupWithSettings(&.{TEXT_SSE}, "{\"permissions\":{\"disableBypassPermissionsMode\":true}}");
    defer fx.deinit();
    try fx.saveLoginModel(START_MODEL);

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    var stopped = false;
    defer if (!stopped) web.stop() catch {};

    var before = try getState(a, web.port);
    defer before.deinit();
    const requests_before = fx.mock.requestCount();

    // The message also names a valid model: it must not be switched either.
    const ack = try postMessage(a, web.port, ESCALATE);
    defer a.free(ack);
    try std.testing.expect(std.mem.indexOf(u8, ack, "200 OK") != null);
    const sse = try eventsFrom(a, web.port, &before, "\"message_rejected\"");
    defer a.free(sse);
    const lines = try dataLines(a, sse);
    defer a.free(lines);
    try std.testing.expectEqualStrings(
        "{\"v\":1,\"type\":\"message_rejected\",\"data\":{\"message\":\"bypassPermissions is disabled by settings\",\"text\":\"escalate\",\"model\":\"" ++ TURN_MODEL ++ "\",\"permission_mode\":\"bypass_permissions\"}}",
        lines[try expectLine(lines, "\"message_rejected\"")],
    );
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "\"user_message\""));
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "\"type\":\"config_changed\""));

    var after_message = try getState(a, web.port);
    defer after_message.deinit();
    try std.testing.expectEqualStrings("default", after_message.str("permission_mode"));
    try std.testing.expectEqualStrings(START_MODEL, after_message.str("model"));

    // `/mode` goes through the same check (SessionService.setPermMode), on every surface.
    for ([_][]const u8{ "/mode bypass", "/mode bypassPermissions", "/mode bypass-permissions" }) |cmd| {
        var from = try getState(a, web.port);
        defer from.deinit();
        const result = try commandResult(a, web.port, cmd, &from);
        defer a.free(result);
        try std.testing.expectEqualStrings("{\"v\":1,\"type\":\"command_result\",\"data\":{\"command\":\"mode\",\"ok\":false,\"error_name\":\"CommandRefused\",\"message\":\"bypassPermissions is disabled by settings\"}}", result);
        var after = try getState(a, web.port);
        defer after.deinit();
        try std.testing.expectEqualStrings("default", after.str("permission_mode"));
    }

    try std.testing.expectEqual(requests_before, fx.mock.requestCount());
    try fx.expectLoginModel(START_MODEL);
    try web.stop();
    stopped = true;
    try std.testing.expect(!fx.providerSaw("escalate"));
    try std.testing.expectEqual(core.types_mod.PermissionMode.default, fx.app.permMode());
}

test "L2 web: without that setting the same message and /mode apply; disableAutoMode refuses auto" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setupWithSettings(&.{TEXT_SSE}, "{\"permissions\":{\"disableAutoMode\":true}}");
    defer fx.deinit();
    try fx.saveLoginModel(START_MODEL);

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    var stopped = false;
    defer if (!stopped) web.stop() catch {};

    var before = try getState(a, web.port);
    defer before.deinit();
    const requests_before = fx.mock.requestCount();
    const ack = try postMessage(a, web.port, ESCALATE);
    defer a.free(ack);
    try std.testing.expect(std.mem.indexOf(u8, ack, "200 OK") != null);
    const sse = try eventsFrom(a, web.port, &before, "\"run_done\"");
    defer a.free(sse);
    const lines = try dataLines(a, sse);
    defer a.free(lines);
    const user = try expectLine(lines, "{\"v\":1,\"type\":\"user_message\",\"data\":{\"run_id\":1,\"trace_id\":null,\"text\":\"escalate\",\"replaces\":null}}");
    try std.testing.expectEqual(user, 2 + try expectLine(lines, "{\"v\":1,\"type\":\"config_changed\",\"data\":{\"model\":\"" ++ TURN_MODEL ++ "\"}}"));
    try std.testing.expectEqual(user, 1 + try expectLine(lines, "{\"v\":1,\"type\":\"config_changed\",\"data\":{\"mode\":\"bypass_permissions\"}}"));
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "\"message_rejected\""));
    try std.testing.expectEqualStrings("\"" ++ TURN_MODEL ++ "\"", try requestModel(fx.mock, requests_before));

    var applied = try getState(a, web.port);
    defer applied.deinit();
    try std.testing.expectEqualStrings("bypass_permissions", applied.str("permission_mode"));
    try std.testing.expectEqualStrings(TURN_MODEL, applied.str("model"));

    // disableAutoMode refuses auto, and only auto.
    {
        const result = try commandResult(a, web.port, "/mode auto", &applied);
        defer a.free(result);
        try std.testing.expectEqualStrings("{\"v\":1,\"type\":\"command_result\",\"data\":{\"command\":\"mode\",\"ok\":false,\"error_name\":\"CommandRefused\",\"message\":\"auto mode is disabled by settings\"}}", result);
        var after = try getState(a, web.port);
        defer after.deinit();
        try std.testing.expectEqualStrings("bypass_permissions", after.str("permission_mode"));
    }
    {
        var from = try getState(a, web.port);
        defer from.deinit();
        const result = try commandResult(a, web.port, "/mode default", &from);
        defer a.free(result);
        try std.testing.expect(std.mem.indexOf(u8, result, "\"ok\":true") != null);
    }
    {
        var from = try getState(a, web.port);
        defer from.deinit();
        const result = try commandResult(a, web.port, "/mode bypass", &from);
        defer a.free(result);
        try std.testing.expect(std.mem.indexOf(u8, result, "\"ok\":true") != null);
        var after = try getState(a, web.port);
        defer after.deinit();
        try std.testing.expectEqualStrings("bypass_permissions", after.str("permission_mode"));
    }

    try web.stop();
    stopped = true;
}

test "L2 web: a bare /mode reports the mode in force and changes nothing (#1073)" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    var stopped = false;
    defer if (!stopped) web.stop() catch {};

    const requests_before = fx.mock.requestCount();
    for (0..2) |_| {
        var from = try getState(a, web.port);
        defer from.deinit();
        try std.testing.expectEqualStrings("default", from.str("permission_mode"));
        try postCommand(a, web.port, "/mode");
        const sse = try eventsFrom(a, web.port, &from, "\"command_result\"");
        defer a.free(sse);
        const lines = try dataLines(a, sse);
        defer a.free(lines);
        try std.testing.expectEqualStrings(
            "{\"v\":1,\"type\":\"command_result\",\"data\":{\"command\":\"mode\",\"ok\":true,\"error_name\":null,\"message\":\"permission mode: default\"}}",
            lines[try expectLine(lines, "\"command_result\"")],
        );
        try std.testing.expectEqual(@as(usize, 0), countLines(lines, "\"type\":\"config_changed\""));
    }
    var after = try getState(a, web.port);
    defer after.deinit();
    try std.testing.expectEqualStrings("default", after.str("permission_mode"));
    try std.testing.expectEqual(requests_before, fx.mock.requestCount());

    try web.stop();
    stopped = true;
    try std.testing.expectEqual(core.types_mod.PermissionMode.default, fx.app.permMode());
}

// ── the daemon driver: SessionHost + app_driver, over HTTP and UDS ───────────

const SessionHost = cc.daemon_registry.SessionHost;

/// `metacodes serve`'s single-session wiring (daemon/serve.zig), in place.
const DaemonHost = struct {
    host: *SessionHost,
    wb: *cc.web_backend.WebBackend,
    binding: cc.web_session.SessionBinding,
    srv: *cc.web_server.WebServer,

    fn start(self: *DaemonHost, app: *App) !void {
        return self.startWithCommands(app, &.{});
    }

    fn startWithCommands(self: *DaemonHost, app: *App, commands: []const []const u8) !void {
        return self.startConfigured(app, commands, null);
    }

    fn startConfigured(self: *DaemonHost, app: *App, commands: []const []const u8, saved_default: ?bool) !void {
        const a = std.testing.allocator;
        const kernel = cc.kernel_runtime.started() orelse return error.RuntimeNotStarted;
        self.binding = .{ .product = app.sessionHost() };
        self.host = try SessionHost.create(a, app.session_id, @ptrCast(&self.binding), cc.daemon_app_driver.driverFn, null, null);
        const resources = try cc.web_abi_host.OwnedBackend.adopt(a, &self.host.journal, self.host, SessionHost.releaseAfterSession);
        resources.inbox = &self.host.inbox;
        self.wb = &resources.backend;
        self.wb.abort = &app.abort;
        self.wb.usage_totals = &app.usage;
        const session = if (saved_default) |saved|
            try openDefaultRunSession(app, saved, resources.callbacks())
        else
            try cc.web_session.openAbiSession(self.binding.product, a, kernel, resources);
        try self.binding.bindSession(a, session, resources, &self.host.generating);
        errdefer self.binding.deinit();
        self.srv = try self.binding.startServer(a, .{ .version = "0.0.0-test" });
        errdefer {
            self.host.journal.close();
            self.srv.stop();
        }
        // serve.zig's first journal line (seq 0).
        cc.web_session.journalSessionLifecycle(&self.host.journal, a, .{ .created = app.session_id.asSlice() });
        for (commands) |command| try self.host.inbox.pushCommand(command);
        // The driver starts last, so no failure above leaves it running over a freed wb.
        try self.host.start();
        self.host.abort_fn = cc.daemon_app_driver.abortFn;
    }

    /// serve.zig's shutdown order: transport first, then the driver, then wb.
    fn stop(self: *DaemonHost) void {
        self.host.journal.close();
        self.srv.stop();
        self.host.stopDriver();
        self.binding.abi.stop() catch |err| std.debug.panic("daemon background stop failed: {s}", .{@errorName(err)});
        self.binding.close() catch |err| std.debug.panic("daemon fixture destroy refused: {s}", .{@errorName(err)});
    }

    fn resolve(ctx: *anyopaque, id: []const u8) ?cc.web_server.Lease {
        const self: *DaemonHost = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, id, self.binding.product.id.asSlice())) return null;
        return .{
            .view = self.binding.view(),
            .ctx = ctx,
            .release_fn = &release,
        };
    }

    /// The one session outlives every transport here (`stop` stops them
    /// first), so a lease has nothing to give back (#254).
    fn release(_: *anyopaque) void {}

    /// The journal's lines since `from`, waiting (bounded) for `needle`.
    fn linesUntil(self: *DaemonHost, a: std.mem.Allocator, from: usize, needle: []const u8) ![][]u8 {
        const deadline = core.util_time.nowMs() + 10_000;
        while (core.util_time.nowMs() <= deadline) {
            // Returns at once while lines exist since `from`, so poll rather than spin.
            if (try self.host.journal.waitSince(a, from, 20)) |lines| {
                for (lines) |l| if (std.mem.indexOf(u8, l, needle) != null) return lines;
                freeLines(a, lines);
                core.util_time.sleepMs(10);
            }
        }
        return error.TestTimedOutWaitingForJournal;
    }
};

fn expectDaemonRestoredRun(planned: bool) !void {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{ RUN_ID_SSE, RUN_ID_SSE });
    defer fx.deinit();
    var live: ?DefaultRunHost = try DefaultRunHost.open(fx.app, false);
    defer if (live) |*host| host.close() catch unreachable;
    try setRunGoal(live.?.abi.session);
    try finishDefaultRun(&live.?, fx.app, .message, "first input");
    const before = try runGoal(live.?.abi.session, fx.arena.allocator());
    try std.testing.expectEqual(@as(u64, 10), before.tokens_used);
    try expectRunHistory(fx.app, 2);
    try std.testing.expectEqual(@as(usize, 1), fx.mock.requestCount());
    try live.?.close();
    live = null;
    var daemon: DaemonHost = undefined;
    try daemon.startConfigured(fx.app, if (planned) &.{"continue"} else &.{}, true);
    var stopped = false;
    defer if (!stopped) daemon.stop();
    if (!planned) {
        const response = try postMessage(a, daemon.srv.port, "{\"text\":\"continue\"}");
        defer a.free(response);
        try std.testing.expect(std.mem.indexOf(u8, response, "200 OK") != null);
    }
    const lines = try daemon.linesUntil(a, 0, "\"run_done\"");
    defer freeLines(a, lines);
    var open: ?u64 = null;
    var runs: u64 = 1;
    for (lines) |line| try checkWireLine(a, line, &open, &runs);
    try std.testing.expect(open == null);
    try std.testing.expectEqual(@as(u64, 2), runs);
    try std.testing.expectEqual(@as(usize, 1), countLines(lines, "\"type\":\"user_message\""));
    try std.testing.expectEqual(@as(usize, 1), countLines(lines, "\"type\":\"run_done\""));
    daemon.host.stopDriver();
    const after = try runGoal(daemon.binding.abi.session, fx.arena.allocator());
    try std.testing.expectEqualStrings(before.id, after.id);
    try std.testing.expectEqualStrings("final objective", after.objective);
    try std.testing.expectEqual(@as(u64, 20), after.tokens_used);
    try std.testing.expectEqual(sdk.protocol.GoalStatus.active, after.status);
    try std.testing.expect(after.token_budget == null);
    try std.testing.expectEqual(@as(u64, 2), daemon.binding.abi.session.last_run_id);
    try expectRunHistory(fx.app, 4);
    try std.testing.expectEqual(@as(usize, 2), fx.mock.requestCount());
    daemon.stop();
    stopped = true;
    fx.app.abort.reset();
    live = try DefaultRunHost.open(fx.app, true);
    try std.testing.expectEqual(@as(u64, 2), live.?.abi.session.last_run_id);
    const reopened = try runGoal(live.?.abi.session, fx.arena.allocator());
    try std.testing.expectEqualStrings(before.id, reopened.id);
    try std.testing.expectEqual(@as(u64, 20), reopened.tokens_used);
    try expectRunHistory(fx.app, 4);
    try std.testing.expectEqual(@as(usize, 2), fx.mock.requestCount());
}

test "L2 restored Run ids: daemon HTTP messages continue the saved Goal using the restored Run identity" {
    try expectDaemonRestoredRun(false);
}

test "L2 restored Run ids: daemon planned batches continue the saved Goal using the restored Run identity" {
    try expectDaemonRestoredRun(true);
}

test "L2 web over ABI: planned command inputs retain separate ordered text blocks" {
    const a = std.testing.allocator;
    const first = "first prompt: 中文\nkeep the next line";
    const second = "second prompt: \"quoted\"";
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();

    var daemon: DaemonHost = undefined;
    try daemon.startWithCommands(fx.app, &.{ first, second });
    defer daemon.stop();
    const lines = try daemon.linesUntil(a, 0, "\"run_done\"");
    defer freeLines(a, lines);
    try std.testing.expectEqual(@as(usize, 2), countLines(lines, "\"type\":\"user_message\""));
    try std.testing.expectEqual(@as(usize, 1), countLines(lines, "\"type\":\"run_done\""));
    try std.testing.expectEqual(@as(usize, 1), fx.mock.requestCount());

    const captured = fx.mock.requestAt(0) orelse return error.TestExpectedProviderRequest;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, captured.body(), .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    var first_position: ?usize = null;
    var second_position: ?usize = null;
    var block_position: usize = 0;
    for (messages) |message| {
        if (!std.mem.eql(u8, message.object.get("role").?.string, "user")) continue;
        for (message.object.get("content").?.array.items) |block| {
            defer block_position += 1;
            const text = block.object.get("text") orelse continue;
            if (std.mem.eql(u8, first, text.string)) first_position = block_position;
            if (std.mem.eql(u8, second, text.string)) second_position = block_position;
        }
    }
    try std.testing.expect(first_position != null);
    try std.testing.expect(second_position != null);
    try std.testing.expectEqual(first_position.? + 1, second_position.?);
}

fn freeLines(a: std.mem.Allocator, lines: [][]u8) void {
    for (lines) |l| a.free(l);
    a.free(lines);
}

test "L2 serve: the daemon driver applies message configuration the same way (HTTP)" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    try fx.saveLoginModel(START_MODEL);

    var daemon: DaemonHost = undefined;
    try daemon.start(fx.app);
    defer daemon.stop();

    try expectAppliedBeforeTurn(a, &fx, daemon.srv.port);
}

test "L2 serve: the daemon driver's run_done carries the model failure's detail too (#408)" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{ BUSINESS_ERROR_SSE, TEXT_SSE });
    defer fx.deinit();
    var daemon: DaemonHost = undefined;
    try daemon.start(fx.app);
    defer daemon.stop();
    try expectModelFailureOnRunDone(a, daemon.srv.port);
}

const UdsFixture = struct {
    server: *cc.daemon_uds.UdsServer,
    dir: [:0]const u8,

    fn start(fx: *AppFixture, daemon: *DaemonHost) !UdsFixture {
        const arena = fx.arena.allocator();
        const dir = try std.fmt.allocPrintSentinel(arena, "/tmp/mc-uds-{s}", .{&fx.tmp.sub_path}, 0);
        const path = try std.fs.path.join(arena, &.{ dir, "daemon.sock" });
        if (pfs.mkdir(dir.ptr, 0o700) != 0) return error.SocketDirectoryCreateFailed;
        errdefer {
            pnet.unlinkUnixPath(path);
            _ = pfs.rmdir(dir.ptr);
        }
        const server = try cc.daemon_uds.UdsServer.start(std.testing.allocator, path, .{
            .allocator = std.testing.allocator,
            .resolver = &DaemonHost.resolve,
            .resolver_ctx = @ptrCast(daemon),
        });
        return .{ .server = server, .dir = dir };
    }

    fn stop(self: UdsFixture) void {
        self.server.stop();
        std.debug.assert(pfs.rmdir(self.dir.ptr) == 0);
    }
};

test "L2 serve: the UDS message op carries the same fields, checks and order" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // UDS is POSIX-only
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    try fx.saveLoginModel(START_MODEL);

    var daemon: DaemonHost = undefined;
    try daemon.start(fx.app);
    defer daemon.stop();

    const uds = try UdsFixture.start(&fx, &daemon);
    defer uds.stop();

    const conn = try pnet.connectUnix(uds.server.path);
    defer pnet.closeSocket(conn);
    pnet.setRecvTimeoutMs(conn, 500);

    const sid = fx.app.session_id.asSlice();
    var line_buf: [512]u8 = undefined;

    // Refused before anything is queued.
    {
        const line = try std.fmt.bufPrint(&line_buf, "{{\"op\":\"message\",\"session\":\"{s}\",\"text\":\"bad\",\"permission_mode\":\"plan\"}}\n", .{sid});
        const reply = try udsRoundtrip(a, conn, line);
        defer a.free(reply);
        try std.testing.expect(std.mem.startsWith(u8, reply, "{\"ok\":false,\"error\":\"invalid permission_mode"));
        try std.testing.expectEqual(@as(usize, 0), daemon.host.inbox.len());
    }

    const from = daemon.host.journal.count();
    const requests_before = fx.mock.requestCount();
    {
        const line = try std.fmt.bufPrint(&line_buf, "{{\"op\":\"message\",\"session\":\"{s}\",\"text\":\"over uds\",\"model\":\"{s}\",\"permission_mode\":\"dontAsk\"}}\n", .{ sid, TURN_MODEL });
        const reply = try udsRoundtrip(a, conn, line);
        defer a.free(reply);
        try std.testing.expectEqualStrings("{\"ok\":true}", reply);
    }
    const lines = try daemon.linesUntil(a, from, "\"run_done\"");
    defer freeLines(a, lines);
    const user = try expectLine(lines, "{\"v\":1,\"type\":\"user_message\",\"data\":{\"run_id\":1,\"trace_id\":null,\"text\":\"over uds\",\"replaces\":null}}");
    try std.testing.expectEqual(user, 2 + try expectLine(lines, "{\"v\":1,\"type\":\"config_changed\",\"data\":{\"model\":\"" ++ TURN_MODEL ++ "\"}}"));
    try std.testing.expectEqual(user, 1 + try expectLine(lines, "{\"v\":1,\"type\":\"config_changed\",\"data\":{\"mode\":\"dont_ask\"}}"));
    try std.testing.expect(user < try expectLine(lines, "\"run_done\""));
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "\"bad\""));
    try std.testing.expectEqualStrings("\"" ++ TURN_MODEL ++ "\"", try requestModel(fx.mock, requests_before));
    try std.testing.expectEqual(core.types_mod.PermissionMode.dont_ask, fx.app.permMode());
    try fx.expectLoginModel(START_MODEL);
}

/// Send one NDJSON request line and read one reply line (without the newline).
/// A timed-out recv is retried for up to 10 s (see `roundtrip`).
fn udsRoundtrip(a: std.mem.Allocator, conn: pnet.Socket, line: []const u8) ![]u8 {
    const deadline = core.util_time.nowMs() + 10_000;
    var off: usize = 0;
    while (off < line.len) {
        const n = pnet.send(conn, line[off..]);
        if (n > 0) {
            off += @intCast(n);
        } else if (n == 0 or !pnet.recvRetriable() or core.util_time.nowMs() > deadline) {
            return error.WriteFailed;
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var chunk: [512]u8 = undefined;
    while (std.mem.indexOfScalar(u8, out.items, '\n') == null) {
        if (core.util_time.nowMs() > deadline) return error.TestUdsReplyMissing;
        const n = pnet.recv(conn, &chunk);
        if (n == 0) return error.TestUdsReplyMissing;
        if (n < 0) {
            if (!pnet.recvRetriable()) return error.TestUdsReplyMissing;
            continue;
        }
        try out.appendSlice(a, chunk[0..@intCast(n)]);
    }
    const nl = std.mem.indexOfScalar(u8, out.items, '\n').?;
    out.shrinkRetainingCapacity(nl);
    return out.toOwnedSlice(a);
}

const HOLD_MESSAGE = "{\"text\":\"hold the driver\",\"permission_mode\":\"bypassPermissions\"}";
const QUEUE_FULL = "{\"error\":\"queue full\",\"max_queued\":64}";
const UDS_QUEUE_FULL = "{\"ok\":false,\"error\":\"queue full\",\"max_queued\":64}";

fn expectQueued(a: std.mem.Allocator, port: u16, queued: i64) !void {
    var state = try getState(a, port);
    defer state.deinit();
    try std.testing.expectEqual(queued, state.int("queued"));
    try std.testing.expectEqual(@as(i64, 64), state.int("max_queued"));
}

fn expectQueueFull(response: []const u8) !void {
    if (!std.mem.startsWith(u8, response, "HTTP/1.1 429 Too Many Requests\r\n")) {
        std.debug.print("expected 429, got:\n{s}\n", .{response});
        return error.TestExpectedQueueFull;
    }
    try std.testing.expectEqualStrings(QUEUE_FULL, responseBody(response));
}

fn expectAccepted(a: std.mem.Allocator, port: u16, body: []const u8) !void {
    const ack = try postMessage(a, port, body);
    defer a.free(ack);
    if (std.mem.indexOf(u8, ack, "200 OK") == null) {
        std.debug.print("expected 200 for {s}, got:\n{s}\n", .{ body, ack });
        return error.TestExpectedAccepted;
    }
}

fn waitPendingRequestOtherThan(a: std.mem.Allocator, port: u16, previous: i64) !i64 {
    const deadline = core.util_time.nowMs() + 10_000;
    while (core.util_time.nowMs() <= deadline) {
        var state = try getState(a, port);
        defer state.deinit();
        const id = state.int("pending_request_id");
        if (id > 0 and id != previous) return id;
        core.util_time.sleepMs(20);
    }
    return error.TestTimedOutWaitingForRequest;
}

test "L2 web ABI events: idle task invalidation follows the completed Run without another model request" {
    const a = std.testing.allocator;
    const create = try taskToolSse(a, "TaskCreate", "{\"subject\":\"idle poll task\",\"description\":\"notification after completion\",\"activeForm\":\"working\"}");
    defer a.free(create);
    var fx: AppFixture = undefined;
    try fx.setup(&.{ create, TEXT_SSE });
    defer fx.deinit();
    var daemon: DaemonHost = undefined;
    try daemon.start(fx.app);
    defer daemon.stop();
    const accepted = try postMessage(a, daemon.srv.port, "{\"text\":\"create an idle poll task\"}");
    defer a.free(accepted);
    const idle_event = "{\"v\":1,\"type\":\"tasks_changed\",\"data\":";
    const lines = try daemon.linesUntil(a, 0, idle_event);
    defer freeLines(a, lines);
    try std.testing.expect(try expectLine(lines, "\"type\":\"run_done\"") < try expectLine(lines, idle_event));
    try std.testing.expectEqual(@as(usize, 1), countLines(lines, idle_event));
    try std.testing.expectEqual(@as(usize, 1), countLines(lines, "\"type\":\"user_message\""));
    try std.testing.expectEqual(@as(usize, 1), countLines(lines, "\"type\":\"run_done\""));
    try std.testing.expectEqual(@as(usize, 2), fx.mock.requestCount());
}

test "L2 web ABI events: unchanged and changed modes are each announced once before acknowledgement without a Run" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var daemon: DaemonHost = undefined;
    try daemon.start(fx.app);
    defer daemon.stop();
    try postCommand(a, daemon.srv.port, "/mode default");
    const lines = try daemon.linesUntil(a, 0, "permission mode \xe2\x86\x92 default");
    defer freeLines(a, lines);
    try std.testing.expectEqual(@as(usize, 1), countLines(lines, "\"type\":\"config_changed\""));
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "\"type\":\"user_message\""));
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "\"type\":\"run_done\""));
    try std.testing.expectEqual(@as(usize, 0), fx.mock.requestCount());
    try postCommand(a, daemon.srv.port, "/mode accept-edits");
    const cycled = try daemon.linesUntil(a, 0, "permission mode \xe2\x86\x92 accept_edits");
    defer freeLines(a, cycled);
    const changed = try expectLine(cycled, "{\"v\":1,\"type\":\"config_changed\",\"data\":{\"mode\":\"accept_edits\"}}");
    const acknowledged = try expectLine(cycled, "permission mode \xe2\x86\x92 accept_edits");
    try std.testing.expect(changed < acknowledged);
    try std.testing.expectEqual(@as(usize, 2), countLines(cycled, "\"type\":\"config_changed\""));
    try std.testing.expectEqual(@as(usize, 0), fx.mock.requestCount());
}

test "L2 web ABI commands: text shell text keeps its order without an extra input or provider request" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var daemon: DaemonHost = undefined;
    try daemon.startWithCommands(fx.app, &.{ "before-shell-unique", "!printf 'middle-%s-unique' shell", "after-shell-unique" });
    defer daemon.stop();
    const lines = try daemon.linesUntil(a, 0, "\"run_done\"");
    defer freeLines(a, lines);
    try std.testing.expectEqual(@as(usize, 1), fx.mock.requestCount());
    try std.testing.expectEqual(@as(usize, 2), countLines(lines, "\"type\":\"user_message\""));
    try std.testing.expectEqual(@as(usize, 1), countLines(lines, "\"type\":\"run_done\""));
    try std.testing.expectEqual(@as(u64, 4), daemon.binding.abi.session.message_count);
    const captured = fx.mock.requestAt(0) orelse return error.TestExpectedProviderRequest;
    const before = std.mem.indexOf(u8, captured.body(), "before-shell-unique") orelse return error.MissingFirstInput;
    const middle = std.mem.indexOf(u8, captured.body(), "middle-shell-unique") orelse return error.MissingShellOutput;
    const after = std.mem.indexOf(u8, captured.body(), "after-shell-unique") orelse return error.MissingLastInput;
    try std.testing.expect(before < middle and middle < after);
}

test "L2 web ABI commands: mixed edits keep the shell before a later replacement and remove it when rewinding earlier" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    for ([_]u8{ 1, 3 }) |position| {
        var fx: AppFixture = undefined;
        try fx.setup(&.{TEXT_SSE});
        defer fx.deinit();
        var command_buffer: [64]u8 = undefined;
        const edit = try std.fmt.bufPrint(&command_buffer, "/edit {d} replacement-unique", .{position});
        var daemon: DaemonHost = undefined;
        try daemon.startWithCommands(fx.app, &.{ "before-shell-unique", "!printf 'middle-%s-unique' shell", "before-edit-unique", edit, "after-edit-unique" });
        defer daemon.stop();
        const lines = try daemon.linesUntil(a, 0, "\"run_done\"");
        defer freeLines(a, lines);
        try std.testing.expectEqual(@as(usize, 1), fx.mock.requestCount());
        try std.testing.expectEqual(@as(usize, 1), countLines(lines, "\"type\":\"run_done\""));
        try std.testing.expectEqual(@as(u64, if (position == 1) 3 else 5), daemon.binding.abi.session.message_count);
        const captured = fx.mock.requestAt(0) orelse return error.TestExpectedProviderRequest;
        const body = captured.body();
        const replacement = std.mem.indexOf(u8, body, "replacement-unique") orelse return error.MissingReplacement;
        const after = std.mem.indexOf(u8, body, "after-edit-unique") orelse return error.MissingLastInput;
        try std.testing.expect(replacement < after);
        try std.testing.expect(std.mem.indexOf(u8, body, "before-edit-unique") == null);
        if (position == 1) {
            try std.testing.expect(std.mem.indexOf(u8, body, "before-shell-unique") == null);
            try std.testing.expect(std.mem.indexOf(u8, body, "middle-shell-unique") == null);
        } else {
            const before = std.mem.indexOf(u8, body, "before-shell-unique") orelse return error.MissingFirstInput;
            const shell = std.mem.indexOf(u8, body, "middle-shell-unique") orelse return error.MissingShellOutput;
            try std.testing.expect(before < shell and shell < replacement);
        }
    }
}

test "L2 web ABI commands: pending command ends a background wait normally and leaves the later message for its turn" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{ BACKGROUND_SHELL_SSE, TEXT_SSE, TEXT_SSE });
    defer fx.deinit();
    var svc = cc.session_service.SessionService.init(fx.app.sessionCommands());
    try std.testing.expect(svc.setPermModeNamed("bypassPermissions").ok);
    fx.mock.gateResponseAt(1);
    var daemon: DaemonHost = undefined;
    try daemon.start(fx.app);
    defer daemon.stop();
    defer fx.mock.releaseGatedResponse();
    const accepted = try postMessage(a, daemon.srv.port, "{\"text\":\"start background work\"}");
    defer a.free(accepted);
    try fx.mock.waitUntilResponseGated();
    try std.testing.expectEqual(@as(usize, 2), fx.mock.requestCount());
    try postCommand(a, daemon.srv.port, "/mode acceptEdits");
    const queued = try postMessage(a, daemon.srv.port, "{\"text\":\"message-after-wait-unique\"}");
    defer a.free(queued);
    fx.mock.releaseGatedResponse();
    const lines = try daemon.linesUntil(a, 0, "message-after-wait-unique");
    defer freeLines(a, lines);
    const finished = try expectLine(lines, "{\"v\":1,\"type\":\"run_done\",\"data\":{\"run_id\":1,\"trace_id\":null,\"stop_reason\":\"end_turn\",\"error_name\":null,\"model_error\":null}}");
    const mode = try expectLine(lines, "{\"v\":1,\"type\":\"config_changed\",\"data\":{\"mode\":\"accept_edits\"}}");
    const message = try expectLine(lines, "{\"v\":1,\"type\":\"user_message\",\"data\":{\"run_id\":2,\"trace_id\":null,\"text\":\"message-after-wait-unique\",\"replaces\":null}}");
    try std.testing.expect(finished < mode and mode < message);
    try std.testing.expectEqual(@as(usize, 0), countLines(lines, "\"type\":\"input_adopted\""));
    const deadline = core.util_time.nowMs() + 5000;
    while (fx.mock.requestCount() < 3 and core.util_time.nowMs() < deadline) core.util_time.sleepMs(10);
    try std.testing.expectEqual(@as(usize, 3), fx.mock.requestCount());
    const captured = fx.mock.requestAt(2) orelse return error.TestExpectedProviderRequest;
    try std.testing.expect(std.mem.indexOf(u8, captured.body(), "message-after-wait-unique") != null);
}

test "L2 web ABI commands: prompts and macros keep their original blocks in one request" {
    const a = std.testing.allocator;
    const expected = [_][]const u8{
        "edited before the macros",
        cc.session_service.COMMIT_PROMPT,
        cc.session_service.REVIEW_PROMPT,
        cc.session_service.INIT_PROMPT,
        "after the macros",
    };
    var fx: AppFixture = undefined;
    try fx.setup(&.{TEXT_SSE});
    defer fx.deinit();
    var daemon: DaemonHost = undefined;
    try daemon.startWithCommands(fx.app, &.{ "discard this queued prompt", "/edit 1 edited before the macros", "/commit", "/review", "/init", expected[4] });
    defer daemon.stop();
    const lines = try daemon.linesUntil(a, 0, "\"run_done\"");
    defer freeLines(a, lines);
    try std.testing.expectEqual(@as(usize, 3), countLines(lines, "\"type\":\"user_message\""));
    try std.testing.expectEqual(@as(usize, 1), countLines(lines, "\"type\":\"run_done\""));
    try std.testing.expectEqual(@as(usize, 1), fx.mock.requestCount());
    const captured = fx.mock.requestAt(0) orelse return error.TestExpectedProviderRequest;
    try std.testing.expect(std.mem.indexOf(u8, captured.body(), "discard this queued prompt") == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, captured.body(), .{});
    defer parsed.deinit();
    var found: usize = 0;
    for (parsed.value.object.get("messages").?.array.items) |message| {
        if (!std.mem.eql(u8, message.object.get("role").?.string, "user")) continue;
        for (message.object.get("content").?.array.items) |block| {
            const text = block.object.get("text") orelse continue;
            if (found < expected.len and std.mem.eql(u8, expected[found], text.string)) found += 1;
        }
    }
    try std.testing.expectEqual(expected.len, found);
}

const UdsMessages = struct {
    conn: pnet.Socket,
    session: []const u8,

    fn send(self: UdsMessages, a: std.mem.Allocator, text: []const u8) ![]u8 {
        var line_buf: [256]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buf, "{{\"op\":\"message\",\"session\":\"{s}\",\"text\":\"{s}\"}}\n", .{ self.session, text });
        return udsRoundtrip(a, self.conn, line);
    }

    fn expectReply(self: UdsMessages, a: std.mem.Allocator, text: []const u8, want: []const u8) !void {
        const reply = try self.send(a, text);
        defer a.free(reply);
        try std.testing.expectEqualStrings(want, reply);
    }
};

fn expectQueueBound(a: std.mem.Allocator, fx: *AppFixture, port: u16, uds: ?UdsMessages) !void {
    try expectQueued(a, port, 0);
    try expectAccepted(a, port, HOLD_MESSAGE);
    const held_request = try waitPendingRequestOtherThan(a, port, 0);
    try expectQueued(a, port, 0);
    const requests_while_held = fx.mock.requestCount();

    var body_buf: [64]u8 = undefined;
    for (1..62) |n| try expectAccepted(a, port, try std.fmt.bufPrint(&body_buf, "{{\"text\":\"queued {d}\"}}", .{n}));
    if (uds) |messages| {
        try messages.expectReply(a, "queued 62", "{\"ok\":true}");
    } else {
        try expectAccepted(a, port, "{\"text\":\"queued 62\"}");
    }
    for (0..2) |_| {
        const queued_command = try request(a, port, "POST", "/command", "{\"cmd\":\"/mode bypassPermissions\"}", null);
        defer a.free(queued_command);
        try std.testing.expectEqualStrings("{\"ok\":true,\"message\":\"queued\"}", responseBody(queued_command));
    }
    try expectQueued(a, port, 64);

    const refused = try postMessage(a, port, "{\"text\":\"one too many\"}");
    defer a.free(refused);
    try expectQueueFull(refused);
    const refused_command = try request(a, port, "POST", "/command", "{\"cmd\":\"/mode default\"}", null);
    defer a.free(refused_command);
    try expectQueueFull(refused_command);
    if (uds) |messages| try messages.expectReply(a, "one too many", UDS_QUEUE_FULL);
    try expectQueued(a, port, 64);

    var answer_buf: [64]u8 = undefined;
    const answer = try std.fmt.bufPrint(&answer_buf, "{{\"id\":{d},\"answers\":[\"Red\"]}}", .{held_request});
    const answered = try request(a, port, "POST", "/respond", answer, null);
    defer a.free(answered);
    try std.testing.expect(std.mem.indexOf(u8, answered, "200 OK") != null);
    _ = try waitPendingRequestOtherThan(a, port, held_request);
    try expectQueued(a, port, 61);

    if (uds) |messages| try messages.expectReply(a, "taken once the driver ran", "{\"ok\":true}");
    const freed_over_http: usize = if (uds == null) 3 else 2;
    for (0..freed_over_http) |n| try expectAccepted(a, port, try std.fmt.bufPrint(&body_buf, "{{\"text\":\"taken {d}\"}}", .{n}));
    try expectQueued(a, port, 64);
    const refused_again = try postMessage(a, port, "{\"text\":\"one too many again\"}");
    defer a.free(refused_again);
    try expectQueueFull(refused_again);
    if (uds) |messages| try messages.expectReply(a, "one too many again", UDS_QUEUE_FULL);
    try expectQueued(a, port, 64);

    try std.testing.expectEqual(requests_while_held + 2, fx.mock.requestCount());
}

test "L2 web #447: 64 messages and commands queue behind a held Run; the next is 429 until the driver takes one; /state reports queued and max_queued" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{ ASK_SSE, TEXT_SSE, ASK_SSE });
    defer fx.deinit();

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    var stopped = false;
    defer if (!stopped) web.stop() catch {};

    try expectQueueBound(a, &fx, web.port, null);

    try web.stop();
    stopped = true;
}

test "L2 serve #447: HTTP and the UDS message op fill one bound; the next is 429 or queue full until the driver takes one" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup(&.{ ASK_SSE, TEXT_SSE, ASK_SSE });
    defer fx.deinit();

    var daemon: DaemonHost = undefined;
    try daemon.start(fx.app);
    defer daemon.stop();

    if (builtin.os.tag == .windows) return expectQueueBound(a, &fx, daemon.srv.port, null);
    const uds = try UdsFixture.start(&fx, &daemon);
    defer uds.stop();
    const conn = try pnet.connectUnix(uds.server.path);
    defer pnet.closeSocket(conn);
    pnet.setRecvTimeoutMs(conn, 500);

    try expectQueueBound(a, &fx, daemon.srv.port, .{ .conn = conn, .session = fx.app.session_id.asSlice() });
}

test "#447 the daemon's queue bound is SessionHost's max_queued" {
    const host_options: core.session_host.Options = .{};
    try std.testing.expectEqual(host_options.max_queued, cc.web_submission.default_max_queued);
}

// ── every journal line is wire v1; a Run's lines carry its run_id (#444) ─────

/// How a journal line's `type` stands in the wire grammar.
const LineClass = enum { core, host, other };

test "the shared web and daemon ABI host keeps teamwork progress out of the v1 journal" {
    const a = std.testing.allocator;
    const resources = try cc.web_abi_host.OwnedBackend.create(a);
    const owned = resources.callbacks();
    const host = owned.callbacks;
    defer owned.release(host.ctx);

    const json =
        \\{"teamwork_event":{"change":{"kind":"seat","seat":"interviewer-1","from":null,"to":"working"},"snapshot":{"run_id":"run-7","goal":"Add feature.txt","phase":"interviewing","done":0,"total":1,"seats":[{"id":"interviewer-1","role":"interviewer","harness":"metacodes","status":"working"}],"budget":{"cap_usd":5,"spent_usd":0},"audit":{"used":0,"max":2,"last":null},"candidates":[]}}}
    ;
    const decoded = try sdk.protocol.decodeCoreEvent(a, json);
    defer decoded.deinit();
    try std.testing.expect(decoded.value == .known);
    try std.testing.expect(decoded.value.known == .teamwork_event);
    host.on_event(host.ctx, 0, &decoded.value.known, json);
    const snapshot: sdk.protocol.CoreEvent = .{ .teamwork_snapshot = decoded.value.known.teamwork_event.snapshot };
    const snapshot_json = try std.json.Stringify.valueAlloc(a, snapshot, .{});
    defer a.free(snapshot_json);
    host.on_event(host.ctx, 0, &snapshot, snapshot_json);
    try std.testing.expectEqual(@as(usize, 0), resources.backend.journal.count());
    host.on_event(host.ctx, 1, &.{ .text_chunk = "hello" }, "{\"text_chunk\":\"hello\"}");
    try std.testing.expectEqual(@as(usize, 1), resources.backend.journal.count());
}

fn classOf(type_name: []const u8) LineClass {
    inline for (std.meta.fields(core.ui_event.CoreEvent)) |field| {
        if (std.mem.eql(u8, field.name, type_name)) return .core;
    }
    inline for (std.meta.fields(core.wire.HostEvent)) |field| {
        if (std.mem.eql(u8, field.name, type_name)) return .host;
    }
    return .other;
}

/// A web/serve journal, in order, against wire v1: each line is one JSON
/// object with `v` 1 and a `type` of the grammar (`wire.isLineType`). A Run's
/// lines - its `user_message`, the kernel events journaled while it runs, its
/// `run_done` - carry its `run_id`, numbered 1, 2, … in order; no other line
/// carries one and no other host line falls inside a Run. These hosts take no
/// trace ID, so no line has one. Returns how many Runs the journal holds.
fn checkWireJournal(a: std.mem.Allocator, lines: []const []const u8, bad_line: *usize) !u64 {
    var open: ?u64 = null;
    var runs: u64 = 0;
    for (lines, 0..) |line, index| {
        bad_line.* = index;
        try checkWireLine(a, line, &open, &runs);
    }
    bad_line.* = lines.len;
    if (open != null) return error.TestRunNeverEnded;
    return runs;
}

/// `checkWireJournal`, naming the line that breaks it.
fn expectWireJournal(a: std.mem.Allocator, lines: []const []const u8) !u64 {
    var bad_line: usize = 0;
    return checkWireJournal(a, lines, &bad_line) catch |err| {
        if (bad_line < lines.len) {
            std.debug.print("journal line {d} is not wire v1 ({s}): {s}\n", .{ bad_line, @errorName(err), lines[bad_line] });
        } else std.debug.print("journal ends inside a Run ({s})\n", .{@errorName(err)});
        return err;
    };
}

fn checkWireLine(a: std.mem.Allocator, line: []const u8, open: *?u64, runs: *u64) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch return error.TestLineNotJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.TestLineNotObject;
    const object = parsed.value.object;
    const version = object.get("v") orelse return error.TestUnversionedLine;
    if (version != .integer or version.integer != core.wire.SCHEMA_VERSION) return error.TestWrongVersion;
    const type_value = object.get("type") orelse return error.TestLineWithoutType;
    if (type_value != .string or !core.wire.isLineType(type_value.string)) return error.TestUnknownLineType;
    const type_name = type_value.string;
    if (object.get("trace_id") != null) return error.TestTraceIdWithoutOne;
    switch (classOf(type_name)) {
        .core => if (object.get("run_id")) |value| {
            try enterRun(open, runs, try runIdOf(value));
        } else if (open.* != null) return error.TestRunEventWithoutRunId,
        .host => {
            const data = object.get("data") orelse return error.TestHostLineWithoutData;
            if (data != .object) return error.TestHostLineWithoutData;
            const run_line = std.mem.eql(u8, type_name, "user_message") or std.mem.eql(u8, type_name, "run_done");
            if (!run_line) {
                if (open.* != null) return error.TestHostLineInsideRun;
                return;
            }
            const trace = data.object.get("trace_id") orelse return error.TestHostLineWithoutTraceId;
            if (trace != .null) return error.TestTraceIdWithoutOne;
            try enterRun(open, runs, try runIdOf(data.object.get("run_id") orelse return error.TestHostLineWithoutRunId));
            if (std.mem.eql(u8, type_name, "run_done")) open.* = null;
        },
        // UI request and capability lines belong to no Run.
        .other => if (object.get("run_id") != null) return error.TestRunIdOnRequestLine,
    }
}

/// A line of Run `run_id`: the Run in progress, or the next one, which it
/// opens (a Run a macro started has no `user_message`).
fn enterRun(open: *?u64, runs: *u64, run_id: u64) !void {
    if (open.*) |current| {
        if (run_id != current) return error.TestLineOfAnotherRun;
        return;
    }
    if (run_id != runs.* + 1) return error.TestRunIdOutOfOrder;
    runs.* = run_id;
    open.* = run_id;
}

fn runIdOf(value: std.json.Value) !u64 {
    if (value != .integer or value.integer < 1) return error.TestBadRunId;
    return @intCast(value.integer);
}

test "#444 the journal check refuses an unversioned line, an unknown type and a Run line without its run_id" {
    const a = std.testing.allocator;
    var bad: usize = 0;
    const user1 = "{\"v\":1,\"type\":\"user_message\",\"data\":{\"run_id\":1,\"trace_id\":null,\"text\":\"hi\",\"replaces\":null}}";
    const done1 = "{\"v\":1,\"type\":\"run_done\",\"data\":{\"run_id\":1,\"trace_id\":null,\"stop_reason\":\"end_turn\",\"error_name\":null,\"model_error\":null}}";
    // What the web/serve host wrote before #444.
    try std.testing.expectError(error.TestUnversionedLine, checkWireJournal(a, &.{"{\"user_message\":\"hi\"}"}, &bad));
    try std.testing.expectError(error.TestUnversionedLine, checkWireJournal(a, &.{"{\"session_lifecycle\":{\"created\":\"x\"}}"}, &bad));
    try std.testing.expectError(error.TestUnknownLineType, checkWireJournal(a, &.{"{\"v\":1,\"type\":\"keepalive\"}"}, &bad));
    try std.testing.expectError(error.TestRunEventWithoutRunId, checkWireJournal(a, &.{ user1, "{\"v\":1,\"type\":\"text_chunk\",\"data\":\"x\"}", done1 }, &bad));
    try std.testing.expectError(error.TestHostLineInsideRun, checkWireJournal(a, &.{ user1, "{\"v\":1,\"type\":\"command_result\",\"data\":{\"command\":\"mode\",\"ok\":true,\"error_name\":null,\"message\":null}}", done1 }, &bad));
    try std.testing.expectError(error.TestRunNeverEnded, checkWireJournal(a, &.{user1}, &bad));
    try std.testing.expectError(error.TestRunIdOutOfOrder, checkWireJournal(a, &.{"{\"v\":1,\"type\":\"text_chunk\",\"run_id\":2,\"data\":\"x\"}"}, &bad));
    try std.testing.expectEqual(@as(u64, 1), try checkWireJournal(a, &.{ "{\"v\":1,\"type\":\"stream_done\",\"data\":null}", user1, "{\"v\":1,\"type\":\"text_chunk\",\"run_id\":1,\"data\":\"x\"}", done1 }, &bad));
}

/// A provider turn that calls Write on `path`; in `default` mode its
/// permission prompt goes to the frontend (caller frees).
fn writeToolSse(a: std.mem.Allocator, path: []const u8) ![]u8 {
    const input = try std.json.Stringify.valueAlloc(a, .{ .file_path = path, .content = "wire" }, .{});
    defer a.free(input);
    const partial = try std.json.Stringify.valueAlloc(a, input, .{});
    defer a.free(partial);
    return std.fmt.allocPrint(a, "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_w\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_w\",\"name\":\"Write\",\"input\":{{}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
        "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
        "data: {{\"type\":\"message_stop\"}}\n\n", .{partial});
}

/// Where the granted Write lands: a fresh file under the system temporary
/// directory, outside the repository (forward slashes, so it sits in JSON as
/// is). Caller frees.
fn wireWritePath(a: std.mem.Allocator) ![:0]u8 {
    var nonce: [6]u8 = undefined;
    if (!@import("platform").rng.randomBytes(&nonce)) return error.TestNoRandomness;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/mc-wire-{s}.txt", .{ std.mem.trimEnd(u8, ppaths.tempDir(), "/\\"), &std.fmt.bytesToHex(nonce, .lower) }, 0);
    for (path) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return path;
}

/// The SSE stream from seq 0 of the journal `epoch` names, read until `until`.
fn eventsFromStart(a: std.mem.Allocator, port: u16, epoch: []const u8, until: []const u8) ![]u8 {
    var path_buf: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/events?since=0&epoch={s}", .{epoch});
    return request(a, port, "GET", path, "", until);
}

/// The id of the newest `ui_request` of `kind` in an SSE body.
fn requestIdIn(sse: []const u8, kind: []const u8) !u64 {
    const key = "\"type\":\"ui_request\",\"id\":";
    var id: ?u64 = null;
    var rest = sse;
    while (std.mem.indexOf(u8, rest, key)) |at| {
        rest = rest[at + key.len ..];
        const comma = std.mem.indexOfScalar(u8, rest, ',') orelse break;
        const after = rest[comma..];
        var kind_buf: [48]u8 = undefined;
        if (std.mem.startsWith(u8, after, try std.fmt.bufPrint(&kind_buf, ",\"kind\":\"{s}\"", .{kind})))
            id = try std.fmt.parseInt(u64, rest[0..comma], 10);
    }
    return id orelse error.TestExpectedUiRequest;
}

/// The scenario's last line. Read to its end: the SSE read stops at the first
/// match, and every line it returns must be whole.
const RUN2_DONE = "{\"v\":1,\"type\":\"run_done\",\"data\":{\"run_id\":2,\"trace_id\":null,\"stop_reason\":\"end_turn\",\"error_name\":null,\"model_error\":null}}";

/// One session's journal over the HTTP surface, shared by both drivers:
///   Run 1: a message whose Write asks permission; the test, as the browser,
///          answers it `allow_once`, the file is written, the turn ends;
///   between Runs: `/mode dont-ask` (its command_result and config_changed),
///          then a message whose model is refused (message_rejected, no Run);
///   Run 2: a prompt through `/command` (its command_result, then its
///          user_message).
/// Returns the data lines of the whole journal, read over SSE from seq 0
/// (caller frees `sse` and the slice).
fn driveWireScenario(a: std.mem.Allocator, port: u16, write_path: [:0]const u8, sse_out: *[]u8) ![]const []const u8 {
    var start = try getState(a, port);
    defer start.deinit();

    const ack = try postMessage(a, port, "{\"text\":\"write the file\"}");
    defer a.free(ack);
    try std.testing.expect(std.mem.indexOf(u8, ack, "200 OK") != null);
    const asked = try eventsFrom(a, port, &start, "\"kind\":\"permission\"");
    defer a.free(asked);
    const id = try requestIdIn(asked, "permission");
    var answer_buf: [64]u8 = undefined;
    const answer = try std.fmt.bufPrint(&answer_buf, "{{\"id\":{d},\"choice\":\"allow_once\"}}", .{id});
    const granted = try request(a, port, "POST", "/respond", answer, null);
    defer a.free(granted);
    try std.testing.expect(std.mem.indexOf(u8, granted, "200 OK") != null);
    const first = try eventsFrom(a, port, &start, "\"type\":\"run_done\"");
    defer a.free(first);
    try std.testing.expect(pfs.exists(write_path.ptr)); // the answer reached the tool

    var idle = try getState(a, port);
    defer idle.deinit();
    try postCommand(a, port, "/mode dont-ask");
    const moded = try eventsFrom(a, port, &idle, "permission mode \xe2\x86\x92 dont_ask");
    defer a.free(moded);
    const refused = try postMessage(a, port, "{\"text\":\"refused\",\"model\":\"" ++ FOREIGN_MODEL ++ "\"}");
    defer a.free(refused);
    const rejected = try eventsFrom(a, port, &idle, "\"type\":\"message_rejected\"");
    defer a.free(rejected);
    try postCommand(a, port, "say hi");

    const sse = try eventsFromStart(a, port, start.str("epoch"), RUN2_DONE ++ "\n");
    errdefer a.free(sse);
    sse_out.* = sse;
    return dataLines(a, sse);
}

/// What the scenario journals, beyond the grammar: the lines that make it a
/// Run with a permission prompt, in their places.
fn expectWireScenario(a: std.mem.Allocator, lines: []const []const u8, session_id: []const u8) !void {
    try std.testing.expectEqual(@as(u64, 2), try expectWireJournal(a, lines));

    var created_buf: [128]u8 = undefined;
    const created = try std.fmt.bufPrint(&created_buf, "{{\"v\":1,\"type\":\"session_lifecycle\",\"data\":{{\"created\":\"{s}\"}}}}", .{session_id});
    try std.testing.expectEqualStrings(created, lines[0]);

    const user1 = try expectLine(lines, "{\"v\":1,\"type\":\"user_message\",\"data\":{\"run_id\":1,\"trace_id\":null,\"text\":\"write the file\",\"replaces\":null}}");
    const prompt = try expectLine(lines, "\"type\":\"ui_request\",\"id\":");
    try std.testing.expect(std.mem.indexOf(u8, lines[prompt], "\"kind\":\"permission\",\"request\":{\"tool\":\"Write\"") != null);
    const closed = try expectLine(lines, "\"type\":\"ui_request_closed\"");
    try std.testing.expect(std.mem.endsWith(u8, lines[closed], "\"outcome\":\"answered\"}"));
    const tool = try expectLine(lines, "{\"v\":1,\"type\":\"tool_result\",\"run_id\":1,\"data\":{\"id\":\"tu_w\",\"name\":\"Write\"");
    const done1 = try expectLine(lines, "{\"v\":1,\"type\":\"run_done\",\"data\":{\"run_id\":1,\"trace_id\":null,\"stop_reason\":\"end_turn\",\"error_name\":null,\"model_error\":null}}");
    try std.testing.expect(user1 < prompt and prompt < closed and closed < tool and tool < done1);

    const mode = try expectLine(lines, "{\"v\":1,\"type\":\"command_result\",\"data\":{\"command\":\"mode\",\"ok\":true,\"error_name\":null,\"message\":\"permission mode \xe2\x86\x92 dont_ask\"}}");
    const mode_changed = try expectLine(lines, "{\"v\":1,\"type\":\"config_changed\",\"data\":{\"mode\":\"dont_ask\"}}");
    const rejected = try expectLine(lines, "{\"v\":1,\"type\":\"message_rejected\",\"data\":{\"message\":\"model not available for current provider\",\"text\":\"refused\",\"model\":\"" ++ FOREIGN_MODEL ++ "\",\"permission_mode\":null}}");
    const queued = try expectLine(lines, "{\"v\":1,\"type\":\"command_result\",\"data\":{\"command\":\"prompt\",\"ok\":true,\"error_name\":null,\"message\":\"queued for run\"}}");
    const user2 = try expectLine(lines, "{\"v\":1,\"type\":\"user_message\",\"data\":{\"run_id\":2,\"trace_id\":null,\"text\":\"say hi\",\"replaces\":null}}");
    const text2 = try expectLine(lines, "{\"v\":1,\"type\":\"text_chunk\",\"run_id\":2,\"data\":");
    try std.testing.expect(done1 < mode_changed and mode_changed < mode and mode < rejected and rejected < queued);
    try std.testing.expect(queued < user2 and user2 < text2 and text2 < try expectLine(lines, RUN2_DONE));
}

test "L2 web: every journal line is wire v1 and a Run's lines carry its run_id, through a permission prompt (#444)" {
    const a = std.testing.allocator;
    const write_path = try wireWritePath(a);
    defer a.free(write_path);
    defer pfs.unlinkPath(write_path.ptr) catch {};
    const write_sse = try writeToolSse(a, write_path);
    defer a.free(write_sse);
    var fx: AppFixture = undefined;
    try fx.setup(&.{ write_sse, TEXT_SSE });
    defer fx.deinit();

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    var stopped = false;
    defer if (!stopped) web.stop() catch {};

    var opened = try getState(a, web.port);
    defer opened.deinit();
    const web_session_id = opened.str("session_id");
    var sse: []u8 = &.{};
    const lines = try driveWireScenario(a, web.port, write_path, &sse);
    defer a.free(sse);
    defer a.free(lines);
    try expectWireScenario(a, lines, web_session_id);

    try web.stop();
    stopped = true;
}

/// Every NDJSON line a UDS attachment from seq 0 streams, until it has
/// carried `want` journal lines. The transport's own keepalive frame is not
/// a journal line (doc/WIRE_PROTOCOL.md §1.3) and is left out.
fn udsAttachLines(a: std.mem.Allocator, sock_path: []const u8, sid: []const u8, want: usize) ![][]u8 {
    const conn = try pnet.connectUnix(sock_path);
    defer pnet.closeSocket(conn);
    pnet.setRecvTimeoutMs(conn, 500);
    var line_buf: [128]u8 = undefined;
    const attach = try std.fmt.bufPrint(&line_buf, "{{\"op\":\"attach\",\"session\":\"{s}\",\"since\":0}}\n", .{sid});
    var off: usize = 0;
    while (off < attach.len) {
        const n = pnet.send(conn, attach[off..]);
        if (n <= 0) return error.WriteFailed;
        off += @intCast(n);
    }
    var lines: std.ArrayList([]u8) = .empty;
    errdefer {
        for (lines.items) |l| a.free(l);
        lines.deinit(a);
    }
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(a);
    var chunk: [4096]u8 = undefined;
    const deadline = core.util_time.nowMs() + 10_000;
    while (lines.items.len < want) {
        if (core.util_time.nowMs() > deadline) return error.TestUdsAttachShort;
        const n = pnet.recv(conn, &chunk);
        if (n == 0) return error.TestUdsAttachShort;
        if (n < 0) {
            if (!pnet.recvRetriable()) return error.TestUdsAttachShort;
            continue;
        }
        try pending.appendSlice(a, chunk[0..@intCast(n)]);
        while (std.mem.indexOfScalar(u8, pending.items, '\n')) |nl| {
            const line = pending.items[0..nl];
            if (!std.mem.eql(u8, line, "{\"type\":\"keepalive\"}")) try lines.append(a, try a.dupe(u8, line));
            const rest = pending.items.len - nl - 1;
            std.mem.copyForwards(u8, pending.items[0..rest], pending.items[nl + 1 ..]);
            pending.shrinkRetainingCapacity(rest);
        }
    }
    return lines.toOwnedSlice(a);
}

test "L2 serve: the daemon driver journals the same wire v1 lines; SSE and UDS attach carry exactly them (#444)" {
    const a = std.testing.allocator;
    const write_path = try wireWritePath(a);
    defer a.free(write_path);
    defer pfs.unlinkPath(write_path.ptr) catch {};
    const write_sse = try writeToolSse(a, write_path);
    defer a.free(write_sse);
    var fx: AppFixture = undefined;
    try fx.setup(&.{ write_sse, TEXT_SSE });
    defer fx.deinit();

    var daemon: DaemonHost = undefined;
    try daemon.start(fx.app);
    defer daemon.stop();

    var sse: []u8 = &.{};
    const lines = try driveWireScenario(a, daemon.srv.port, write_path, &sse);
    defer a.free(sse);
    defer a.free(lines);
    try expectWireScenario(a, lines, fx.app.session_id.asSlice());

    // The journal itself, which SSE replayed line for line.
    const journal = (try daemon.host.journal.waitSince(a, 0, 0)) orelse return error.TestEmptyJournal;
    defer freeLines(a, journal);
    try std.testing.expect(journal.len >= lines.len);
    for (lines, journal[0..lines.len]) |streamed, journaled| try std.testing.expectEqualStrings(journaled, streamed);
    _ = try expectWireJournal(a, journal);

    if (builtin.os.tag == .windows) return; // UDS is POSIX-only
    const uds = try UdsFixture.start(&fx, &daemon);
    defer {
        // As serve shuts down: the journal's close ends the attachment, whose
        // thread waits on the journal, before the socket stops (`stop` closes
        // it again, which is harmless).
        daemon.host.journal.close();
        uds.stop();
    }
    const attached = try udsAttachLines(a, uds.server.path, fx.app.session_id.asSlice(), journal.len);
    defer freeLines(a, attached);
    try std.testing.expect(attached.len >= journal.len);
    for (journal, attached[0..journal.len]) |journaled, line| try std.testing.expectEqualStrings(journaled, line);
}

test "L2 web --agent-teams: a Task with a name starts the teammate, and its answer is the lead's next turn" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setupTeams(&.{
        toolTurn("tu_team", "TeamCreate", "{\\\"name\\\":\\\"crew\\\",\\\"description\\\":\\\"x\\\"}"),
        toolTurn("tu_task", "Task", "{\\\"name\\\":\\\"worker\\\",\\\"description\\\":\\\"solve\\\",\\\"prompt\\\":\\\"find the answer\\\"}"),
        textTurn("delegated to worker"),
        textTurn("the answer is 42"),
        textTurn("thanks worker"),
    });
    defer fx.deinit();

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    var stopped = false;
    defer if (!stopped) web.stop() catch {};

    const ack = try postMessage(a, web.port, "{\"text\":\"form a team and delegate\",\"model\":\"" ++ TURN_MODEL ++ "\"}");
    defer a.free(ack);
    try std.testing.expect(std.mem.indexOf(u8, ack, "200 OK") != null);

    const deadline = core.util_time.nowMs() + 20_000;
    while (fx.mock.requestCount() < 5) {
        if (core.util_time.nowMs() >= deadline) {
            std.debug.print("provider requests: {d}\n", .{fx.mock.requestCount()});
            return error.TestTeammateNeverAnswered;
        }
        core.util_time.sleepMs(20);
    }
    try std.testing.expectEqualStrings("\"" ++ TURN_MODEL ++ "\"", try requestModel(fx.mock, 3));
    const member = (fx.mock.requestAt(3) orelse return error.TestExpectedProviderRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, member, "find the answer") != null);
    const lead = (fx.mock.requestAt(4) orelse return error.TestExpectedProviderRequest).body();
    try std.testing.expect(std.mem.indexOf(u8, lead, "teammate_id=\\\"worker\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lead, "the answer is 42") != null);

    try web.stop();
    stopped = true;
    try std.testing.expectEqual(@as(usize, 5), fx.mock.requestCount());
}

const WEB_METASK_MODELS =
    \\{"object":"list","data":[
    \\ {"id":"hy4-flash","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},
    \\   "reasoning":{"supported":true,"translated":true,"efforts":["low","high","max"],"default_effort":"high","disable":{"supported":true}}}},
    \\ {"id":"glm-5.3-flash","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},
    \\   "reasoning":{"supported":true,"translated":true,"efforts":["low","high","max"],"default_effort":"max","disable":{"supported":false}}}},
    \\ {"id":"mimo-v2.6-flash","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},
    \\   "reasoning":{"supported":true,"translated":true,"efforts":[],"default_effort":"medium","disable":{"supported":false}}}},
    \\ {"id":"minimax-untranslated","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},
    \\   "reasoning":{"supported":true,"translated":false,"efforts":["low","high"],"default_effort":"high","disable":{"supported":true}}}}
    \\]}
;

const WEB_METASK_MODELS_V3 =
    \\{"object":"list","data":[
    \\ {"id":"hy4-flash","max_input_tokens":200000,"max_tokens":32000,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},
    \\   "reasoning":{"supported":true,"translated":false,"efforts":["low","high","max"],"default_effort":"high","disable":{"supported":true}}}}
    \\]}
;

const WEB_OPENAI_SSE =
    "data: {\"id\":\"cmpl_web_1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"done\"},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

fn setupMetaskWebFixture(
    fx: *AppFixture,
    responses: []const []const u8,
    model: [*:0]const u8,
    chat_wire: bool,
    effort: ?core.types_mod.ReasoningEffort,
) !void {
    fx.guard_count = 0;
    fx.tmp = std.testing.tmpDir(.{});
    errdefer fx.tmp.cleanup();
    fx.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    errdefer fx.arena.deinit();
    const allocator = fx.arena.allocator();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try allocator.dupe(u8, root_buf[0..try fx.tmp.dir.realPath(std.testing.io, &root_buf)]);
    errdefer fx.restoreGuards();
    try fx.guard("HOME", (try allocator.dupeZ(u8, root)).ptr);
    try fx.guard("METACODES_NO_PROBE", null);
    try fx.guard("METACODES_KG_AUTOSTART", "0");
    try fx.guard("METACODES_AUTH_FILE", null);

    fx.mock = try harness.MockServer.startCassette(responses, 0);
    errdefer fx.mock.stop();
    const messages_url = try fx.mock.urlOwned(allocator);
    const origin = messages_url[0 .. messages_url.len - "/v1/messages".len];
    const url_z = if (chat_wire)
        try std.fmt.allocPrintSentinel(allocator, "{s}/v1/chat/completions", .{origin}, 0)
    else
        try allocator.dupeZ(u8, messages_url);

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", url_z.ptr, "--model", model, "--permission", "default" };
    var config = cli_args.parse(&argv, allocator);
    try std.testing.expect(config.parse_error == null);
    config.state_root = root;
    config.long_horizon_arm = .codex_style;
    config.reasoning_effort = effort;
    if (chat_wire) {
        config.provider_kind = .openai;
        config.provider_profile = "metask";
        config.dialect = .{ .route = .metask };
    }

    fx.io_rt = @import("platform").signal.threadedIo(allocator, .{});
    errdefer fx.io_rt.deinit();
    resetKernelProcess();
    try cc.kernel_runtime.start(.{ .state_dir = root, .release_layout = false, .quiet_stderr = true, .builtin_tools = &cc.host_tools.builtin, .progress_updates = config.progress_updates });
    errdefer stopKernel();
    fx.app = try App.init(allocator, fx.io_rt.io(), config, "sk-loopback-test-only");
}

test "L2 web Metask probe propagates catalog in memory to AbiSession on both wires without disk cache" {
    const a = std.testing.allocator;
    {
        var fx: AppFixture = undefined;
        try setupMetaskWebFixture(&fx, &.{ WEB_METASK_MODELS, TEXT_SSE }, "mimo-v2.6-flash", false, .high);
        defer fx.deinit();

        var web = WebRun{ .app = fx.app, .port = try freePort() };
        try web.start();
        defer web.stop() catch {};

        var before = try getState(a, web.port);
        defer before.deinit();
        const ack = try postMessage(a, web.port, "{\"text\":\"c5 web messages\"}");
        defer a.free(ack);
        const done = try eventsFrom(a, web.port, &before, "\"run_done\"");
        defer a.free(done);

        const captured = fx.mock.requestAt(1) orelse return error.TestExpectedProviderRequest;
        var parsed = try std.json.parseFromSlice(std.json.Value, a, captured.body(), .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("thinking") == null);
        try std.testing.expect(parsed.value.object.get("output_config") == null);
    }
    {
        var fx: AppFixture = undefined;
        try setupMetaskWebFixture(&fx, &.{ WEB_METASK_MODELS, WEB_OPENAI_SSE }, "mimo-v2.6-flash", true, .high);
        defer fx.deinit();

        var web = WebRun{ .app = fx.app, .port = try freePort() };
        try web.start();
        defer web.stop() catch {};

        var before = try getState(a, web.port);
        defer before.deinit();
        const ack = try postMessage(a, web.port, "{\"text\":\"c5 web chat\"}");
        defer a.free(ack);
        const done = try eventsFrom(a, web.port, &before, "\"run_done\"");
        defer a.free(done);

        const captured = fx.mock.requestAt(1) orelse return error.TestExpectedProviderRequest;
        var parsed = try std.json.parseFromSlice(std.json.Value, a, captured.body(), .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("reasoning_effort") == null);
    }
}

test "L2 web Metask refresh between two turns updates AbiSession catalog" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try setupMetaskWebFixture(&fx, &.{ WEB_METASK_MODELS, TEXT_SSE, TEXT_SSE }, "hy4-flash", false, .high);
    defer fx.deinit();

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};

    {
        var before = try getState(a, web.port);
        defer before.deinit();
        const ack = try postMessage(a, web.port, "{\"text\":\"turn 1\"}");
        defer a.free(ack);
        const done = try eventsFrom(a, web.port, &before, "\"run_done\"");
        defer a.free(done);
        const req1 = fx.mock.requestAt(1) orelse return error.TestExpectedProviderRequest;
        var p1 = try std.json.parseFromSlice(std.json.Value, a, req1.body(), .{});
        defer p1.deinit();
        try std.testing.expectEqualStrings("high", p1.value.object.get("output_config").?.object.get("effort").?.string);
    }

    fx.app.adoptMetaskKeyModels(fx.app.api_client.base_url, WEB_METASK_MODELS_V3);

    {
        var before = try getState(a, web.port);
        defer before.deinit();
        const ack = try postMessage(a, web.port, "{\"text\":\"turn 2\"}");
        defer a.free(ack);
        const done = try eventsFrom(a, web.port, &before, "\"run_done\"");
        defer a.free(done);
        const req2 = fx.mock.requestAt(2) orelse return error.TestExpectedProviderRequest;
        var p2 = try std.json.parseFromSlice(std.json.Value, a, req2.body(), .{});
        defer p2.deinit();
        try std.testing.expect(p2.value.object.get("thinking") == null);
        try std.testing.expect(p2.value.object.get("output_config") == null);
    }
}

test "L2 web ABI follows SessionService for /effort max, /effort default, route levels, and /model clear" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try setupMetaskWebFixture(&fx, &.{ WEB_METASK_MODELS, TEXT_SSE, TEXT_SSE, TEXT_SSE, TEXT_SSE }, "hy4-flash", false, null);
    defer fx.deinit();

    var web = WebRun{ .app = fx.app, .port = try freePort() };
    try web.start();
    defer web.stop() catch {};

    {
        var before = try getState(a, web.port);
        defer before.deinit();
        const max_res = try commandResult(a, web.port, "/effort max", &before);
        defer a.free(max_res);
        try std.testing.expect(std.mem.indexOf(u8, max_res, "\"ok\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, max_res, "\"message\":\"max\"") != null);

        var mid = try getState(a, web.port);
        defer mid.deinit();
        const bad_res = try commandResult(a, web.port, "/effort medium", &mid);
        defer a.free(bad_res);
        try std.testing.expect(std.mem.indexOf(u8, bad_res, "\"ok\":false") != null);

        var t1 = try getState(a, web.port);
        defer t1.deinit();
        const ack = try postMessage(a, web.port, "{\"text\":\"max turn\"}");
        defer a.free(ack);
        const done = try eventsFrom(a, web.port, &t1, "\"run_done\"");
        defer a.free(done);
        const req = fx.mock.requestAt(1) orelse return error.TestExpectedProviderRequest;
        var parsed = try std.json.parseFromSlice(std.json.Value, a, req.body(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("max", parsed.value.object.get("output_config").?.object.get("effort").?.string);
    }

    {
        var before = try getState(a, web.port);
        defer before.deinit();
        const def_res = try commandResult(a, web.port, "/effort default", &before);
        defer a.free(def_res);
        try std.testing.expect(std.mem.indexOf(u8, def_res, "\"ok\":true") != null);

        var t2 = try getState(a, web.port);
        defer t2.deinit();
        const ack = try postMessage(a, web.port, "{\"text\":\"default turn\"}");
        defer a.free(ack);
        const done = try eventsFrom(a, web.port, &t2, "\"run_done\"");
        defer a.free(done);
        const req = fx.mock.requestAt(2) orelse return error.TestExpectedProviderRequest;
        var parsed = try std.json.parseFromSlice(std.json.Value, a, req.body(), .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("thinking") == null);
        try std.testing.expect(parsed.value.object.get("output_config") == null);
    }

    {
        var before = try getState(a, web.port);
        defer before.deinit();
        const high_res = try commandResult(a, web.port, "/effort high", &before);
        defer a.free(high_res);
        try std.testing.expect(std.mem.indexOf(u8, high_res, "\"ok\":true") != null);

        var t3 = try getState(a, web.port);
        defer t3.deinit();
        const ack = try postMessage(a, web.port, "{\"text\":\"high turn\"}");
        defer a.free(ack);
        const done = try eventsFrom(a, web.port, &t3, "\"run_done\"");
        defer a.free(done);
        const req = fx.mock.requestAt(3) orelse return error.TestExpectedProviderRequest;
        var parsed = try std.json.parseFromSlice(std.json.Value, a, req.body(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("high", parsed.value.object.get("output_config").?.object.get("effort").?.string);
    }

    {
        var before = try getState(a, web.port);
        defer before.deinit();
        const sw = try commandResult(a, web.port, "/model glm-5.3-flash", &before);
        defer a.free(sw);
        try std.testing.expect(std.mem.indexOf(u8, sw, "\"ok\":true") != null);

        var t4 = try getState(a, web.port);
        defer t4.deinit();
        const ack = try postMessage(a, web.port, "{\"text\":\"after model switch\"}");
        defer a.free(ack);
        const done = try eventsFrom(a, web.port, &t4, "\"run_done\"");
        defer a.free(done);
        const req = fx.mock.requestAt(4) orelse return error.TestExpectedProviderRequest;
        var parsed = try std.json.parseFromSlice(std.json.Value, a, req.body(), .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("thinking") == null);
        try std.testing.expect(parsed.value.object.get("output_config") == null);
    }
}

fn seedCompactableSession(app: *App) !void {
    const a = std.testing.allocator;
    app.releaseTranscriptWriterForAbi();
    const resources = try cc.web_abi_host.OwnedBackend.create(a);
    resources.backend.abort = &app.abort;
    const session = try openDefaultRunSession(app, false, resources.callbacks());
    defer session.close() catch session.deferClose();
    const pair_count: usize = 20_000;
    const chunk = try a.alloc(u8, pair_count * 2);
    defer a.free(chunk);
    for (0..pair_count) |i| {
        chunk[i * 2] = 0xC3;
        chunk[i * 2 + 1] = 0xA9;
    }
    for (1..7) |run_id| {
        const res = try cc.web_session.runAbi(session, &app.abort, run_id, chunk);
        try std.testing.expectEqual(sdk.types.STOP_END_TURN, res.stop_reason_code);
    }
}

fn setupMetaskWebNoProbeFixture(
    fx: *AppFixture,
    responses: []const []const u8,
    model: [*:0]const u8,
    effort: ?core.types_mod.ReasoningEffort,
) !void {
    fx.guard_count = 0;
    fx.tmp = std.testing.tmpDir(.{});
    errdefer fx.tmp.cleanup();
    fx.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    errdefer fx.arena.deinit();
    const allocator = fx.arena.allocator();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try allocator.dupe(u8, root_buf[0..try fx.tmp.dir.realPath(std.testing.io, &root_buf)]);
    errdefer fx.restoreGuards();
    try fx.guard("HOME", (try allocator.dupeZ(u8, root)).ptr);
    try fx.guard("METACODES_NO_PROBE", "1");
    try fx.guard("METACODES_KG_AUTOSTART", "0");
    try fx.guard("METACODES_AUTH_FILE", null);
    try fx.guard("METASK_GATEWAY_URL", null);
    try fx.guard("METASK_API_BASE_URL", null);

    fx.mock = try harness.MockServer.startCassette(responses, 0);
    errdefer fx.mock.stop();
    const messages_url = try fx.mock.urlOwned(allocator);
    const url_z = try allocator.dupeZ(u8, messages_url);

    const argv = [_][*:0]const u8{ "metacodes", "--base-url", url_z.ptr, "--model", model, "--permission", "default" };
    var config = cli_args.parse(&argv, allocator);
    try std.testing.expect(config.parse_error == null);
    config.state_root = root;
    config.long_horizon_arm = .codex_style;
    config.reasoning_effort = effort;

    fx.io_rt = @import("platform").signal.threadedIo(allocator, .{});
    errdefer fx.io_rt.deinit();
    resetKernelProcess();
    try cc.kernel_runtime.start(.{ .state_dir = root, .release_layout = false, .quiet_stderr = true, .builtin_tools = &cc.host_tools.builtin, .progress_updates = config.progress_updates });
    errdefer stopKernel();
    fx.app = try App.init(allocator, fx.io_rt.io(), config, "sk-loopback-noprobes");
}

test "L2 web and serve first action /review and /compact bind metask dialect before any message" {
    const a = std.testing.allocator;
    const STRICT_SKILL_MARKER = "STRICT_SKILL_SECTION_MARKER";

    {
        var fx: AppFixture = undefined;
        try setupMetaskWebFixture(&fx, &.{ WEB_METASK_MODELS, TEXT_SSE }, "mimo-v2.6-flash", false, .high);
        defer fx.deinit();

        var web = WebRun{ .app = fx.app, .port = try freePort() };
        try web.start();
        defer web.stop() catch {};

        var before = try getState(a, web.port);
        defer before.deinit();
        try postCommand(a, web.port, "/review");
        const done = try eventsFrom(a, web.port, &before, "\"run_done\"");
        defer a.free(done);

        const req = fx.mock.requestAt(1) orelse return error.TestExpectedProviderRequest;
        var parsed = try std.json.parseFromSlice(std.json.Value, a, req.body(), .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("thinking") == null);
        try std.testing.expect(parsed.value.object.get("output_config") == null);
    }

    {
        var fx: AppFixture = undefined;
        try setupMetaskWebNoProbeFixture(&fx, &.{TEXT_SSE}, "glm-5.3-flash", .xhigh);
        defer fx.deinit();

        var web = WebRun{ .app = fx.app, .port = try freePort() };
        try web.start();
        defer web.stop() catch {};

        var before = try getState(a, web.port);
        defer before.deinit();
        try postCommand(a, web.port, "/review");
        const done = try eventsFrom(a, web.port, &before, "\"run_done\"");
        defer a.free(done);

        const req = fx.mock.requestAt(0) orelse return error.TestExpectedProviderRequest;
        try std.testing.expect(std.mem.indexOf(u8, req.body(), STRICT_SKILL_MARKER) == null);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, req.body(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("adaptive", parsed.value.object.get("thinking").?.object.get("type").?.string);
        try std.testing.expectEqualStrings("xhigh", parsed.value.object.get("output_config").?.object.get("effort").?.string);
    }

    {
        var fx: AppFixture = undefined;
        try setupMetaskWebNoProbeFixture(&fx, &.{TEXT_SSE}, "glm-5.3-flash", .xhigh);
        defer fx.deinit();

        var daemon: DaemonHost = undefined;
        try daemon.startWithCommands(fx.app, &.{"/review"});
        defer daemon.stop();

        const lines = try daemon.linesUntil(a, 0, "\"run_done\"");
        defer freeLines(a, lines);

        const req = fx.mock.requestAt(0) orelse return error.TestExpectedProviderRequest;
        try std.testing.expect(std.mem.indexOf(u8, req.body(), STRICT_SKILL_MARKER) == null);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, req.body(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("adaptive", parsed.value.object.get("thinking").?.object.get("type").?.string);
        try std.testing.expectEqualStrings("xhigh", parsed.value.object.get("output_config").?.object.get("effort").?.string);
    }

    {
        const compact_replies = [_][]const u8{
            WEB_METASK_MODELS,
            TEXT_SSE,
            TEXT_SSE,
            TEXT_SSE,
            TEXT_SSE,
            TEXT_SSE,
            TEXT_SSE,
            TEXT_SSE,
        };
        var fx: AppFixture = undefined;
        try setupMetaskWebFixture(&fx, &compact_replies, "mimo-v2.6-flash", false, .high);
        defer fx.deinit();
        try seedCompactableSession(fx.app);
        fx.app.config.resume_session = .{ .query = fx.app.session_id.asSlice() };

        var daemon: DaemonHost = undefined;
        try daemon.startWithCommands(fx.app, &.{"/compact"});
        defer daemon.stop();

        const lines = try daemon.linesUntil(a, 0, "\"command\":\"compact\"");
        defer freeLines(a, lines);

        const req = fx.mock.requestAt(7) orelse return error.TestExpectedProviderRequest;
        var parsed = try std.json.parseFromSlice(std.json.Value, a, req.body(), .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("thinking") == null);
        try std.testing.expect(parsed.value.object.get("output_config") == null);
    }

    {
        const compact_replies = [_][]const u8{
            TEXT_SSE,
            TEXT_SSE,
            TEXT_SSE,
            TEXT_SSE,
            TEXT_SSE,
            TEXT_SSE,
            TEXT_SSE,
        };
        var fx: AppFixture = undefined;
        try setupMetaskWebNoProbeFixture(&fx, &compact_replies, "glm-5.3-flash", .xhigh);
        defer fx.deinit();
        try seedCompactableSession(fx.app);
        fx.app.config.resume_session = .{ .query = fx.app.session_id.asSlice() };

        var web = WebRun{ .app = fx.app, .port = try freePort() };
        try web.start();
        defer web.stop() catch {};

        var before = try getState(a, web.port);
        defer before.deinit();
        const res = try commandResult(a, web.port, "/compact", &before);
        defer a.free(res);
        try std.testing.expect(std.mem.indexOf(u8, res, "\"ok\":true") != null);

        const req = fx.mock.requestAt(6) orelse return error.TestExpectedProviderRequest;
        try std.testing.expect(std.mem.indexOf(u8, req.body(), STRICT_SKILL_MARKER) == null);
    }
}
