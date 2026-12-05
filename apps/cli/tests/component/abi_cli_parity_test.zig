const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const abi = @import("agentcore-abi");
const sdk = @import("agentcore-sdk");
const runner = @import("metacodes-runner");
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;
const wire = sdk.types;
const cc = @import("cc");
const state_root = @import("metacodes-base").util.state_root;

const REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const PROMPT = "hello";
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

const PENDING = [_][]const u8{ "EnterWorktree", "ExitWorktree", "ListMcpResourcesTool", "ReadMcpResourceTool" };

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

    var policy_out = std.mem.zeroes(wire.OwnedBytesV1);
    const policy = "{\"project_instructions\":true,\"session_start_date\":true,\"background_job_notifications\":true}";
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
    state_root.resetForTest();
    defer state_root.resetForTest();
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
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

test "L2 parity: the TUI's built-in tool list names exactly the built-in tools the CLI App offers" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    state_root.resetForTest();
    defer state_root.resetForTest();
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.deinit();
    const offered = try toolNames(arena, try cliRequest(arena));
    var missing: usize = 0;
    for (offered) |name| {
        const listed = for (cc.host_tools.builtin) |entry| {
            if (std.mem.eql(u8, entry, name)) break true;
        } else false;
        if (!listed) {
            std.debug.print("host_tools.builtin lacks {s}\n", .{name});
            missing += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
    try std.testing.expectEqual(offered.len, cc.host_tools.builtin.len);
}
