const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const abi = @import("agentcore-abi");
const sdk = @import("agentcore-sdk");
const runner = @import("metacodes-runner");
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;
const wire = sdk.types;

const REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const PROMPT = "hello";
const MOCK_MCP = "zig-out/bin/mock_mcp_server";
const MODEL = "test-model";
const FIXED_NOW: i64 = 1_796_385_600;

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
        } else ppaths.unsetEnv(self.name);
    }
};

const SCRUBBED = [_][*:0]const u8{
    "CODEX_HOME",                     "METACODES_BASE_URL",     "METACODES_CONFIG_FILE", "METACODES_AUTH_FILE",
    "METACODES_PROVIDER",             "METACODES_MODEL",        "ANTHROPIC_BASE_URL",    "ANTHROPIC_API_KEY",
    "METASK_GATEWAY_URL",             "METACODES_KG_TRANSPORT", "METACODES_KG_BIN",      "METACODES_KG_STORE",
    "CLAUDE_CODE_DISABLE_CLAUDE_MDS",
};

const Workspace = struct {
    tmp: std.testing.TmpDir,
    root_buffer: [std.fs.max_path_bytes]u8,
    root: []const u8,
    state: []u8,
    old_cwd: [std.fs.max_path_bytes]u8,
    old_cwd_len: usize,
    guards: [SCRUBBED.len + 3]EnvGuard,

    fn init(self: *Workspace) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const len = try self.tmp.dir.realPath(std.testing.io, &self.root_buffer);
        self.root = self.root_buffer[0..len];
        try self.tmp.dir.createDirPath(std.testing.io, ".metacodes");
        self.state = try std.fs.path.join(std.testing.allocator, &.{ self.root, ".metacodes" });
        const home_z = try std.testing.allocator.dupeZ(u8, self.root);
        defer std.testing.allocator.free(home_z);
        self.guards[0] = try EnvGuard.set("HOME", home_z.ptr);
        self.guards[1] = try EnvGuard.set("METACODES_NO_PROBE", "1");
        self.guards[2] = try EnvGuard.set("METACODES_KG_AUTOSTART", "0");
        for (SCRUBBED, 3..) |name, index| self.guards[index] = try EnvGuard.set(name, null);
        const cwd = pfs.getCwd(&self.old_cwd) orelse return error.NoCwd;
        self.old_cwd_len = cwd.len;
        const root_z = try std.testing.allocator.dupeZ(u8, self.root);
        defer std.testing.allocator.free(root_z);
        if (std.c.chdir(root_z.ptr) != 0) return error.ChdirFailed;
    }

    fn deinit(self: *Workspace) void {
        self.old_cwd[self.old_cwd_len] = 0;
        _ = std.c.chdir(@ptrCast(&self.old_cwd));
        var i = self.guards.len;
        while (i > 0) {
            i -= 1;
            self.guards[i].restore();
        }
        std.testing.allocator.free(self.state);
        self.tmp.cleanup();
    }

    fn write(self: *Workspace, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| try self.tmp.dir.createDirPath(std.testing.io, dir);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }
};

fn noHelp() void {}

fn acceptEvent(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1) callconv(.c) u32 {
    return wire.EVENT_CONTINUE;
}

fn cliRequest(a: std.mem.Allocator) ![]u8 {
    var server = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const url_z = try aa.dupeZ(u8, url);
    const config = runner.startup.parseArgsForTest(&.{ "metacodes", "--permission", "bypassPermissions", "--model", MODEL, "--base-url", url_z.ptr }, aa, noHelp);
    try std.testing.expect(config.parse_error == null);
    var io_rt = @import("platform").signal.threadedIo(aa, .{});
    defer io_rt.deinit();
    const app = try runner.app_root.App.init(aa, io_rt.io(), config, "test-key");
    defer app.deinit();
    const code = try runner.headless.run(app, aa, PROMPT, null, false, null);
    try std.testing.expectEqual(@as(u8, 0), code);
    const captured = server.requestAt(0) orelse return error.NoRequestCaptured;
    return a.dupe(u8, captured.body());
}

const PENDING = [_][]const u8{ "EnterWorktree", "ExitWorktree", "ListMcpResourcesTool", "ReadMcpResourceTool", "PushNotification" };

fn writeMcpConfig(ws: *Workspace, mock: []const u8) !void {
    const config = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"mcpServers\":{{\"many\":{{\"command\":\"{s}\",\"args\":[\"--extra-tools\",\"31\"]}},\"gone\":{{\"command\":\"{s}/not-installed-mcp-server\"}}}}}}",
        .{ mock, ws.root },
    );
    defer std.testing.allocator.free(config);
    try ws.write(".metacodes/config.json", config);
}

