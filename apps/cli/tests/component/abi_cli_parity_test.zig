const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const abi = @import("agentcore-abi");
const sdk = @import("agentcore-sdk");
const runner = @import("metacodes-runner");
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;
const state_root = @import("metacodes-base").util.state_root;
const wire = sdk.types;
const cc = @import("cc");

const REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const PROMPT = "hello";
const MOCK_MCP = "zig-out/bin/mock_mcp_abi_server";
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
        state_root.resetForTest();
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
        if (pfs.chdir(root_z.ptr) != 0) return error.ChdirFailed;
    }

    fn deinit(self: *Workspace) void {
        state_root.resetForTest();
        self.old_cwd[self.old_cwd_len] = 0;
        _ = pfs.chdir(@ptrCast(&self.old_cwd));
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
    return cliRequestAt(a, &.{REPLY_SSE}, 0);
}

fn cliRequestAt(a: std.mem.Allocator, replies: []const []const u8, request_index: usize) ![]u8 {
    var server = try harness.MockServer.startCassette(replies, 0);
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
    const captured = server.requestAt(request_index) orelse return error.NoRequestCaptured;
    return a.dupe(u8, captured.body());
}

fn writeMcpConfig(ws: *Workspace, mock: []const u8) !void {
    const config = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"mcpServers\":{{\"many\":{{\"command\":\"{s}\",\"args\":[\"--extra-tools\",\"31\"]}},\"gone\":{{\"command\":\"{s}/not-installed-mcp-server\"}}}}}}",
        .{ mock, ws.root },
    );
    defer std.testing.allocator.free(config);
    try ws.write(".metacodes/config.json", config);
}

fn toolNames(a: std.mem.Allocator, body: []const u8) ![][]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    const tools = parsed.value.object.get("tools").?.array.items;
    var names: std.ArrayList([]const u8) = .empty;
    for (tools) |tool| {
        const name = tool.object.get("name").?.string;
        if (@import("metacodes-internal").tools_root.builtinEntry(name) == null) continue;
        try names.append(a, name);
    }
    return names.toOwnedSlice(a);
}

fn abiRequest(a: std.mem.Allocator, ws: *Workspace, builtins: []const []const u8) ![]u8 {
    return abiRequestAt(a, ws, builtins, &.{REPLY_SSE}, 0);
}

fn abiRequestAt(a: std.mem.Allocator, ws: *Workspace, builtins: []const []const u8, replies: []const []const u8, request_index: usize) ![]u8 {
    var server = try harness.MockServer.startCassette(replies, 0);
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
    var runtime_views: [cc.host_tools.builtin.len]wire.BytesViewV1 = undefined;
    for (cc.host_tools.builtin, &runtime_views) |name, *slot| slot.* = sdk.bytesView(name);
    runtime_config.builtin_tools = &runtime_views;
    runtime_config.builtin_tool_count = runtime_views.len;
    runtime_config.progress_updates = 1;
    runtime_config.settings = &settings;
    var runtime: ?*wire.RuntimeHandle = null;
    const created = api.runtime().create()(&runtime_config, null, &runtime, &diagnostic);
    if (created != wire.STATUS_OK) {
        std.debug.print("runtime refused: {s}\n", .{if (diagnostic.ptr) |p| p[0..diagnostic.len] else ""});
        return error.RuntimeRefused;
    }
    defer _ = api.runtime().destroy()(runtime, &diagnostic);

    var query = std.mem.zeroes(wire.SkillCatalogQueryV1);
    query.struct_size = @sizeOf(wire.SkillCatalogQueryV1);
    query.workspace_root = sdk.bytesView(ws.root);
    query.workspace_home = sdk.bytesView(ws.root);
    query.workspace_epoch = sdk.bytesView("parity");
    var catalog: ?*wire.SkillCatalogHandle = null;
    var descriptor = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&descriptor);
    try std.testing.expectEqual(wire.STATUS_OK, api.skill().resolveCatalog()(runtime, &query, &catalog, &descriptor, &diagnostic));
    defer _ = api.skill().releaseCatalog()(catalog, &diagnostic);
    var decoded = try sdk.decodeSkillCatalog(a, descriptor.ptr.?[0..descriptor.len]);
    defer decoded.deinit();
    const grants = try a.alloc(wire.BytesViewV1, decoded.value.skills.len);
    defer a.free(grants);
    for (decoded.value.skills, grants) |skill, *grant| grant.* = sdk.bytesView(skill.skill_id);
    var skill_policy = std.mem.zeroes(wire.SkillPolicyV1);
    skill_policy.struct_size = @sizeOf(wire.SkillPolicyV1);
    skill_policy.granted_skill_ids = grants.ptr;
    skill_policy.granted_skill_id_count = grants.len;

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
    host.skill_catalog = catalog;
    host.skill_policy = &skill_policy;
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
    const captured = server.requestAt(request_index) orelse return error.NoRequestCaptured;
    return a.dupe(u8, captured.body());
}

const Part = struct { name: []const u8, cli: []const u8, abi: []const u8 };

fn parts(a: std.mem.Allocator, body: []const u8) ![3][]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    const object = parsed.value.object;
    const messages = object.get("messages").?.array.items;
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
    const git = try @import("platform").process.capture(&.{ "/usr/bin/env", "git", "init", "-q", null }, arena, .{ .cwd = ws.root, .timeout_ms = 30_000, .max_bytes = 4096 });
    try std.testing.expectEqual(@as(i32, 0), git.exit_code);
    try writeMcpConfig(&ws, mock);
    defer abi.runtime_settings.resetForTest();
    try ws.write("CLAUDE.md", "Parity project rule: keep the tests green.");
    try ws.write(".agents/skills/parity-skill/SKILL.md", "---\nname: parity-skill\ndescription: Parity skill instructions\n---\nKeep the parity fixture deterministic.\n");
    try ws.write(".claude/agents/parity-agent.md", "---\nname: parity-agent\ndescription: Parity agent with a preloaded skill\ntools: [Read]\nskills: [parity-skill]\n---\nUse the preloaded parity instructions.\n");
    const clock = @import("metacodes-internal").util.time;
    clock.unix_override_for_test = FIXED_NOW;
    defer clock.unix_override_for_test = null;

    for ([_][*:0]const u8{ "native", "codex_style" }) |arm| {
        var arm_guard = try EnvGuard.set("METACODES_LONG_HORIZON_ARM", arm);
        defer arm_guard.restore();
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
        try std.testing.expect(std.mem.indexOf(u8, cli_parts[1], "\"mcp__many__echo\"") != null);
        const invoke_agent = try toolReply(arena, &.{.{ .name = "Agent", .input = "{\"subagent_type\":\"parity-agent\",\"prompt\":\"follow the preload\"}" }});
        const replies = [_][]const u8{ invoke_agent, REPLY_SSE, REPLY_SSE };
        const cli_child = try cliRequestAt(arena, &replies, 1);
        abi.runtime_settings.resetForTest();
        const abi_child = try abiRequestAt(arena, &ws, builtins, &replies, 1);
        try std.testing.expect(std.mem.indexOf(u8, cli_child, "Keep the parity fixture deterministic.") != null);
        const cli_child_parts = try parts(arena, cli_child);
        const abi_child_parts = try parts(arena, abi_child);
        var child_differs = false;
        for (names, cli_child_parts, abi_child_parts) |name, c, b|
            if (reportDifference(.{ .name = name, .cli = c, .abi = b })) {
                child_differs = true;
            };
        try std.testing.expect(!child_differs);
    }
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
    callbacks: ?wire.SessionCallbacksV1 = null,

    fn create(self: *ConfiguredRuntime, ws: *Workspace, builtins: []const wire.BytesViewV1) !void {
        return self.createWith(ws, builtins, wire.TELEMETRY_OFF);
    }

    fn createWith(self: *ConfiguredRuntime, ws: *Workspace, builtins: []const wire.BytesViewV1, telemetry_code: u32) !void {
        const raw_api = abi.metask_agentcore_get_api(wire.ABI_VERSION_V1) orelse return error.MissingApi;
        self.* = .{ .api = try sdk.Api.validate(@ptrCast(@alignCast(raw_api))) };
        var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
        settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
        settings.state_dir = sdk.bytesView(ws.state);
        settings.telemetry_code = telemetry_code;
        var config = std.mem.zeroes(wire.RuntimeConfigV1);
        config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        config.builtin_tools = builtins.ptr;
        config.builtin_tool_count = builtins.len;
        config.settings = &settings;
        const status = self.api.runtime().create()(&config, null, &self.runtime, &self.diagnostic);
        if (status != wire.STATUS_OK) std.debug.print("configured Runtime refused: {s}\n", .{if (self.diagnostic.ptr) |p| p[0..self.diagnostic.len] else ""});
        try std.testing.expectEqual(wire.STATUS_OK, status);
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
    return openConfiguredSessionIn(rt, ws, url, builtins, wire.PERMISSION_FULL_ACCESS, 0, session);
}

fn openConfiguredSessionIn(rt: *ConfiguredRuntime, ws: *Workspace, url: []const u8, builtins: []const wire.BytesViewV1, mode: u32, persist: u32, session: *?*wire.SessionHandle) !void {
    var host = std.mem.zeroes(wire.SessionHostConfigV1);
    host.struct_size = @sizeOf(wire.SessionHostConfigV1);
    host.provider_kind_code = wire.PROVIDER_ANTHROPIC;
    host.permission_mode_code = mode;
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
    create_config.persist_transcript = persist;
    var callbacks = rt.callbacks orelse std.mem.zeroes(wire.SessionCallbacksV1);
    callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
    if (callbacks.on_event == null) callbacks.on_event = acceptEvent;
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().create()(rt.runtime, &create_config, &callbacks, session, &rt.diagnostic));
}

test "L2 configured MCP: the Runtime connects the configured servers, describe reports each outcome, a Session calls a configured tool, and a Session in another directory, a worktree of that checkout included, cannot use them" {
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

    try ws.tmp.dir.createDirPath(std.testing.io, "other-project");
    var other_workspace = ws;
    other_workspace.root = try std.fs.path.join(arena, &.{ ws.root, "other-project" });
    var other_session: ?*wire.SessionHandle = null;
    try openConfiguredSession(&rt, &other_workspace, url, &builtins, &other_session);
    defer _ = rt.api.session().destroy()(other_session, &rt.diagnostic);
    try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, rt.api.sessionControl().setRunPolicy()(other_session, sdk.bytesView("{\"configured_mcp\":true}"), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    rt.api.bufferRelease()(&rt.diagnostic);

    try ws.tmp.dir.createDirPath(std.testing.io, ".git/worktrees/member");
    try ws.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".git/worktrees/member/commondir", .data = "../..\n" });
    try ws.tmp.dir.createDirPath(std.testing.io, "member-worktree");
    const pointer = try std.fmt.allocPrint(arena, "gitdir: {s}/.git/worktrees/member\n", .{ws.root});
    try ws.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "member-worktree/.git", .data = pointer });
    var worktree_workspace = ws;
    worktree_workspace.root = try std.fs.path.join(arena, &.{ ws.root, "member-worktree" });
    var worktree_session: ?*wire.SessionHandle = null;
    try openConfiguredSession(&rt, &worktree_workspace, url, &builtins, &worktree_session);
    defer _ = rt.api.session().destroy()(worktree_session, &rt.diagnostic);
    try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, rt.api.sessionControl().setRunPolicy()(worktree_session, sdk.bytesView("{\"configured_mcp\":true}"), &out, &rt.diagnostic));
    const worktree_refused = try rt.json(arena, &out);
    try std.testing.expect(std.mem.indexOf(u8, worktree_refused, "\"configured_mcp\"") != null);
    rt.api.bufferRelease()(&rt.diagnostic);

    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().setRunPolicy()(session, sdk.bytesView("{\"configured_mcp\":true}"), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    var selector = std.mem.zeroes(wire.McpSelectorV1);
    selector.struct_size = @sizeOf(wire.McpSelectorV1);
    selector.server_binding_identity = @splat(1);
    selector.tool_name = sdk.bytesView("echo");
    var catalog_selection = std.mem.zeroes(wire.McpSelectionV1);
    catalog_selection.struct_size = @sizeOf(wire.McpSelectionV1);
    catalog_selection.selectors = @as([*]const wire.McpSelectorV1, @ptrCast(&selector));
    catalog_selection.selector_count = 1;
    try std.testing.expectEqual(wire.STATUS_INVALID_MCP_SELECTION, rt.api.mcp().updateSelection()(session, &catalog_selection, &rt.diagnostic));
    rt.api.bufferRelease()(&rt.diagnostic);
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

test "L2 configured MCP: cancelling startup admits no model request and leaves the Session usable" {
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
    const config = try std.fmt.allocPrint(arena, "{{\"mcpServers\":{{\"waiting\":{{\"command\":\"{s}\",\"args\":[\"--silent-discover\"]}}}}}}", .{mock});
    try ws.write(".metacodes/config.json", config);
    var server = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const builtins = [_]wire.BytesViewV1{sdk.bytesView("Read")};
    var rt: ConfiguredRuntime = undefined;
    try rt.create(&ws, &builtins);
    defer rt.destroy();
    const Abort = struct {
        api: sdk.Api,
        called: bool = false,
        status: u32 = wire.STATUS_INTERNAL_ERROR,
        fn event(raw: ?*anyopaque, context: ?*const wire.RunContextV1, _: wire.BytesViewV1) callconv(.c) u32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const run = context orelse return wire.EVENT_CONTINUE;
            if (!self.called) {
                self.called = true;
                var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
                self.status = self.api.session().abort()(run.session, run.run_id, wire.ABORT_USER_REQUEST, &diagnostic);
                self.api.bufferRelease()(&diagnostic);
            }
            return wire.EVENT_CONTINUE;
        }
    };
    var abort = Abort{ .api = rt.api };
    var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
    callbacks.ctx = &abort;
    callbacks.on_event = Abort.event;
    rt.callbacks = callbacks;
    var session: ?*wire.SessionHandle = null;
    try openConfiguredSession(&rt, &ws, url, &builtins, &session);
    defer _ = rt.api.session().destroy()(session, &rt.diagnostic);
    var out = std.mem.zeroes(wire.OwnedBytesV1);
    const request = try std.fmt.allocPrint(arena, "{{\"workspace_root\":\"{s}\"}}", .{ws.root});
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.mcp().connectConfigured()(rt.runtime, sdk.bytesView(request), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    try std.testing.expectEqual(wire.STATUS_BUSY, rt.api.mcp().connectConfigured()(rt.runtime, sdk.bytesView(request), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&rt.diagnostic);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().setRunPolicy()(session, sdk.bytesView("{\"configured_mcp\":true}"), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 2;
    var result = std.mem.zeroes(wire.RunResultV1);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(session, 1, sdk.bytesView(PROMPT), &options, &result, &rt.diagnostic));
    try std.testing.expectEqual(wire.STATUS_OK, abort.status);
    try std.testing.expectEqual(wire.STOP_ABORTED, result.stop_reason_code);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().setRunPolicy()(session, sdk.bytesView("{}"), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(session, 2, sdk.bytesView(PROMPT), &options, &result, &rt.diagnostic));
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

const ToolCall = struct { name: []const u8, input: []const u8 };

fn toolReply(arena: std.mem.Allocator, calls: []const ToolCall) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("data: {\"type\":\"message_start\",\"message\":{\"id\":\"tools\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n");
    for (calls, 0..) |call, index| {
        try out.writer.print("data: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"call-{d}\",\"name\":", .{ index, index });
        try std.json.Stringify.value(call.name, .{}, &out.writer);
        try out.writer.writeAll(",\"input\":{}}}\n\n");
        try out.writer.print("data: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":", .{index});
        try std.json.Stringify.value(call.input, .{}, &out.writer);
        try out.writer.writeAll("}}\n\n");
        try out.writer.print("data: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{index});
    }
    try out.writer.writeAll("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\ndata: {\"type\":\"message_stop\"}\n\n");
    return out.toOwnedSlice();
}

test "L2 Session worktree: roots survive Runs, isolate Sessions, and never change process cwd" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    defer abi.runtime_settings.resetForTest();
    try ws.tmp.dir.createDirPath(std.testing.io, "checkout");
    const enter = try toolReply(arena, &.{
        .{ .name = "EnterWorktree", .input = "{\"path\":\"checkout\"}" },
        .{ .name = "Write", .input = "{\"file_path\":\"inside.txt\",\"content\":\"inside\"}" },
        .{ .name = "Bash", .input = "{\"command\":\"pwd > shell-cwd.txt\"}" },
    });
    const other = try toolReply(arena, &.{
        .{ .name = "Write", .input = "{\"file_path\":\"other.txt\",\"content\":\"other\"}" },
        .{ .name = "Bash", .input = "{\"command\":\"pwd > shell-cwd.txt\"}" },
    });
    const leave = try toolReply(arena, &.{
        .{ .name = "ExitWorktree", .input = "{\"action\":\"keep\"}" },
        .{ .name = "Write", .input = "{\"file_path\":\"back.txt\",\"content\":\"back\"}" },
    });
    try ws.write("seed", "fixture");
    const commands = [_][]const ?[*:0]const u8{
        &.{ "/usr/bin/env", "git", "init", "-q", null },
        &.{ "/usr/bin/env", "git", "add", "seed", null },
        &.{ "/usr/bin/env", "git", "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgSign=false", "commit", "-qm", "fixture", null },
    };
    for (commands) |command| {
        const captured = try @import("platform").process.capture(command, arena, .{ .cwd = ws.root, .timeout_ms = 30_000, .max_bytes = 4096 });
        try std.testing.expectEqual(@as(i32, 0), captured.exit_code);
    }
    const remove = try toolReply(arena, &.{
        .{ .name = "EnterWorktree", .input = "{\"name\":\"removal\"}" },
        .{ .name = "ExitWorktree", .input = "{\"action\":\"remove\"}" },
        .{ .name = "Bash", .input = "{\"command\":\"pwd > after-remove-cwd.txt\"}" },
    });
    var server = try harness.MockServer.startCassette(&.{ enter, REPLY_SSE, other, REPLY_SSE, leave, REPLY_SSE, remove, REPLY_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const builtins = [_]wire.BytesViewV1{ sdk.bytesView("Read"), sdk.bytesView("Write"), sdk.bytesView("Bash"), sdk.bytesView("EnterWorktree"), sdk.bytesView("ExitWorktree") };
    var rt: ConfiguredRuntime = undefined;
    try rt.create(&ws, &builtins);
    defer rt.destroy();
    var first: ?*wire.SessionHandle = null;
    try openConfiguredSession(&rt, &ws, url, &builtins, &first);
    defer _ = rt.api.session().destroy()(first, &rt.diagnostic);
    var second: ?*wire.SessionHandle = null;
    try openConfiguredSession(&rt, &ws, url, &builtins, &second);
    defer _ = rt.api.session().destroy()(second, &rt.diagnostic);
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 3;
    var result = std.mem.zeroes(wire.RunResultV1);
    const handles = [_]?*wire.SessionHandle{ first, second, first, first };
    for (handles, 1..) |session, run_id| {
        try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(session, run_id, sdk.bytesView(PROMPT), &options, &result, &rt.diagnostic));
        var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
        try std.testing.expectEqualStrings(ws.root, pfs.getCwd(&cwd_buffer) orelse return error.NoCwd);
    }
    for ([_][]const u8{ "checkout/inside.txt", "other.txt", "back.txt" }) |path| {
        const contents = try ws.tmp.dir.readFileAlloc(std.testing.io, path, arena, .limited(1024));
        try std.testing.expect(contents.len != 0);
    }
    for ([_][]const u8{ "inside.txt", "checkout/other.txt", "checkout/back.txt" }) |path|
        try std.testing.expectError(error.FileNotFound, ws.tmp.dir.openFile(std.testing.io, path, .{}));
    const final_request = (server.requestAt(4) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(std.mem.indexOf(u8, final_request, "/checkout") != null);
    for ([_][]const u8{ "shell-cwd.txt", "after-remove-cwd.txt" }) |path| {
        const contents = try ws.tmp.dir.readFileAlloc(std.testing.io, path, arena, .limited(4096));
        try std.testing.expectEqualStrings(ws.root, std.mem.trim(u8, contents, "\r\n"));
    }
    const inside_cwd = try ws.tmp.dir.readFileAlloc(std.testing.io, "checkout/shell-cwd.txt", arena, .limited(4096));
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ ws.root, "checkout" }), std.mem.trim(u8, inside_cwd, "\r\n"));
    try std.testing.expectError(error.FileNotFound, ws.tmp.dir.openDir(std.testing.io, ".metacodes/worktrees/removal", .{}));
}

test "L2 ABI registry coverage: every registered CLI builtin is admitted through the public Runtime API" {
    const a = std.testing.allocator;
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    defer abi.runtime_settings.resetForTest();
    var names: std.ArrayList(wire.BytesViewV1) = .empty;
    defer names.deinit(a);
    var selected: std.ArrayList(wire.BytesViewV1) = .empty;
    defer selected.deinit(a);
    for (@import("metacodes-internal").tools_root.registry) |entry| {
        if (!entry.registered()) continue;
        try selected.append(a, sdk.bytesView(entry.name));
        if (@import("metacodes-internal").core.agent_session.isTeamBuiltin(entry.name)) continue;
        try names.append(a, sdk.bytesView(entry.name));
    }
    const raw_api = abi.metask_agentcore_get_api(wire.ABI_VERSION_V1) orelse return error.MissingApi;
    const api = try sdk.Api.validate(@ptrCast(@alignCast(raw_api)));
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&diagnostic);
    var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
    settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
    settings.state_dir = sdk.bytesView(ws.state);
    var config = std.mem.zeroes(wire.RuntimeConfigV1);
    config.struct_size = @sizeOf(wire.RuntimeConfigV1);
    config.builtin_tools = names.items.ptr;
    config.builtin_tool_count = names.items.len;
    config.preview = wire.PREVIEW_ALL;
    config.enable_teams = 1;
    config.settings = &settings;
    var runtime: ?*wire.RuntimeHandle = null;
    const status = api.runtime().create()(&config, null, &runtime, &diagnostic);
    if (status != wire.STATUS_OK) std.debug.print("registry admission refused: {s}\n", .{if (diagnostic.ptr) |p| p[0..diagnostic.len] else ""});
    try std.testing.expectEqual(wire.STATUS_OK, status);
    var rt = ConfiguredRuntime{ .api = api, .runtime = runtime };
    var session: ?*wire.SessionHandle = null;
    try openConfiguredSession(&rt, &ws, "http://127.0.0.1:1", selected.items, &session);
    try std.testing.expectEqual(wire.STATUS_OK, api.session().destroy()(session, &diagnostic));
    try std.testing.expectEqual(wire.STATUS_OK, api.runtime().destroy()(runtime, &diagnostic));
}

const Checkpoint = struct {
    bytes: std.ArrayList(u8) = .empty,
    offset: usize = 0,

    fn write(raw: ?*anyopaque, chunk: wire.BytesViewV1) callconv(.c) u32 {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        const data = sdk.borrowedBytes(chunk) catch return wire.CHECKPOINT_IO_FATAL;
        self.bytes.appendSlice(std.heap.c_allocator, data) catch return wire.CHECKPOINT_IO_FATAL;
        return wire.CHECKPOINT_IO_OK;
    }

    fn read(raw: ?*anyopaque, destination: ?[*]u8, capacity: u64, out_len: ?*u64) callconv(.c) u32 {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        const len = @min(capacity, self.bytes.items.len - self.offset);
        if (len != 0) @memcpy(destination.?[0..len], self.bytes.items[self.offset..][0..len]);
        self.offset += len;
        out_len.?.* = len;
        return wire.CHECKPOINT_IO_OK;
    }
};

test "L2 configured MCP: reconnect reuses unchanged connections and invalidates grants when the command changes, including restore" {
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
    const config = try std.fmt.allocPrint(arena, "{{\"mcpServers\":{{\"many\":{{\"command\":\"{s}\"}}}}}}", .{mock});
    try ws.write(".metacodes/config.json", config);
    var server = try harness.MockServer.startCassette(&.{ ECHO_SSE, REPLY_SSE, ECHO_SSE, REPLY_SSE, ECHO_SSE, REPLY_SSE, ECHO_SSE, REPLY_SSE, ECHO_SSE, REPLY_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const builtins = [_]wire.BytesViewV1{sdk.bytesView("Read")};
    var rt: ConfiguredRuntime = undefined;
    try rt.create(&ws, &builtins);
    defer rt.destroy();
    const Probe = struct {
        asks: usize = 0,
        fn ui(raw: ?*anyopaque, _: ?*const wire.RunContextV1, encoded: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const data = sdk.borrowedBytes(encoded) catch return wire.UI_FATAL;
            const request = sdk.decodeUiRequest(std.heap.c_allocator, data) catch return wire.UI_FATAL;
            defer request.deinit();
            const permission = switch (request.value) {
                .permission => |value| value,
                else => return wire.UI_FATAL,
            };
            if (permission.tool.namespace != .mcp) return wire.UI_FATAL;
            const candidate = permission.candidate orelse return wire.UI_FATAL;
            const answer = sdk.encodeUiResponse(std.heap.c_allocator, request.value, .{ .permission = .{
                .permission = .allow_session,
                .request_id = permission.request_id,
                .policy_generation = permission.policy_generation,
                .rule_id = candidate.rule_id,
            } }) catch return wire.UI_FATAL;
            out.?.* = .{ .ptr = answer.ptr, .len = answer.len };
            self.asks += 1;
            return wire.UI_ANSWERED;
        }
        fn release(_: ?*anyopaque, out: ?*wire.OwnedBytesV1) callconv(.c) void {
            if (out) |value| if (value.ptr) |ptr| {
                std.heap.c_allocator.free(ptr[0..value.len]);
                value.* = std.mem.zeroes(wire.OwnedBytesV1);
            };
        }
    };
    var probe = Probe{};
    var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
    callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
    callbacks.ctx = &probe;
    callbacks.on_event = acceptEvent;
    callbacks.on_ui_request = Probe.ui;
    callbacks.release_response = Probe.release;
    rt.callbacks = callbacks;
    var session: ?*wire.SessionHandle = null;
    try openConfiguredSession(&rt, &ws, url, &builtins, &session);
    defer if (session) |handle| {
        _ = rt.api.session().destroy()(handle, &rt.diagnostic);
    };
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().updatePermissionMode()(session, wire.PERMISSION_DEFAULT, &rt.diagnostic));
    var out = std.mem.zeroes(wire.OwnedBytesV1);
    defer rt.api.bufferRelease()(&out);
    const connect = try std.fmt.allocPrint(arena, "{{\"workspace_root\":\"{s}\"}}", .{ws.root});
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.mcp().connectConfigured()(rt.runtime, sdk.bytesView(connect), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().setRunPolicy()(session, sdk.bytesView("{\"configured_mcp\":true}"), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 3;
    var result = std.mem.zeroes(wire.RunResultV1);
    for (1..4) |run_id| {
        if (run_id == 3) {
            try std.testing.expectEqual(wire.STATUS_OK, rt.api.mcp().connectConfigured()(rt.runtime, sdk.bytesView(connect), &out, &rt.diagnostic));
            rt.api.bufferRelease()(&out);
        }
        try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(session, run_id, sdk.bytesView(PROMPT), &options, &result, &rt.diagnostic));
        try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
        try std.testing.expectEqual(@as(usize, 1), probe.asks);
    }
    var checkpoint = Checkpoint{};
    defer checkpoint.bytes.deinit(std.heap.c_allocator);
    var sink = std.mem.zeroes(wire.CheckpointSinkV1);
    sink.struct_size = @sizeOf(wire.CheckpointSinkV1);
    sink.ctx = &checkpoint;
    sink.write = Checkpoint.write;
    var export_config = std.mem.zeroes(wire.CheckpointExportConfigV1);
    export_config.struct_size = @sizeOf(wire.CheckpointExportConfigV1);
    var limits = std.mem.zeroes(wire.CheckpointLimitsV1);
    limits.struct_size = @sizeOf(wire.CheckpointLimitsV1);
    limits.hard_bytes = 16 * 1024 * 1024;
    limits.max_section_bytes = 8 * 1024 * 1024;
    limits.max_string_bytes = 1024 * 1024;
    limits.max_messages = 1024;
    limits.max_blocks_per_message = 64;
    limits.chunk_bytes = 4096;
    export_config.limits = &limits;
    export_config.sink = &sink;
    var exported = std.mem.zeroes(wire.CheckpointExportResultV1);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().exportCheckpoint()(session, &export_config, &exported, &rt.diagnostic));
    const replacement = try std.fmt.allocPrint(arena, "{{\"mcpServers\":{{\"many\":{{\"command\":\"{s}\",\"args\":[\"--extra-tools\",\"1\"]}}}}}}", .{mock});
    try ws.write(".metacodes/config.json", replacement);
    const targeted = try std.fmt.allocPrint(arena, "{{\"workspace_root\":\"{s}\",\"server\":\"many\"}}", .{ws.root});
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.mcp().connectConfigured()(rt.runtime, sdk.bytesView(targeted), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(session, 4, sdk.bytesView(PROMPT), &options, &result, &rt.diagnostic));
    try std.testing.expectEqual(@as(usize, 2), probe.asks);
    try std.testing.expect(std.mem.indexOf(u8, (server.requestAt(6) orelse return error.NoRequestCaptured).body(), "mcp__many__extra_00") != null);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().destroy()(session, &rt.diagnostic));
    session = null;
    var source = std.mem.zeroes(wire.CheckpointSourceV1);
    source.struct_size = @sizeOf(wire.CheckpointSourceV1);
    source.ctx = &checkpoint;
    source.read = Checkpoint.read;
    var host = std.mem.zeroes(wire.SessionHostConfigV1);
    host.struct_size = @sizeOf(wire.SessionHostConfigV1);
    host.provider_kind_code = wire.PROVIDER_ANTHROPIC;
    host.permission_mode_code = wire.PERMISSION_DEFAULT;
    host.shell_policy_code = wire.SHELL_UNRESTRICTED;
    host.api_key = sdk.bytesView("test-key");
    host.base_url = sdk.bytesView(url);
    host.workspace_root = sdk.bytesView(ws.root);
    host.workspace_home = sdk.bytesView(ws.root);
    host.allowed_tools = &builtins;
    host.allowed_tool_count = builtins.len;
    var restore = std.mem.zeroes(wire.SessionRestoreConfigV1);
    restore.struct_size = @sizeOf(wire.SessionRestoreConfigV1);
    restore.host = &host;
    restore.source = &source;
    restore.limits = &limits;
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().restore()(rt.runtime, &restore, &callbacks, &session, &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().setRunPolicy()(session, sdk.bytesView("{\"configured_mcp\":true}"), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(session, 4, sdk.bytesView(PROMPT), &options, &result, &rt.diagnostic));
    try std.testing.expectEqual(@as(usize, 3), probe.asks);
}

test "L2 configured MCP: publishing a reconnect during a Run preserves that Run and the prompt baseline" {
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
    const replacement = try std.fmt.allocPrint(arena, "{{\"mcpServers\":{{\"many\":{{\"command\":\"{s}\",\"args\":[\"--extra-tools\",\"32\"]}}}}}}", .{mock});
    var server = try harness.MockServer.startCassette(&.{ ECHO_SSE, REPLY_SSE, REPLY_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const builtins = [_]wire.BytesViewV1{ sdk.bytesView("Read"), sdk.bytesView("ToolSearch"), sdk.bytesView("CallTool") };
    var rt: ConfiguredRuntime = undefined;
    try rt.create(&ws, &builtins);
    defer rt.destroy();
    const connect = try std.fmt.allocPrint(arena, "{{\"workspace_root\":\"{s}\"}}", .{ws.root});
    const Probe = struct {
        runtime: *ConfiguredRuntime,
        workspace: *Workspace,
        replacement: []const u8,
        connect: []const u8,
        published: bool = false,
        fn event(raw: ?*anyopaque, _: ?*const wire.RunContextV1, event_json: wire.BytesViewV1) callconv(.c) u32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const bytes = sdk.borrowedBytes(event_json) catch return wire.EVENT_FATAL;
            if (self.published or std.mem.indexOf(u8, bytes, "\"tool_start\":") == null) return wire.EVENT_CONTINUE;
            self.workspace.write(".metacodes/config.json", self.replacement) catch return wire.EVENT_FATAL;
            var out = std.mem.zeroes(wire.OwnedBytesV1);
            defer self.runtime.api.bufferRelease()(&out);
            var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
            defer self.runtime.api.bufferRelease()(&diagnostic);
            if (self.runtime.api.mcp().connectConfigured()(self.runtime.runtime, sdk.bytesView(self.connect), &out, &diagnostic) != wire.STATUS_OK) return wire.EVENT_FATAL;
            self.runtime.api.bufferRelease()(&out);
            const time = @import("metacodes-base").util.time;
            const deadline = time.nowMs() + 10_000;
            while (time.nowMs() < deadline) {
                if (self.runtime.api.mcp().describe()(self.runtime.runtime, &out, &diagnostic) != wire.STATUS_OK) return wire.EVENT_FATAL;
                const description = sdk.borrowedBytes(.{ .ptr = out.ptr, .len = out.len }) catch return wire.EVENT_FATAL;
                const ready = std.mem.indexOf(u8, description, "\"state\":\"ready\"") != null;
                self.runtime.api.bufferRelease()(&out);
                if (ready) {
                    self.published = true;
                    return wire.EVENT_CONTINUE;
                }
                @import("platform").sync.sleepMs(5);
            }
            return wire.EVENT_FATAL;
        }
    };
    var probe = Probe{ .runtime = &rt, .workspace = &ws, .replacement = replacement, .connect = connect };
    var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
    callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
    callbacks.ctx = &probe;
    callbacks.on_event = Probe.event;
    rt.callbacks = callbacks;
    var session: ?*wire.SessionHandle = null;
    try openConfiguredSession(&rt, &ws, url, &builtins, &session);
    defer _ = rt.api.session().destroy()(session, &rt.diagnostic);
    var out = std.mem.zeroes(wire.OwnedBytesV1);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.mcp().connectConfigured()(rt.runtime, sdk.bytesView(connect), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().setRunPolicy()(session, sdk.bytesView("{\"configured_mcp\":true,\"defer_mcp_tools\":true}"), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 3;
    var result = std.mem.zeroes(wire.RunResultV1);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(session, 1, sdk.bytesView(PROMPT), &options, &result, &rt.diagnostic));
    try std.testing.expect(probe.published);
    try std.testing.expect(std.mem.indexOf(u8, (server.requestAt(1) orelse return error.NoRequestCaptured).body(), "configured-echo") != null);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(session, 2, sdk.bytesView(PROMPT), &options, &result, &rt.diagnostic));
    const first = (server.requestAt(0) orelse return error.NoRequestCaptured).body();
    const next = (server.requestAt(2) orelse return error.NoRequestCaptured).body();
    const first_parts = try parts(arena, first);
    const next_parts = try parts(arena, next);
    try std.testing.expectEqualStrings(first_parts[0], next_parts[0]);
    try std.testing.expect(std.mem.indexOf(u8, next, "'many' connected (41 tools).") != null);
    try std.testing.expect(std.mem.indexOf(u8, next, "mcp__many__extra_31") != null);
    try std.testing.expect(std.mem.indexOf(u8, next_parts[1], "mcp__many__extra_31") == null);
}

test "L2 configured MCP: a background agent retains its connection after the parent Run and reconnect finish" {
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
    const marker = try arena.dupeZ(u8, try std.fs.path.join(arena, &.{ ws.root, "pending-call" }));
    const config = try std.fmt.allocPrint(arena, "{{\"mcpServers\":{{\"many\":{{\"command\":\"{s}\",\"args\":[\"--call-marker\",\"{s}\"],\"tool_timeout_ms\":20000}}}}}}", .{ mock, marker });
    try ws.write(".metacodes/config.json", config);
    const replacement = try std.fmt.allocPrint(arena, "{{\"mcpServers\":{{\"many\":{{\"command\":\"{s}\"}}}}}}", .{mock});
    try ws.write(".agents/skills/background-bound/SKILL.md", "---\nname: background-bound\ndescription: Restrict the background agent\nallowed-tools: [Agent, mcp__many__hang]\n---\nOnly make the pending hang call.\n");
    const activate = try toolReply(arena, &.{.{ .name = "Skill", .input = "{\"name\":\"background-bound\"}" }});
    const launch = try toolReply(arena, &.{.{ .name = "Agent", .input = "{\"prompt\":\"make the pending MCP call\",\"run_in_background\":true,\"max_turns\":2}" }});
    const hang = try toolReply(arena, &.{ .{ .name = "mcp__many__echo", .input = "{\"message\":\"must not reach the server\"}" }, .{ .name = "mcp__many__hang", .input = "{}" } });
    var server = try harness.MockServer.startCassette(&.{ activate, launch, hang, REPLY_SSE, REPLY_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const builtins = [_]wire.BytesViewV1{ sdk.bytesView("Read"), sdk.bytesView("Agent") };
    var rt: ConfiguredRuntime = undefined;
    try rt.create(&ws, &builtins);
    defer rt.destroy();
    const connect = try std.fmt.allocPrint(arena, "{{\"workspace_root\":\"{s}\"}}", .{ws.root});
    const Probe = struct {
        runtime: *ConfiguredRuntime,
        workspace: *Workspace,
        marker: [:0]const u8,
        replacement: []const u8,
        connect: []const u8,
        published: bool = false,
        fn event(raw: ?*anyopaque, _: ?*const wire.RunContextV1, event_json: wire.BytesViewV1) callconv(.c) u32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const bytes = sdk.borrowedBytes(event_json) catch return wire.EVENT_FATAL;
            if (self.published or std.mem.indexOf(u8, bytes, "\"tool_result\":") == null or std.mem.indexOf(u8, bytes, "\"name\":\"Agent\"") == null) return wire.EVENT_CONTINUE;
            const time = @import("metacodes-base").util.time;
            const deadline = time.nowMs() + 10_000;
            while (!pfs.exists(self.marker.ptr)) {
                if (time.nowMs() >= deadline) return wire.EVENT_FATAL;
                @import("platform").sync.sleepMs(5);
            }
            self.workspace.write(".metacodes/config.json", self.replacement) catch return wire.EVENT_FATAL;
            var out = std.mem.zeroes(wire.OwnedBytesV1);
            defer self.runtime.api.bufferRelease()(&out);
            var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
            defer self.runtime.api.bufferRelease()(&diagnostic);
            if (self.runtime.api.mcp().connectConfigured()(self.runtime.runtime, sdk.bytesView(self.connect), &out, &diagnostic) != wire.STATUS_OK) return wire.EVENT_FATAL;
            self.runtime.api.bufferRelease()(&out);
            while (time.nowMs() < deadline) {
                if (self.runtime.api.mcp().describe()(self.runtime.runtime, &out, &diagnostic) != wire.STATUS_OK) return wire.EVENT_FATAL;
                const description = sdk.borrowedBytes(.{ .ptr = out.ptr, .len = out.len }) catch return wire.EVENT_FATAL;
                const ready = std.mem.indexOf(u8, description, "\"state\":\"ready\"") != null;
                self.runtime.api.bufferRelease()(&out);
                if (ready) {
                    self.published = true;
                    return wire.EVENT_CONTINUE;
                }
                @import("platform").sync.sleepMs(5);
            }
            return wire.EVENT_FATAL;
        }
    };
    var probe = Probe{ .runtime = &rt, .workspace = &ws, .marker = marker, .replacement = replacement, .connect = connect };
    var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
    callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
    callbacks.ctx = &probe;
    callbacks.on_event = Probe.event;
    rt.callbacks = callbacks;
    var session: ?*wire.SessionHandle = null;
    try openConfiguredSession(&rt, &ws, url, &builtins, &session);
    defer _ = rt.api.session().destroy()(session, &rt.diagnostic);
    var query = std.mem.zeroes(wire.SkillCatalogQueryV1);
    query.struct_size = @sizeOf(wire.SkillCatalogQueryV1);
    query.workspace_root = sdk.bytesView(ws.root);
    query.workspace_home = sdk.bytesView(ws.root);
    query.workspace_epoch = sdk.bytesView("background");
    var catalog: ?*wire.SkillCatalogHandle = null;
    var descriptor = std.mem.zeroes(wire.OwnedBytesV1);
    defer rt.api.bufferRelease()(&descriptor);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.skill().resolveCatalog()(rt.runtime, &query, &catalog, &descriptor, &rt.diagnostic));
    defer _ = rt.api.skill().releaseCatalog()(catalog, &rt.diagnostic);
    var decoded = try sdk.decodeSkillCatalog(arena, descriptor.ptr.?[0..descriptor.len]);
    defer decoded.deinit();
    const grants = try arena.alloc(wire.BytesViewV1, decoded.value.skills.len);
    for (decoded.value.skills, grants) |skill, *grant| grant.* = sdk.bytesView(skill.skill_id);
    var skill_policy = std.mem.zeroes(wire.SkillPolicyV1);
    skill_policy.struct_size = @sizeOf(wire.SkillPolicyV1);
    skill_policy.granted_skill_ids = grants.ptr;
    skill_policy.granted_skill_id_count = grants.len;
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.skill().bindPolicy()(session, catalog, &skill_policy, &rt.diagnostic));
    const allow = [_]wire.BytesViewV1{ sdk.bytesView("Agent"), sdk.bytesView("mcp__many") };
    var rules = std.mem.zeroes(wire.PermissionRuleSetV1);
    rules.struct_size = @sizeOf(wire.PermissionRuleSetV1);
    rules.allow = &allow;
    rules.allow_count = allow.len;
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().updatePermissionRules()(session, &rules, &rt.diagnostic));
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().updatePermissionMode()(session, wire.PERMISSION_DEFAULT, &rt.diagnostic));
    var out = std.mem.zeroes(wire.OwnedBytesV1);
    defer rt.api.bufferRelease()(&out);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.mcp().connectConfigured()(rt.runtime, sdk.bytesView(connect), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().setRunPolicy()(session, sdk.bytesView("{\"configured_mcp\":true}"), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 3;
    var result = std.mem.zeroes(wire.RunResultV1);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(session, 1, sdk.bytesView(PROMPT), &options, &result, &rt.diagnostic));
    try std.testing.expect(probe.published);
    try std.testing.expect(std.mem.indexOf(u8, (server.requestAt(1) orelse return error.NoRequestCaptured).body(), "Only make the pending hang call.") != null);
    const calls = try ws.tmp.dir.readFileAlloc(std.testing.io, "pending-call", arena, .limited(1024));
    try std.testing.expectEqualStrings("hang\n", calls);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.jobs().list()(session, sdk.bytesView("{}"), &out, &rt.diagnostic));
    const listed = try rt.json(arena, &out);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, listed, .{});
    const agents = parsed.object.get("agent").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), agents.len);
    try std.testing.expectEqualStrings("running", agents[0].object.get("status").?.string);
    const cancel = try std.fmt.allocPrint(arena, "{{\"kind\":\"agent\",\"id\":\"{s}\"}}", .{agents[0].object.get("id").?.string});
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.jobs().cancel()(session, sdk.bytesView(cancel), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
}