fn isPending(name: []const u8) bool {
    for (PENDING) |pending| if (std.mem.eql(u8, pending, name)) return true;
    return false;
}

fn toolNames(a: std.mem.Allocator, body: []const u8) ![][]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    const tools = parsed.value.object.get("tools").?.array.items;
    var names: std.ArrayList([]const u8) = .empty;
    for (tools) |tool| {
        const name = tool.object.get("name").?.string;
        if (std.mem.startsWith(u8, name, "mcp__")) continue;
        if (isPending(name)) continue;
        try names.append(a, name);
    }
    return names.toOwnedSlice(a);
}

fn abiRequest(a: std.mem.Allocator, ws: *Workspace, builtins: []const []const u8) ![]u8 {
    var server = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);
    const raw_api = abi.metask_agentcore_get_api(wire.ABI_VERSION_V1) orelse return error.MissingApi;
    const api = try sdk.Api.validate(@ptrCast(@alignCast(raw_api)));
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&diagnostic);

    const views = try a.alloc(wire.BytesViewV1, builtins.len);
    defer a.free(views);
    for (builtins, views) |name, *view| view.* = sdk.bytesView(name);
    var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
    settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
    settings.state_dir = sdk.bytesView(ws.state);
    settings.telemetry_code = wire.TELEMETRY_ON;
    var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
    runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
    runtime_config.builtin_tools = views.ptr;
    runtime_config.builtin_tool_count = views.len;
    runtime_config.progress_updates = 1;
    runtime_config.settings = &settings;
    var runtime: ?*wire.RuntimeHandle = null;
    const created = api.runtime().create()(&runtime_config, null, &runtime, &diagnostic);
    if (created != wire.STATUS_OK) {
        std.debug.print("runtime refused: {s}\n", .{if (diagnostic.ptr) |p| p[0..diagnostic.len] else ""});
        return error.RuntimeRefused;
    }
    defer _ = api.runtime().destroy()(runtime, &diagnostic);

    var host = std.mem.zeroes(wire.SessionHostConfigV1);
    host.struct_size = @sizeOf(wire.SessionHostConfigV1);
    host.provider_kind_code = wire.PROVIDER_ANTHROPIC;
    host.permission_mode_code = wire.PERMISSION_FULL_ACCESS;
    host.shell_policy_code = wire.SHELL_UNRESTRICTED;
    host.api_key = sdk.bytesView("test-key");
    host.base_url = sdk.bytesView(url);
    host.workspace_root = sdk.bytesView(ws.root);
    host.workspace_home = sdk.bytesView(ws.root);
    host.allowed_tools = views.ptr;
    host.allowed_tool_count = views.len;
    var create_config = std.mem.zeroes(wire.SessionCreateConfigV1);
    create_config.struct_size = @sizeOf(wire.SessionCreateConfigV1);
    create_config.host = &host;
    create_config.model = sdk.bytesView(MODEL);
    var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
    callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
    callbacks.on_event = acceptEvent;
    var session: ?*wire.SessionHandle = null;
    const opened = api.session().create()(runtime, &create_config, &callbacks, &session, &diagnostic);
    if (opened != wire.STATUS_OK) {
        std.debug.print("session refused: {s}\n", .{if (diagnostic.ptr) |p| p[0..diagnostic.len] else ""});
        return error.SessionRefused;
    }
    defer _ = api.session().destroy()(session, &diagnostic);

    var connected = std.mem.zeroes(wire.OwnedBytesV1);
    const connect_request = try std.fmt.allocPrint(a, "{{\"workspace_root\":\"{s}\"}}", .{ws.root});
    defer a.free(connect_request);
    try std.testing.expectEqual(wire.STATUS_OK, api.mcp().connectConfigured()(runtime, sdk.bytesView(connect_request), &connected, &diagnostic));
    api.bufferRelease()(&connected);

    var policy_out = std.mem.zeroes(wire.OwnedBytesV1);
    const policy = "{\"project_instructions\":true,\"session_start_date\":true,\"background_job_notifications\":true,\"configured_mcp\":true,\"defer_mcp_tools\":true}";
    try std.testing.expectEqual(wire.STATUS_OK, api.sessionControl().setRunPolicy()(session, sdk.bytesView(policy), &policy_out, &diagnostic));
    api.bufferRelease()(&policy_out);

    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 2;
    var result = std.mem.zeroes(wire.RunResultV1);
    try std.testing.expectEqual(wire.STATUS_OK, api.session().runText(session, 1, sdk.bytesView(PROMPT), &options, &result, &diagnostic));
    const captured = server.requestAt(0) orelse return error.NoRequestCaptured;
    return a.dupe(u8, captured.body());
}

const Part = struct { name: []const u8, cli: []const u8, abi: []const u8 };

fn parts(a: std.mem.Allocator, body: []const u8) ![3][]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    var object = parsed.value.object;
    const messages = object.get("messages").?.array.items;
    var kept = std.json.Array.init(a);
    for (object.get("tools").?.array.items) |tool| {
        if (!isPending(tool.object.get("name").?.string)) try kept.append(tool);
    }
    try object.put(a, "tools", .{ .array = kept });
    return .{
        try std.json.Stringify.valueAlloc(a, object.get("system").?, .{}),
        try std.json.Stringify.valueAlloc(a, object.get("tools").?, .{}),
        try std.json.Stringify.valueAlloc(a, messages[0], .{}),
    };
}

fn reportDifference(part: Part) bool {
    if (std.mem.eql(u8, part.cli, part.abi)) return false;
    const at = std.mem.indexOfDiff(u8, part.cli, part.abi) orelse @min(part.cli.len, part.abi.len);
    const from = at -| 160;
    std.debug.print("\n== {s} differs at byte {d} (cli {d} bytes, abi {d} bytes)\n-- cli: {s}\n-- abi: {s}\n", .{
        part.name,
        at,
        part.cli.len,
        part.abi.len,
        part.cli[from..@min(part.cli.len, at + 700)],
        part.abi[from..@min(part.abi.len, at + 700)],
    });
    return true;
}

test "L2 parity: the CLI App and an ABI Session with every switch of the defaults table send the same first request" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const mock = try std.fs.path.join(arena, &.{ pfs.getCwd(&cwd_buffer) orelse return error.NoCwd, MOCK_MCP });
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    try writeMcpConfig(&ws, mock);
    defer abi.runtime_settings.resetForTest();
    try ws.write("CLAUDE.md", "Parity project rule: keep the tests green.");
    const clock = @import("metacodes-internal").util.time;
    clock.unix_override_for_test = FIXED_NOW;
    defer clock.unix_override_for_test = null;

    const cli = try cliRequest(arena);
    const builtins = try toolNames(arena, cli);
    abi.runtime_settings.resetForTest();
    const from_abi = try abiRequest(arena, &ws, builtins);

    const cli_parts = try parts(arena, cli);
    const abi_parts = try parts(arena, from_abi);
    const names = [_][]const u8{ "system", "tools", "first user message" };
    var differs = false;
    for (names, cli_parts, abi_parts) |name, c, b| {
        if (reportDifference(.{ .name = name, .cli = c, .abi = b })) differs = true;
    }
    try std.testing.expect(!differs);
}

const ECHO_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_0\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_echo\",\"name\":\"mcp__many__echo\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"message\\\":\\\"configured-echo\\\"}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const ConfiguredRuntime = struct {
    api: sdk.Api,
    runtime: ?*wire.RuntimeHandle = null,
    diagnostic: wire.OwnedBytesV1 = std.mem.zeroes(wire.OwnedBytesV1),

    fn create(self: *ConfiguredRuntime, ws: *Workspace, builtins: []const wire.BytesViewV1) !void {
        const raw_api = abi.metask_agentcore_get_api(wire.ABI_VERSION_V1) orelse return error.MissingApi;
        self.* = .{ .api = try sdk.Api.validate(@ptrCast(@alignCast(raw_api))) };
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(ws.state);
        var config = std.mem.zeroes(wire.RuntimeConfigV1);
        config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        config.builtin_tools = builtins.ptr;
        config.builtin_tool_count = builtins.len;
        config.settings = &settings;
        try std.testing.expectEqual(wire.STATUS_OK, self.api.runtime().create()(&config, null, &self.runtime, &self.diagnostic));
    }

    fn destroy(self: *ConfiguredRuntime) void {
        _ = self.api.runtime().destroy()(self.runtime, &self.diagnostic);
        self.api.bufferRelease()(&self.diagnostic);
    }

    fn json(self: *ConfiguredRuntime, a: std.mem.Allocator, out: *wire.OwnedBytesV1) ![]u8 {
        defer self.api.bufferRelease()(out);
        return a.dupe(u8, if (out.ptr) |p| p[0..out.len] else "");
    }
};