test "L2 configured MCP: reconnect preserves the original resident tools when the catalog grows beyond thirty" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const mock = try std.fs.path.join(arena, &.{ pfs.getCwd(&cwd_buffer) orelse return error.NoCwd, MOCK_MCP });
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    defer abi.runtime_settings.resetForTest();
    const initial = try std.fmt.allocPrint(arena, "{{\"mcpServers\":{{\"many\":{{\"command\":\"{s}\"}}}}}}", .{mock});
    const replacement = try std.fmt.allocPrint(arena, "{{\"mcpServers\":{{\"many\":{{\"command\":\"{s}\",\"args\":[\"--extra-tools\",\"31\"]}}}}}}", .{mock});
    try ws.write(".metacodes/config.json", initial);
    var server = try harness.MockServer.startCassette(&.{ REPLY_SSE, REPLY_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const builtins = [_]wire.BytesViewV1{ sdk.bytesView("Read"), sdk.bytesView("ToolSearch"), sdk.bytesView("CallTool") };
    var rt: ConfiguredRuntime = undefined;
    try rt.create(&ws, &builtins);
    defer rt.destroy();
    var session: ?*wire.SessionHandle = null;
    try openConfiguredSession(&rt, &ws, url, &builtins, &session);
    defer _ = rt.api.session().destroy()(session, &rt.diagnostic);
    const connect = try std.fmt.allocPrint(arena, "{{\"workspace_root\":\"{s}\"}}", .{ws.root});
    var out = std.mem.zeroes(wire.OwnedBytesV1);
    defer rt.api.bufferRelease()(&out);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.mcp().connectConfigured()(rt.runtime, sdk.bytesView(connect), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().setRunPolicy()(session, sdk.bytesView("{\"configured_mcp\":true,\"defer_mcp_tools\":true}"), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 1;
    var result = std.mem.zeroes(wire.RunResultV1);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(session, 1, sdk.bytesView(PROMPT), &options, &result, &rt.diagnostic));
    try ws.write(".metacodes/config.json", replacement);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.mcp().connectConfigured()(rt.runtime, sdk.bytesView(connect), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(session, 2, sdk.bytesView(PROMPT), &options, &result, &rt.diagnostic));
    const first = try parts(arena, (server.requestAt(0) orelse return error.NoRequestCaptured).body());
    const next = try parts(arena, (server.requestAt(1) orelse return error.NoRequestCaptured).body());
    try std.testing.expect(std.mem.indexOf(u8, first[1], "mcp__many__echo") != null);
    try std.testing.expectEqualStrings(first[0], next[0]);
    try std.testing.expectEqualStrings(first[1], next[1]);
}

const AutoFixture = struct {
    arena: std.mem.Allocator,
    ws: *Workspace,
    rt: *ConfiguredRuntime,
    project: Workspace,
    session: ?*wire.SessionHandle = null,
    next_run: u64 = 1,

    fn init(self: *AutoFixture, arena: std.mem.Allocator, ws: *Workspace, rt: *ConfiguredRuntime, url: []const u8, builtins: []const wire.BytesViewV1) !void {
        try ws.tmp.dir.createDirPath(std.testing.io, "project");
        self.* = .{ .arena = arena, .ws = ws, .rt = rt, .project = ws.* };
        self.project.root = try std.fs.path.join(arena, &.{ ws.root, "project" });
        try openConfiguredSession(rt, &self.project, url, builtins, &self.session);
    }

    fn deinit(self: *AutoFixture) void {
        if (self.session) |handle| _ = self.rt.api.session().destroy()(handle, &self.rt.diagnostic);
    }

    fn auto(self: *AutoFixture, extra_dirs: []const []const u8) ![]u8 {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        const status = try self.autoStatus(extra_dirs, &out);
        if (status != wire.STATUS_OK) std.debug.print("auto refused: {s}\n", .{if (self.rt.diagnostic.ptr) |p| p[0..self.rt.diagnostic.len] else ""});
        try std.testing.expectEqual(wire.STATUS_OK, status);
        return self.rt.json(self.arena, &out);
    }

    fn autoStatus(self: *AutoFixture, extra_dirs: []const []const u8, out: *wire.OwnedBytesV1) !u32 {
        const request = try std.json.Stringify.valueAlloc(self.arena, .{
            .workspace_root = self.project.root,
            .mode = "auto",
            .additional_directories = extra_dirs,
            .reconnect_command = "/mcp reconnect",
        }, .{});
        return self.rt.api.mcp().connectConfigured()(self.rt.runtime, sdk.bytesView(request), out, &self.rt.diagnostic);
    }

    fn enable(self: *AutoFixture) !void {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        try std.testing.expectEqual(wire.STATUS_OK, self.rt.api.sessionControl().setRunPolicy()(self.session, sdk.bytesView("{\"configured_mcp\":true}"), &out, &self.rt.diagnostic));
        self.rt.api.bufferRelease()(&out);
    }

    fn run(self: *AutoFixture) !void {
        var options = std.mem.zeroes(wire.RunOptionsV1);
        options.struct_size = @sizeOf(wire.RunOptionsV1);
        options.max_turns = 3;
        var result = std.mem.zeroes(wire.RunResultV1);
        try std.testing.expectEqual(wire.STATUS_OK, self.rt.api.session().runText(self.session, self.next_run, sdk.bytesView(PROMPT), &options, &result, &self.rt.diagnostic));
        try std.testing.expectEqual(wire.STOP_END_TURN, result.stop_reason_code);
        self.next_run += 1;
    }

    fn serverState(self: *AutoFixture, name: []const u8) ![]const u8 {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        try std.testing.expectEqual(wire.STATUS_OK, self.rt.api.mcp().describe()(self.rt.runtime, &out, &self.rt.diagnostic));
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, try self.rt.json(self.arena, &out), .{});
        for (parsed.object.get("configured").?.object.get("servers").?.array.items) |entry| {
            if (std.mem.eql(u8, entry.object.get("name").?.string, name)) return entry.object.get("state").?.string;
        }
        return error.ServerNotListed;
    }
};

fn pidServer(arena: std.mem.Allocator, ws: *Workspace, mock: []const u8, name: []const u8, extra_args: []const u8) ![]u8 {
    return std.fmt.allocPrint(arena, "\"{s}\":{{\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo $$ >> '{s}/{s}.pids'; exec '{s}'{s}\"]}}", .{ name, ws.root, name, mock, extra_args });
}

fn pids(arena: std.mem.Allocator, ws: *Workspace, name: []const u8) ![]i32 {
    const path = try std.fmt.allocPrint(arena, "{s}.pids", .{name});
    const bytes = ws.tmp.dir.readFileAlloc(std.testing.io, path, arena, .limited(4096)) catch return &.{};
    var list: std.ArrayList(i32) = .empty;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| try list.append(arena, try std.fmt.parseInt(i32, line, 10));
    return list.items;
}

fn writeServers(ws: *Workspace, arena: std.mem.Allocator, entries: []const []const u8) !void {
    try ws.write(".metacodes/config.json", try std.fmt.allocPrint(arena, "{{\"mcpServers\":{{{s}}}}}", .{try std.mem.join(arena, ",", entries)}));
}

fn requestPart(server: *harness.MockServer, index: usize, key: []const u8) ![]const u8 {
    return (server.requestAt(index) orelse return error.NoRequestCaptured).jsonField(key) orelse error.MissingField;
}

fn has(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "L2 configured MCP auto: an unchanged configuration does nothing; an outside server connects, an inside one waits, an inside change keeps the process, a removed one is reaped, each said to the model at the next Run" {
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
    const keep = try pidServer(arena, &ws, mock, "keep", "");
    try writeServers(&ws, arena, &.{keep});
    var server = try harness.MockServer.startCassette(&.{ REPLY_SSE, REPLY_SSE, REPLY_SSE, REPLY_SSE, REPLY_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const builtins = [_]wire.BytesViewV1{sdk.bytesView("Read")};
    var rt: ConfiguredRuntime = undefined;
    try rt.create(&ws, &builtins);
    defer rt.destroy();
    var fx: AutoFixture = undefined;
    try fx.init(arena, &ws, &rt, url, &builtins);
    defer fx.deinit();

    _ = try fx.auto(&.{});
    try fx.enable();
    try fx.run();
    try std.testing.expect(has(try requestPart(server, 0, "tools"), "\"name\":\"mcp__keep__echo\""));

    const unchanged = try fx.auto(&.{});
    try std.testing.expect(has(unchanged, "\"state\":\"ready\""));
    try fx.run();
    try std.testing.expectEqualStrings(try requestPart(server, 0, "system"), try requestPart(server, 1, "system"));
    try std.testing.expectEqualStrings(try requestPart(server, 0, "tools"), try requestPart(server, 1, "tools"));
    try std.testing.expectEqual(@as(usize, 1), (try pids(arena, &ws, "keep")).len);

    const outside = try pidServer(arena, &ws, mock, "outside", "");
    try writeServers(&ws, arena, &.{ keep, outside });
    _ = try fx.auto(&.{});
    try fx.run();
    try std.testing.expect(has(try requestPart(server, 2, "tools"), "\"name\":\"mcp__outside__echo\""));
    try std.testing.expect(has((server.requestAt(2) orelse return error.NoRequestCaptured).body(), "'outside' connected ("));

    const changed_keep = try pidServer(arena, &ws, mock, "keep", " --extra-tools 1");
    const inside = try std.fmt.allocPrint(arena, "\"inside\":{{\"command\":\"{s}\"}}", .{mock});
    try writeServers(&ws, arena, &.{ changed_keep, outside, inside });
    const working = [_][]const u8{ws.root};
    _ = try fx.auto(&working);
    try fx.run();
    const held = (server.requestAt(3) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(!has(try requestPart(server, 3, "tools"), "mcp__inside__"));
    try std.testing.expect(has(held, "'inside' was added in"));
    try std.testing.expect(has(held, "so it was not connected automatically; the user loads it with `/mcp reconnect inside`."));
    try std.testing.expect(has(held, "'keep' was changed in"));
    try std.testing.expectEqualStrings("not_loaded", try fx.serverState("inside"));
    try std.testing.expectEqualStrings("connected", try fx.serverState("keep"));
    try std.testing.expectEqual(@as(usize, 1), (try pids(arena, &ws, "keep")).len);
    try std.testing.expect(!has(try requestPart(server, 3, "tools"), "mcp__keep__extra_00"));

    const outside_pid = (try pids(arena, &ws, "outside"))[0];
    try writeServers(&ws, arena, &.{ changed_keep, inside });
    _ = try fx.auto(&working);
    try fx.run();
    try std.testing.expect(has((server.requestAt(4) orelse return error.NoRequestCaptured).body(), "'outside' was removed from the configuration"));
    try std.testing.expect(!has(try requestPart(server, 4, "tools"), "mcp__outside__"));
    var waited: usize = 0;
    while (std.c.kill(outside_pid, @enumFromInt(0)) == 0 and waited < 300) : (waited += 1) @import("platform").sync.sleepMs(10);
    try std.testing.expect(std.c.kill(outside_pid, @enumFromInt(0)) != 0);
}

test "L2 configured MCP auto: a server that announces a new tool list is listed again over the same process and the next Run is told" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const grow = "tests/_harness/mock_mcp_grow_server.py";
    if (std.c.access(grow, 1) != 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const grow_path = try std.fs.path.join(arena, &.{ pfs.getCwd(&cwd_buffer) orelse return error.NoCwd, grow });
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    defer abi.runtime_settings.resetForTest();
    try writeServers(&ws, arena, &.{try pidServer(arena, &ws, grow_path, "g", "")});
    const call = try toolReply(arena, &.{.{ .name = "mcp__g__grow", .input = "{}" }});
    var server = try harness.MockServer.startCassette(&.{ call, REPLY_SSE, REPLY_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const builtins = [_]wire.BytesViewV1{sdk.bytesView("Read")};
    var rt: ConfiguredRuntime = undefined;
    try rt.create(&ws, &builtins);
    defer rt.destroy();
    var fx: AutoFixture = undefined;
    try fx.init(arena, &ws, &rt, url, &builtins);
    defer fx.deinit();

    _ = try fx.auto(&.{});
    try fx.enable();
    try fx.run();
    try std.testing.expect(!has(try requestPart(server, 1, "tools"), "mcp__g__grown"));
    var waited: usize = 0;
    while (waited < 300) : (waited += 1) {
        const started = try fx.auto(&.{});
        if (has(started, "\"state\":\"connecting\"") or has(try fx.auto(&.{}), "\"tool_count\":3")) break;
        @import("platform").sync.sleepMs(10);
    }
    try fx.run();
    const after = (server.requestAt(2) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(has(after, "'g' changed its tools."));
    try std.testing.expect(has(try requestPart(server, 2, "tools"), "\"name\":\"mcp__g__grown\""));
    try std.testing.expectEqual(@as(usize, 1), (try pids(arena, &ws, "g")).len);
}

test "L2 configured MCP auto: a server that announces a new tool list and never lists it settles at its startup timeout, keeps its tools and blocks no Run" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const grow = "tests/_harness/mock_mcp_grow_server.py";
    if (std.c.access(grow, 1) != 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const grow_path = try std.fs.path.join(arena, &.{ pfs.getCwd(&cwd_buffer) orelse return error.NoCwd, grow });
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    defer abi.runtime_settings.resetForTest();
    const startup_timeout_ms = 2_000;
    const entry = try pidServer(arena, &ws, grow_path, "g", " --stall-relist");
    try writeServers(&ws, arena, &.{try std.fmt.allocPrint(arena, "{s},\"startupTimeoutMs\":{d}}}", .{ entry[0 .. entry.len - 1], startup_timeout_ms })});
    const grow_call = try toolReply(arena, &.{.{ .name = "mcp__g__grow", .input = "{}" }});
    const echo_call = try toolReply(arena, &.{.{ .name = "mcp__g__echo", .input = "{\"message\":\"answered by the kept tools\"}" }});
    var server = try harness.MockServer.startCassette(&.{ grow_call, REPLY_SSE, echo_call, REPLY_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const builtins = [_]wire.BytesViewV1{sdk.bytesView("Read")};
    var rt: ConfiguredRuntime = undefined;
    try rt.create(&ws, &builtins);
    defer rt.destroy();
    var fx: AutoFixture = undefined;
    try fx.init(arena, &ws, &rt, url, &builtins);
    defer fx.deinit();

    _ = try fx.auto(&.{});
    try fx.enable();
    try fx.run();
    try std.testing.expect(has(try fx.auto(&.{}), "\"state\":\"connecting\""));
    const announced = @import("metacodes-base").util.time.nowMs();
    const settled = while (@import("metacodes-base").util.time.nowMs() - announced < startup_timeout_ms + 8_000) {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        const status = try fx.autoStatus(&.{}, &out);
        rt.api.bufferRelease()(&out);
        if (status == wire.STATUS_OK) break true;
        try std.testing.expectEqual(wire.STATUS_BUSY, status);
        @import("platform").sync.sleepMs(50);
    } else false;
    try std.testing.expect(settled);
    try fx.run();
    const told = (server.requestAt(2) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(has(told, "'g' announced changed tools but did not list them (McpRequestTimeout); its previous tools stay."));
    try std.testing.expect(has(try requestPart(server, 2, "tools"), "\"name\":\"mcp__g__echo\""));
    try std.testing.expect(!has(try requestPart(server, 2, "tools"), "mcp__g__grown"));
    const answered = (server.requestAt(3) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(has(answered, "\"tool_use_id\":\"call-0\""));
    try std.testing.expect(!has(answered, "\"is_error\":true"));
    try std.testing.expectEqual(@as(usize, 1), (try pids(arena, &ws, "g")).len);
}

test "L2 configured MCP auto: a legacy SSE server that never lists its announced tools and never answers the cancel POST settles at its startup timeout" {
    var mock = @import("mcp_reconnect_test.zig").AuthMock.start() orelse return error.SkipZigTest;
    var mock_running = true;
    defer if (mock_running) mock.stop();
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    defer abi.runtime_settings.resetForTest();
    const startup_timeout_ms = 2_000;
    try writeServers(&ws, arena, &.{try std.fmt.allocPrint(arena, "\"s\":{{\"type\":\"sse\",\"url\":\"http://127.0.0.1:{d}/sse-stall\",\"startupTimeoutMs\":{d}}}", .{ mock.port, startup_timeout_ms })});
    const grow_call = try toolReply(arena, &.{.{ .name = "mcp__s__grow", .input = "{}" }});
    const whoami_call = try toolReply(arena, &.{.{ .name = "mcp__s__whoami", .input = "{}" }});
    var server = try harness.MockServer.startCassette(&.{ grow_call, REPLY_SSE, whoami_call, REPLY_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const builtins = [_]wire.BytesViewV1{sdk.bytesView("Read")};
    var rt: ConfiguredRuntime = undefined;
    try rt.create(&ws, &builtins);
    defer rt.destroy();
    var fx: AutoFixture = undefined;
    try fx.init(arena, &ws, &rt, url, &builtins);
    defer fx.deinit();

    _ = try fx.auto(&.{});
    try fx.enable();
    try fx.run();
    try std.testing.expect(has(try fx.auto(&.{}), "\"state\":\"connecting\""));
    const announced = @import("metacodes-base").util.time.nowMs();
    const settled = while (@import("metacodes-base").util.time.nowMs() - announced < startup_timeout_ms + 8_000) {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        const status = try fx.autoStatus(&.{}, &out);
        rt.api.bufferRelease()(&out);
        if (status == wire.STATUS_OK) break true;
        try std.testing.expectEqual(wire.STATUS_BUSY, status);
        @import("platform").sync.sleepMs(50);
    } else false;
    if (!settled) {
        mock.stop();
        mock_running = false;
    }
    try std.testing.expect(settled);
    try fx.run();
    const told = (server.requestAt(2) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(has(told, "'s' announced changed tools but did not list them (McpRequestTimeout); its previous tools stay."));
    const answered = (server.requestAt(3) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(has(answered, "called:whoami"));
    try std.testing.expect(!has(answered, "\"is_error\":true"));
}

test "L2 configured MCP auto: a server that needed a login connects at the next auto call once the login is stored" {
    var mock = @import("mcp_reconnect_test.zig").AuthMock.start() orelse return error.SkipZigTest;
    defer mock.stop();
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    defer abi.runtime_settings.resetForTest();
    const server_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/oauth-mcp", .{mock.port});
    try writeServers(&ws, arena, &.{try std.fmt.allocPrint(arena, "\"authd\":{{\"type\":\"http\",\"url\":\"{s}\"}}", .{server_url})});
    var server = try harness.MockServer.startCassette(&.{ REPLY_SSE, REPLY_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const builtins = [_]wire.BytesViewV1{sdk.bytesView("Read")};
    var rt: ConfiguredRuntime = undefined;
    try rt.create(&ws, &builtins);
    defer rt.destroy();
    var fx: AutoFixture = undefined;
    try fx.init(arena, &ws, &rt, url, &builtins);
    defer fx.deinit();

    _ = try fx.auto(&.{});
    try fx.enable();
    try fx.run();
    try std.testing.expectEqualStrings("needs_auth", try fx.serverState("authd"));
    {
        const Browser = @import("mcp_reconnect_test.zig").Browser;
        var browser: Browser = .{};
        var result = @import("test_core").mcp_oauth.login(a, std.testing.io, ws.state, .{
            .name = "authd",
            .target = .{ .url = server_url, .wire = .streamable },
        }, .{ .open_browser = false, .open_url = browser.opener() }) catch |err| {
            browser.finish();
            return err;
        };
        browser.finish();
        result.deinit(a);
    }
    _ = try fx.auto(&.{});
    try fx.run();
    const body = (server.requestAt(1) orelse return error.NoRequestCaptured).body();
    try std.testing.expect(has(try requestPart(server, 1, "tools"), "mcp__authd__whoami"));
    try std.testing.expect(has(body, "'authd' connected ("));
    try std.testing.expectEqualStrings("connected", try fx.serverState("authd"));
}

test "L2 parity: the TUI's built-in tool list names the built-in tools the CLI App offers, in the order it offers them" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    const offered = try toolNames(arena, try cliRequest(arena));
    try std.testing.expectEqual(offered.len, cc.host_tools.builtin.len);
    for (offered, cc.host_tools.builtin) |name, entry| try std.testing.expectEqualStrings(name, entry);
}

const CREDENTIAL_SECRET = "SECRET123";
const CREDENTIAL_NOTE = "Output hidden: this command read a stored password.";

const CredentialHost = struct {
    requests: std.ArrayList([]u8) = .empty,
    events: std.Io.Writer.Allocating,

    fn init() CredentialHost {
        return .{ .events = .init(std.testing.allocator) };
    }

    fn deinit(self: *CredentialHost) void {
        for (self.requests.items) |request| std.testing.allocator.free(request);
        self.requests.deinit(std.testing.allocator);
        self.events.deinit();
    }

    fn callbacks(self: *CredentialHost) wire.SessionCallbacksV1 {
        var out = std.mem.zeroes(wire.SessionCallbacksV1);
        out.ctx = self;
        out.on_event = event;
        out.on_ui_request = ui;
        out.release_response = release;
        return out;
    }

    fn event(raw: ?*anyopaque, _: ?*const wire.RunContextV1, event_json: wire.BytesViewV1) callconv(.c) u32 {
        const self: *CredentialHost = @ptrCast(@alignCast(raw orelse return wire.EVENT_FATAL));
        const bytes = sdk.borrowedBytes(event_json) catch return wire.EVENT_FATAL;
        self.events.writer.writeAll(bytes) catch return wire.EVENT_FATAL;
        self.events.writer.writeByte('\n') catch return wire.EVENT_FATAL;
        return wire.EVENT_CONTINUE;
    }

    fn ui(raw: ?*anyopaque, _: ?*const wire.RunContextV1, request_json: wire.BytesViewV1, out_response: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const self: *CredentialHost = @ptrCast(@alignCast(raw orelse return wire.UI_FATAL));
        const bytes = sdk.borrowedBytes(request_json) catch return wire.UI_FATAL;
        const copy = std.testing.allocator.dupe(u8, bytes) catch return wire.UI_FATAL;
        self.requests.append(std.testing.allocator, copy) catch {
            std.testing.allocator.free(copy);
            return wire.UI_FATAL;
        };
        const parsed = sdk.decodeUiRequest(std.heap.c_allocator, bytes) catch return wire.UI_FATAL;
        defer parsed.deinit();
        const request = switch (parsed.value) {
            .permission => |value| value,
            else => return wire.UI_FATAL,
        };
        const response_json = sdk.encodeUiResponse(std.heap.c_allocator, parsed.value, .{ .permission = .{
            .permission = .allow_once,
            .request_id = request.request_id,
            .policy_generation = request.policy_generation,
        } }) catch return wire.UI_FATAL;
        const out = out_response orelse {
            std.heap.c_allocator.free(response_json);
            return wire.UI_FATAL;
        };
        out.* = .{ .ptr = response_json.ptr, .len = response_json.len };
        return wire.UI_ANSWERED;
    }

    fn release(_: ?*anyopaque, response: ?*wire.OwnedBytesV1) callconv(.c) void {
        const out = response orelse return;
        if (out.ptr) |ptr| std.heap.c_allocator.free(ptr[0..@intCast(out.len)]);
        out.* = .{ .ptr = null, .len = 0 };
    }

    fn requestAt(self: *CredentialHost, arena: std.mem.Allocator, index: usize) !std.json.ObjectMap {
        if (index >= self.requests.items.len) return error.MissingPermissionRequest;
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, self.requests.items[index], .{});
        return value.object;
    }
};

test "L2 revision 36 from the producer: a configured stdio MCP server's permission request names its server, and a full-access Bash call that writes a password to a file asks with reason credential_to_file while a read runs hidden" {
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
    try ws.write(".metacodes/config.json", try std.fmt.allocPrint(arena, "{{\"mcpServers\":{{\"plc\":{{\"command\":\"{s}\",\"args\":[]}}}}}}", .{mock}));
    try ws.write("bin/security", "#!/bin/sh\nprintf 'SECRET123\\n'\n");
    try ws.tmp.dir.createDirPath(std.testing.io, "out");
    const git = try @import("platform").process.capture(&.{ "/usr/bin/env", "git", "init", "-q", null }, arena, .{ .cwd = ws.root, .timeout_ms = 30_000, .max_bytes = 4096 });
    try std.testing.expectEqual(@as(i32, 0), git.exit_code);
    const security = try arena.dupeZ(u8, try std.fs.path.join(arena, &.{ ws.root, "bin", "security" }));
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(security.ptr, 0o755));
    const search_path = try arena.dupeZ(u8, try std.fmt.allocPrint(arena, "{s}/bin:/usr/bin:/bin", .{ws.root}));
    var path_guard = try EnvGuard.set("PATH", search_path.ptr);
    defer path_guard.restore();
    var capture_guard = try EnvGuard.set("OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT", "true");
    defer capture_guard.restore();
    var spans_guard = try EnvGuard.set("METACODES_SPANS", null);
    defer spans_guard.restore();

    const target = try std.fs.path.join(arena, &.{ ws.root, "out", "pw.txt" });
    const read_command = "security find-generic-password -s example -w";
    const write_command = try std.fmt.allocPrint(arena, "security find-generic-password -s example -w > {s}", .{target});
    const mcp_call = try toolReply(arena, &.{.{ .name = "mcp__plc__echo", .input = "{\"message\":\"ping\"}" }});
    const bash_calls = try toolReply(arena, &.{
        .{ .name = "Bash", .input = try std.json.Stringify.valueAlloc(arena, .{ .command = read_command }, .{}) },
        .{ .name = "Bash", .input = try std.json.Stringify.valueAlloc(arena, .{ .command = write_command }, .{}) },
    });
    var server = try harness.MockServer.startCassette(&.{ mcp_call, REPLY_SSE, bash_calls, REPLY_SSE }, 0);
    defer server.stop();
    const url = try server.urlOwned(arena);
    const builtins = [_]wire.BytesViewV1{ sdk.bytesView("Read"), sdk.bytesView("Bash") };
    var rt: ConfiguredRuntime = undefined;
    try rt.createWith(&ws, &builtins, wire.TELEMETRY_ON);
    defer rt.destroy();
    var host = CredentialHost.init();
    defer host.deinit();
    rt.callbacks = host.callbacks();

    var asking: ?*wire.SessionHandle = null;
    try openConfiguredSessionIn(&rt, &ws, url, &builtins, wire.PERMISSION_DEFAULT, 1, &asking);
    defer _ = rt.api.session().destroy()(asking, &rt.diagnostic);
    var full: ?*wire.SessionHandle = null;
    try openConfiguredSessionIn(&rt, &ws, url, &builtins, wire.PERMISSION_FULL_ACCESS, 1, &full);
    defer _ = rt.api.session().destroy()(full, &rt.diagnostic);

    var out = std.mem.zeroes(wire.OwnedBytesV1);
    const connect = try std.fmt.allocPrint(arena, "{{\"workspace_root\":\"{s}\"}}", .{ws.root});
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.mcp().connectConfigured()(rt.runtime, sdk.bytesView(connect), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.sessionControl().setRunPolicy()(asking, sdk.bytesView("{\"configured_mcp\":true}"), &out, &rt.diagnostic));
    rt.api.bufferRelease()(&out);

    var options = std.mem.zeroes(wire.RunOptionsV1);
    options.struct_size = @sizeOf(wire.RunOptionsV1);
    options.max_turns = 3;
    var result = std.mem.zeroes(wire.RunResultV1);
    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(asking, 1, sdk.bytesView("ping the server"), &options, &result, &rt.diagnostic));
    try std.testing.expectEqual(@as(usize, 1), host.requests.items.len);
    const mcp_request = try host.requestAt(arena, 0);
    const mcp_tool = mcp_request.get("tool").?.object;
    try std.testing.expectEqualStrings("mcp", mcp_tool.get("namespace").?.string);
    try std.testing.expectEqualStrings("echo", mcp_tool.get("name").?.string);
    try std.testing.expectEqualStrings("plc", mcp_tool.get("server").?.string);
    try std.testing.expect(mcp_request.get("reason") == null);
    const decoded_mcp = try sdk.decodeUiRequest(a, host.requests.items[0]);
    defer decoded_mcp.deinit();
    try std.testing.expectEqualStrings("plc", decoded_mcp.value.permission.tool.server.?);

    try std.testing.expectEqual(wire.STATUS_OK, rt.api.session().runText(full, 2, sdk.bytesView("read the password"), &options, &result, &rt.diagnostic));
    try std.testing.expectEqual(@as(usize, 2), host.requests.items.len);
    const bash_request = try host.requestAt(arena, 1);
    try std.testing.expectEqualStrings("builtin", bash_request.get("tool").?.object.get("namespace").?.string);
    try std.testing.expectEqualStrings("Bash", bash_request.get("tool").?.object.get("name").?.string);
    try std.testing.expect(bash_request.get("tool").?.object.get("server") == null);
    try std.testing.expectEqualStrings("credential_to_file", bash_request.get("reason").?.string);
    try std.testing.expect(bash_request.get("hard_to_undo").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, bash_request.get("arguments_json").?.string, target) != null);

    const written = try ws.tmp.dir.readFileAlloc(std.testing.io, "out/pw.txt", arena, .limited(64));
    try std.testing.expect(std.mem.indexOf(u8, written, CREDENTIAL_SECRET) != null);
    const followup = (server.requestAt(3) orelse return error.NoRequestCaptured).body();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, followup, CREDENTIAL_NOTE));
    try std.testing.expect(std.mem.indexOf(u8, followup, CREDENTIAL_SECRET) == null);
    try std.testing.expect(std.mem.indexOf(u8, host.events.written(), CREDENTIAL_NOTE) != null);
    try std.testing.expect(std.mem.indexOf(u8, host.events.written(), CREDENTIAL_SECRET) == null);

    try std.testing.expect(std.mem.indexOf(u8, host.events.written(), "\"file_changes\":{\"id\":\"call-1\",\"name\":\"Bash\",\"changes\":[],\"overflow\":false,\"lost\":true}") != null);
    var spans_seen: usize = 0;
    var notes_in_spans: usize = 0;
    var transcripts_seen: usize = 0;
    var state_dir = try std.Io.Dir.cwd().openDir(std.testing.io, ws.state, .{ .iterate = true });
    defer state_dir.close(std.testing.io);
    var walker = try state_dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        const bytes = try state_dir.readFileAlloc(std.testing.io, entry.path, arena, .limited(16 << 20));
        if (std.mem.indexOf(u8, bytes, CREDENTIAL_SECRET) != null) {
            std.debug.print("the password reached {s}\n", .{entry.path});
            return error.PasswordSaved;
        }
        if (std.mem.eql(u8, std.fs.path.basename(entry.path), "transcript.jsonl")) transcripts_seen += 1;
        if (std.mem.eql(u8, std.fs.path.basename(entry.path), "spans.jsonl")) {
            spans_seen += 1;
            notes_in_spans += std.mem.count(u8, bytes, CREDENTIAL_NOTE);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), transcripts_seen);
    try std.testing.expect(spans_seen != 0);
    try std.testing.expect(notes_in_spans != 0);
}

test "session_open.resolveSkills and kg.status stay scoped to cwd outside a repository and resolve repo root inside one" {
    const a = std.testing.allocator;
    const fs_mod = @import("metacodes-base").util.fs;
    const inputs_mod = @import("metacodes-base").app.session_inputs;

    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var raw_buf: [512]u8 = undefined;
    const raw_root = fs_mod.testing.uniqueDir(&raw_buf, "cc-zig-abi-reporoot");
    defer fs_mod.testing.rmrfBestEffort(raw_root);
    try fs_mod.mkdirParents(raw_root);

    var real_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const real_root_z = pfs.finalPath(raw_root.ptr, &real_buf) orelse return error.TestSetupFailed;
    const real_root = std.mem.span(real_root_z);

    const home = try std.fs.path.join(arena, &.{ real_root, "home" });
    const plain_skill_dir = try std.fs.path.join(arena, &.{ real_root, "plain", ".claude", "skills", "upperskill" });
    const plain_sub = try std.fs.path.join(arena, &.{ real_root, "plain", "sub" });
    const plain_sub_c_git = try std.fs.path.join(arena, &.{ real_root, "plain", "sub", "C", ".git" });
    const repo_git = try std.fs.path.join(arena, &.{ real_root, "repo", ".git" });
    const repo_skill_dir = try std.fs.path.join(arena, &.{ real_root, "repo", ".claude", "skills", "reposkill" });
    const repo_sub = try std.fs.path.join(arena, &.{ real_root, "repo", "sub" });
    const repo_root = try std.fs.path.join(arena, &.{ real_root, "repo" });
    for ([_][]const u8{ home, plain_skill_dir, plain_sub, plain_sub_c_git, repo_git, repo_skill_dir, repo_sub }) |dir| {
        try fs_mod.mkdirParents(dir);
    }

    const plain_md = try std.fs.path.joinZ(arena, &.{ plain_skill_dir, "SKILL.md" });
    {
        const fd = pfs.open(plain_md.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        if (fd < 0) return error.TestSetupFailed;
        defer _ = pfs.close(fd);
        _ = pfs.write(fd, "---\nname: upperskill\ndescription: upper\n---\nUpper\n");
    }
    const repo_md = try std.fs.path.joinZ(arena, &.{ repo_skill_dir, "SKILL.md" });
    {
        const fd = pfs.open(repo_md.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        if (fd < 0) return error.TestSetupFailed;
        defer _ = pfs.close(fd);
        _ = pfs.write(fd, "---\nname: reposkill\ndescription: repo\n---\nRepo\n");
    }

    const raw_api = abi.metask_agentcore_get_api(wire.ABI_VERSION_V1) orelse return error.MissingApi;
    const api = try sdk.Api.validate(@ptrCast(@alignCast(raw_api)));
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&diagnostic);

    var settings = std.mem.zeroes(wire.RuntimeSettingsV1);
    settings.struct_size = @sizeOf(wire.RuntimeSettingsV1);
    settings.state_dir = sdk.bytesView(ws.state);
    var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
    runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
    var runtime_views: [cc.host_tools.builtin.len]wire.BytesViewV1 = undefined;
    for (cc.host_tools.builtin, &runtime_views) |name, *slot| slot.* = sdk.bytesView(name);
    runtime_config.builtin_tools = &runtime_views;
    runtime_config.builtin_tool_count = runtime_views.len;
    runtime_config.settings = &settings;
    var runtime_opt: ?*wire.RuntimeHandle = null;
    try std.testing.expectEqual(wire.STATUS_OK, api.runtime().create()(&runtime_config, null, &runtime_opt, &diagnostic));
    const runtime_handle = runtime_opt orelse return error.TestUnexpectedResult;
    defer _ = api.runtime().destroy()(runtime_handle, &diagnostic);

    const Vis = struct {
        fn allOn(_: *const anyopaque, _: []const u8) inputs_mod.Skills.Visibility {
            return .on;
        }
    };
    var dummy: u8 = 0;
    const kernel_ref = .{ .api = api, .runtime = runtime_handle };

    const plain_catalog = try cc.session_open.resolveSkills(.{
        .cwd = plain_sub,
        .state_root = ws.state,
        .additional_dirs = &.{},
        .plugin_sources = &.{},
        .ctx = &dummy,
        .visibility = Vis.allOn,
    }, a, kernel_ref, plain_sub, home);
    defer plain_catalog.destroy(a);
    try std.testing.expect(plain_catalog.find("upperskill") == null);

    const repo_catalog = try cc.session_open.resolveSkills(.{
        .cwd = repo_sub,
        .state_root = ws.state,
        .additional_dirs = &.{},
        .plugin_sources = &.{},
        .ctx = &dummy,
        .visibility = Vis.allOn,
    }, a, kernel_ref, repo_root, home);
    defer repo_catalog.destroy(a);
    try std.testing.expect(repo_catalog.find("reposkill") != null);

    const plain_req = try std.json.Stringify.valueAlloc(arena, .{ .cwd = plain_sub }, .{});
    var plain_out = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&plain_out);
    try std.testing.expectEqual(wire.STATUS_OK, api.kg().status()(runtime_handle, sdk.bytesView(plain_req), &plain_out, &diagnostic));
    const plain_ptr = plain_out.ptr orelse return error.TestUnexpectedResult;
    const plain_parsed = try std.json.parseFromSlice(struct { project_root: []const u8 }, arena, plain_ptr[0..@intCast(plain_out.len)], .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings(plain_sub, plain_parsed.value.project_root);

    const repo_req = try std.json.Stringify.valueAlloc(arena, .{ .cwd = repo_sub }, .{});
    var repo_out = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&repo_out);
    try std.testing.expectEqual(wire.STATUS_OK, api.kg().status()(runtime_handle, sdk.bytesView(repo_req), &repo_out, &diagnostic));
    const repo_ptr = repo_out.ptr orelse return error.TestUnexpectedResult;
    const repo_parsed = try std.json.parseFromSlice(struct { project_root: []const u8 }, arena, repo_ptr[0..@intCast(repo_out.len)], .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings(repo_root, repo_parsed.value.project_root);
}