fn openConfiguredSession(rt: *ConfiguredRuntime, ws: *Workspace, url: []const u8, builtins: []const wire.BytesViewV1, session: *?*wire.SessionHandle) !void {
    var host = std.mem.zeroes(wire.SessionHostConfigV1);
    host.struct_size = @sizeOf(wire.SessionHostConfigV1);
    host.provider_kind_code = wire.PROVIDER_ANTHROPIC;
    host.permission_mode_code = wire.PERMISSION_FULL_ACCESS;
    host.shell_policy_code = wire.SHELL_UNRESTRICTED;
    host.api_key = sdk.bytesView("test-key");
    host.base_url = sdk.bytesView(url);
    host.workspace_root = sdk.bytesView(ws.root);
    host.workspace_home = sdk.bytesView(ws.root);
    host.allowed_tools = builtins.ptr;
    host.allowed_tool_count = builtins.len;
    var create_config = std.mem.zeroes(wire.SessionCreateConfigV1);
    create_config.struct_size = @sizeOf(wire.SessionCreateConfigV1);
    create_config.host = &host;
    create_config.model = sdk.bytesView(MODEL);
    var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
    callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
    callbacks.on_event = acceptEvent;
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().create()(rt.runtime, &create_config, &callbacks, session, &rt.diagnostic));
}

test "L2 configured MCP: the Runtime connects the configured servers, describe reports each outcome, and a Session calls a configured tool" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const mock = try std.fs.path.join(arena, &.{ pfs.getCwd(&cwd_buffer) orelse return error.NoCwd, MOCK_MCP });
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    defer abi.runtime_settings.resetForTest();
    try writeMcpConfig(&ws, mock);

    var server = try harness.MockServer.startCassette(&.{ ECHO_SSE, REPLY_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const builtins = [_]wire.BytesViewV1{sdk.bytesView("Read")};
    var rt: ConfiguredRuntime = undefined;
    try rt.create(&ws, &builtins);
    defer rt.destroy();

    var session: ?*wire.SessionHandle = null;
    try openConfiguredSession(&rt, &ws, url, &builtins, &session);
    defer _ = rt.api.session().destroy()(session, &rt.diagnostic);
    var out = std.mem.zeroes(wire.OwnedBytesV1);
    try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, rt.api.sessionControl().setRunPolicy()(session, sdk.bytesView("{\"configured_mcp\":true}"), &out, &rt.diagnostic));
    const refused = try rt.json(arena, &out);
    try std.testing.expect(std.mem.indexOf(u8, refused, "\"configured_mcp\"") != null);
    try std.testing.expectEqual(wire.STATUS_MCP_NOT_REFRESHED, rt.api.mcp().describe()(rt.runtime, &out, &rt.diagnostic));

    const request = try std.fmt.allocPrint(arena, "{{\"workspace_root\":\"{s}\"}}", .{ws.root});
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.mcp().connectConfigured()(rt.runtime, sdk.bytesView(request), &out, &rt.diagnostic));
    const started = try rt.json(arena, &out);
    try std.testing.expect(std.mem.indexOf(u8, started, "\"total\":2") != null);
    try std.testing.expectEqual(wire.STATUS_INVALID_STATE, rt.api.mcp().connectConfigured()(rt.runtime, sdk.bytesView(request), &out, &rt.diagnostic));

    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().setRunPolicy()(session, sdk.bytesView("{\"configured_mcp\":true}"), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 3;
    var result = std.mem.zeroes(wire.RunResultV1);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(session, 1, sdk.bytesView(PROMPT), &options, &result, &rt.diagnostic));

    const first = (server.requestAt(0) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, first, "\"name\":\"mcp__many__echo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"name\":\"mcp__gone__") == null);
    const second = (server.requestAt(1) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, second, "configured-echo") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "\"tool_use_id\":\"tu_echo\"") != null);

    try std.testing.expectEqual(wire.STATUS_OK, rt.api.mcp().describe()(rt.runtime, &out, &rt.diagnostic));
    const described = try rt.json(arena, &out);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, described, .{});
    const configured = parsed.object.get("configured").?.object;
    try std.testing.expectEqualStrings("ready", configured.get("state").?.string);
    for (configured.get("servers").?.array.items) |entry| {
        const name = entry.object.get("name").?.string;
        if (std.mem.eql(u8, name, "many")) {
            try std.testing.expectEqualStrings("connected", entry.object.get("state").?.string);
            try std.testing.expectEqual(@as(i64, 40), entry.object.get("tool_count").?.integer);
        } else {
            try std.testing.expectEqualStrings("gone", name);
            try std.testing.expectEqualStrings("failed", entry.object.get("state").?.string);
            try std.testing.expectEqualStrings("command not found on the server's PATH", entry.object.get("detail").?.string);
        }
    }
}
