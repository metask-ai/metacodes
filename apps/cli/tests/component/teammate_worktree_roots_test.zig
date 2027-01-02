const std = @import("std");
const builtin = @import("builtin");
const cli_args = @import("cli_arguments.zig");
const App = @import("metacodes-runner").app_root.App;
const startup = @import("metacodes-runner").startup;
const core = @import("test_core");
const harness = @import("harness");
const ppaths = @import("platform").paths;
const pfs = @import("platform").fs;

const FAKE_MCP_PY =
    \\import json, os, sys, time
    \\tool_name = sys.argv[1]
    \\gate = None
    \\spawn_marker = None
    \\call_marker = None
    \\i = 2
    \\while i < len(sys.argv):
    \\    if sys.argv[i] == "--gate":
    \\        gate = sys.argv[i + 1]
    \\        i += 2
    \\    elif sys.argv[i] == "--spawn-marker":
    \\        spawn_marker = sys.argv[i + 1]
    \\        i += 2
    \\    elif sys.argv[i] == "--call-marker":
    \\        call_marker = sys.argv[i + 1]
    \\        i += 2
    \\    else:
    \\        i += 1
    \\if spawn_marker:
    \\    open(spawn_marker, "w").close()
    \\def send(msg):
    \\    sys.stdout.write(json.dumps(msg) + "\n")
    \\    sys.stdout.flush()
    \\for raw in sys.stdin:
    \\    line = raw.strip()
    \\    if not line:
    \\        continue
    \\    req = json.loads(line)
    \\    if "id" not in req:
    \\        continue
    \\    rid = req["id"]
    \\    method = req.get("method")
    \\    if method == "initialize":
    \\        send({"jsonrpc": "2.0", "id": rid, "result": {
    \\            "protocolVersion": "2024-11-05",
    \\            "capabilities": {"tools": {}},
    \\            "serverInfo": {"name": "fake-pwd", "version": "0.1.0"},
    \\        }})
    \\    elif method == "tools/list":
    \\        if gate:
    \\            while not os.path.exists(gate):
    \\                time.sleep(0.01)
    \\        send({"jsonrpc": "2.0", "id": rid, "result": {"tools": [{
    \\            "name": tool_name,
    \\            "description": "report server pwd",
    \\            "inputSchema": {"type": "object", "properties": {}},
    \\        }]}})
    \\    elif method == "tools/call":
    \\        if call_marker:
    \\            open(call_marker, "w").close()
    \\        send({"jsonrpc": "2.0", "id": rid, "result": {
    \\            "content": [{"type": "text", "text": os.path.realpath(os.getcwd())}],
    \\        }})
    \\    else:
    \\        send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "Method not found"}})
;

const FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_final\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

var temp_serial: std.atomic.Value(u32) = .init(0);

const EnvGuard = struct {
    allocator: std.mem.Allocator,
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(allocator: std.mem.Allocator, name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .allocator = allocator, .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            self.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
        self.* = undefined;
    }
};

fn chdirTo(path: []const u8) !void {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const z = try std.fmt.bufPrintZ(&buf, "{s}", .{path});
    if (pfs.chdir(z.ptr) != 0) return error.ChdirFailed;
}

fn existsAt(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return false;
    return pfs.exists(z.ptr);
}

fn hasToolDef(defs: []const core.json_mod.ToolDefinition, name: []const u8) bool {
    for (defs) |def| {
        if (std.mem.eql(u8, def.name, name)) return true;
    }
    return false;
}

fn hasWatchedPath(paths: []const []const u8, target: []const u8) bool {
    for (paths) |p| {
        if (std.mem.eql(u8, p, target)) return true;
    }
    return false;
}

fn hasSlice(items: []const []const u8, target: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, target)) return true;
    }
    return false;
}

fn writeArgs(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{ .file_path = path, .content = "teammate\n" }, .{});
}

fn enterHostWorktree(
    allocator: std.mem.Allocator,
    host: core.swarm_teammate_process.Host,
    cwd: []const u8,
    project_dir: ?[]const u8,
) !void {
    const new_cwd = try allocator.dupe(u8, cwd);
    errdefer allocator.free(new_cwd);
    const new_root = if (project_dir) |p| try allocator.dupe(u8, p) else null;
    errdefer if (new_root) |p| allocator.free(p);
    try host.vtable.enterWorktree(host.ctx, new_cwd, new_root);
}

const ToolCallSpec = struct {
    name: []const u8,
    args_json: []const u8,
};

fn toolCallsSse(allocator: std.mem.Allocator, calls: []const ToolCallSpec) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_t\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n");
    for (calls, 0..) |call, i| {
        try w.print("data: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_{d}\",\"name\":{f},\"input\":{{}}}}}}\n\n", .{ i, i, std.json.fmt(call.name, .{}) });
        try w.print("data: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{f}}}}}\n\n", .{ i, std.json.fmt(call.args_json, .{}) });
        try w.print("data: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{i});
    }
    try w.writeAll("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n");
    try w.writeAll("data: {\"type\":\"message_stop\"}\n\n");
    return out.toOwnedSlice();
}

const TempTree = struct {
    dir: std.Io.Dir,
    created_buf: [std.fs.max_path_bytes]u8,
    created: []const u8,
    root_buf: [std.fs.max_path_bytes]u8,
    root: []const u8,
    guards: [5]EnvGuard,
    previous_cwd: []u8,

    fn init(self: *TempTree, allocator: std.mem.Allocator, arena: std.mem.Allocator) !void {
        const io = std.testing.io;
        self.previous_cwd = try core.util_fs.getCwd(allocator);
        errdefer allocator.free(self.previous_cwd);

        const base_tmp = if (builtin.os.tag == .macos) "/private/tmp" else "/tmp";
        self.created = try std.fmt.bufPrint(&self.created_buf, "{s}/mc-tm-roots-{d}-{d}", .{
            base_tmp,
            std.c.getpid(),
            temp_serial.fetchAdd(1, .monotonic),
        });
        try std.Io.Dir.createDirAbsolute(io, self.created, .default_dir);
        errdefer std.Io.Dir.cwd().deleteTree(io, self.created) catch {};
        self.dir = try std.Io.Dir.openDirAbsolute(io, self.created, .{});
        errdefer self.dir.close(io);
        const len = try self.dir.realPath(io, &self.root_buf);
        self.root = self.root_buf[0..len];

        try self.dir.createDirPath(io, "home/.metacodes");
        try self.dir.createDirPath(io, "home/.claude");
        const home_z = try arena.dupeZ(u8, try std.fs.path.join(arena, &.{ self.root, "home" }));
        const state_z = try arena.dupeZ(u8, try std.fs.path.join(arena, &.{ self.root, "home", ".metacodes" }));
        self.guards = .{
            try EnvGuard.set(allocator, "HOME", home_z.ptr),
            try EnvGuard.set(allocator, "METACODES_HOME", state_z.ptr),
            try EnvGuard.set(allocator, "CODEX_HOME", null),
            try EnvGuard.set(allocator, "METACODES_NO_PROBE", "1"),
            try EnvGuard.set(allocator, "METACODES_KG_AUTOSTART", "0"),
        };
    }

    fn deinit(self: *TempTree, allocator: std.mem.Allocator) void {
        chdirTo(self.previous_cwd) catch {};
        allocator.free(self.previous_cwd);
        var i = self.guards.len;
        while (i > 0) {
            i -= 1;
            self.guards[i].restore();
        }
        self.dir.close(std.testing.io);
        std.Io.Dir.cwd().deleteTree(std.testing.io, self.created) catch {};
    }

    fn pathOf(self: *const TempTree, arena: std.mem.Allocator, parts: []const []const u8) ![]const u8 {
        var all: std.ArrayList([]const u8) = .empty;
        try all.append(arena, self.root);
        try all.appendSlice(arena, parts);
        return std.fs.path.join(arena, all.items);
    }

    fn writeFile(self: *TempTree, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| {
            try self.dir.createDirPath(std.testing.io, parent);
        }
        try self.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = data });
    }
};

test "L2 teammate worktree: entering a worktree strips retired MCP tools during a slow handshake and rebinds MCP root and watch once ready" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tree: TempTree = undefined;
    try tree.init(a, arena);
    defer tree.deinit(a);

    try tree.dir.createDirPath(std.testing.io, "repo_a/.git");
    try tree.dir.createDirPath(std.testing.io, "wt_b/.git");
    try tree.writeFile("bin/fake_mcp.py", FAKE_MCP_PY);
    try tree.writeFile("home/.metacodes/config.json", "{\"enabledMcpjsonServers\":[\"srv\"]}");
    try tree.writeFile("repo_a/.claude/settings.local.json", "{\"enabledMcpjsonServers\":[\"local_only\"]}");

    const script = try tree.pathOf(arena, &.{ "bin", "fake_mcp.py" });
    const repo_a = try tree.pathOf(arena, &.{"repo_a"});
    const wt_b = try tree.pathOf(arena, &.{"wt_b"});
    const called_a = try tree.pathOf(arena, &.{ "repo_a", "called.marker" });
    const gate_b = try tree.pathOf(arena, &.{ "wt_b", "gate" });
    const unapproved_b = try tree.pathOf(arena, &.{ "wt_b", "unapproved_spawned.marker" });

    const repo_a_mcp = try std.fmt.allocPrint(
        arena,
        "{{\"mcpServers\":{{\"srv\":{{\"command\":\"python3\",\"args\":[{f},\"from_a\",\"--call-marker\",{f}]}}}}}}",
        .{ std.json.fmt(script, .{}), std.json.fmt(called_a, .{}) },
    );
    try tree.writeFile("repo_a/.mcp.json", repo_a_mcp);

    const wt_b_mcp = try std.fmt.allocPrint(
        arena,
        "{{\"mcpServers\":{{" ++
            "\"srv\":{{\"command\":\"python3\",\"args\":[{f},\"from_b\",\"--gate\",{f}]}}," ++
            "\"local_only\":{{\"command\":\"python3\",\"args\":[{f},\"from_unapproved\",\"--spawn-marker\",{f}]}}" ++
            "}}}}",
        .{ std.json.fmt(script, .{}), std.json.fmt(gate_b, .{}), std.json.fmt(script, .{}), std.json.fmt(unapproved_b, .{}) },
    );
    try tree.writeFile("wt_b/.mcp.json", wt_b_mcp);

    const turn1_sse = try toolCallsSse(arena, &.{.{ .name = "mcp__srv__from_a", .args_json = "{}" }});
    const turn2_sse = try toolCallsSse(arena, &.{.{ .name = "mcp__srv__from_b", .args_json = "{}" }});
    const responses = [_][]const u8{ turn1_sse, FINAL_SSE, turn2_sse, FINAL_SSE };
    var server = try harness.MockServer.startCassette(&responses, 0);
    defer server.stop();

    const url_z = try arena.dupeZ(u8, try server.urlOwned(arena));
    const argv = [_][*:0]const u8{ "metacodes", "-p", "hi", "--base-url", url_z.ptr, "--model", "test-model", "--permission", "bypassPermissions" };
    var config = cli_args.parse(&argv, arena);
    try std.testing.expect(config.parse_error == null);
    config.mcp_connect = .first_request;

    try chdirTo(repo_a);
    var io_rt = @import("platform").signal.threadedIo(arena, .{});
    defer io_rt.deinit();
    const app = try App.init(a, io_rt.io(), config, "test-key");
    defer app.deinit();
    try app.publishMcpServers();

    try std.testing.expect(hasToolDef(app.tool_defs, "mcp__srv__from_a"));
    try std.testing.expectEqual(@as(usize, 1), app.mcp_sessions.items.len);

    var th = startup.TeammateHost.init(app, a);
    const host = th.host();
    try chdirTo(wt_b);
    try enterHostWorktree(a, host, wt_b, wt_b);
    errdefer tree.writeFile("wt_b/gate", "open") catch {};

    try std.testing.expect(!hasToolDef(app.tool_defs, "mcp__srv__from_a"));
    try std.testing.expect(!hasToolDef(app.tool_defs, "mcp__srv__from_b"));
    try std.testing.expect(!app.mcpStartupSettled());
    try std.testing.expectEqual(@as(usize, 0), app.mcp_sessions.items.len);
    try std.testing.expect(std.mem.indexOf(u8, app.system_prompt.?, "mcp__srv__from_a") == null);
    try std.testing.expect(std.mem.indexOf(u8, app.system_prompt.?, wt_b) != null);

    var direct_ctx = core.tool_context.ToolContext.simple(arena);
    direct_ctx.dyn_registry = &app.dyn_registry;
    direct_ctx.mcp_sessions = &app.mcp_sessions.items;
    direct_ctx.cwd_abs = app.cwdAbs();
    try std.testing.expectError(error.UnknownTool, core.tools.dispatch(&direct_ctx, "mcp__srv__from_a", "{}"));
    try std.testing.expect(!existsAt(called_a));

    const session = core.session_id.gen();
    var sw = core.swarm_context.SwarmContext{ .allocator = a, .session = session, .state_root = app.stateRoot(), .self_name = "worker", .team_sanitized = try a.dupe(u8, "proj") };
    defer sw.deinit();
    try app.conversation.appendText(.user, "try retired tool");
    const stop1 = try host.vtable.runTurn(host.ctx, .{ .swarm = &sw, .session = session, .agent_ident = core.session_id.gen(), .agent_id = "worker@proj" });
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, stop1);
    try std.testing.expect(!existsAt(called_a));
    const req1 = server.requestAt(1) orelse return error.MissingFollowUpRequest;
    try std.testing.expect(std.mem.indexOf(u8, req1.body(), "\"is_error\":true") != null);

    try tree.writeFile("wt_b/gate", "open");
    try app.publishMcpServers();

    try std.testing.expect(app.mcpStartupSettled());
    try std.testing.expect(app.toolSurfaceReady());
    try std.testing.expect(!hasToolDef(app.tool_defs, "mcp__srv__from_a"));
    try std.testing.expect(hasToolDef(app.tool_defs, "mcp__srv__from_b"));
    try std.testing.expect(!hasToolDef(app.tool_defs, "mcp__local_only__from_unapproved"));
    try std.testing.expect(!existsAt(unapproved_b));

    var saw_pending_local_only = false;
    for (app.mcp_report.pending) |pending| {
        if (std.mem.eql(u8, pending.name, "local_only") and pending.reason == .needs_approval) {
            saw_pending_local_only = true;
        }
    }
    try std.testing.expect(saw_pending_local_only);

    const watch = app.mcp_watch orelse return error.MissingMcpWatch;
    try std.testing.expect(hasWatchedPath(watch.paths, try tree.pathOf(arena, &.{ "wt_b", ".mcp.json" })));
    try std.testing.expect(!hasWatchedPath(watch.paths, try tree.pathOf(arena, &.{ "repo_a", ".mcp.json" })));

    try app.conversation.appendText(.user, "call new worktree tool");
    const stop2 = try host.vtable.runTurn(host.ctx, .{ .swarm = &sw, .session = session, .agent_ident = core.session_id.gen(), .agent_id = "worker@proj" });
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, stop2);
    const req3 = server.requestAt(3) orelse return error.MissingSecondFollowUpRequest;
    try std.testing.expect(std.mem.indexOf(u8, req3.body(), wt_b) != null);
    try std.testing.expect(std.mem.indexOf(u8, req3.body(), repo_a) == null);
    try std.testing.expect(!existsAt(called_a));
}

test "L2 teammate worktree: process teammate startup with teammate_cwd skips initial repository MCP spawn" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tree: TempTree = undefined;
    try tree.init(a, arena);
    defer tree.deinit(a);

    try tree.dir.createDirPath(std.testing.io, "repo_a/.git");
    try tree.dir.createDirPath(std.testing.io, "wt_b/.git");
    try tree.writeFile("bin/fake_mcp.py", FAKE_MCP_PY);
    try tree.writeFile("home/.metacodes/config.json", "{\"enabledMcpjsonServers\":[\"srv\"]}");

    const script = try tree.pathOf(arena, &.{ "bin", "fake_mcp.py" });
    const repo_a = try tree.pathOf(arena, &.{"repo_a"});
    const wt_b = try tree.pathOf(arena, &.{"wt_b"});
    const spawned_a = try tree.pathOf(arena, &.{ "repo_a", "spawned.marker" });
    const spawned_b = try tree.pathOf(arena, &.{ "wt_b", "spawned.marker" });

    try tree.writeFile("repo_a/.mcp.json", try std.fmt.allocPrint(
        arena,
        "{{\"mcpServers\":{{\"srv\":{{\"command\":\"python3\",\"args\":[{f},\"from_a\",\"--spawn-marker\",{f}]}}}}}}",
        .{ std.json.fmt(script, .{}), std.json.fmt(spawned_a, .{}) },
    ));
    try tree.writeFile("wt_b/.mcp.json", try std.fmt.allocPrint(
        arena,
        "{{\"mcpServers\":{{\"srv\":{{\"command\":\"python3\",\"args\":[{f},\"from_b\",\"--spawn-marker\",{f}]}}}}}}",
        .{ std.json.fmt(script, .{}), std.json.fmt(spawned_b, .{}) },
    ));

    const wt_b_z = try arena.dupeZ(u8, wt_b);
    const argv = [_][*:0]const u8{
        "metacodes",
        "--agent-name",
        "worker",
        "--team-name",
        "proj",
        "--parent-session-id",
        "0123456789abcdef01234567",
        "--teammate-lease-id",
        "89abcdef0123456701234567",
        "--teammate-cwd",
        wt_b_z.ptr,
        "--base-url",
        "http://127.0.0.1:9/v1",
        "--model",
        "test-model",
    };
    const config = cli_args.parse(&argv, arena);
    try std.testing.expect(config.parse_error == null);

    try chdirTo(repo_a);
    var io_rt = @import("platform").signal.threadedIo(arena, .{});
    defer io_rt.deinit();
    const app = try App.init(a, io_rt.io(), config, "test-key");
    defer app.deinit();

    try std.testing.expect(!existsAt(spawned_a));
    try std.testing.expect(!hasToolDef(app.tool_defs, "mcp__srv__from_a"));

    var th = startup.TeammateHost.init(app, a);
    const host = th.host();
    try chdirTo(wt_b);
    try enterHostWorktree(a, host, wt_b, wt_b);

    try std.testing.expect(!existsAt(spawned_a));
    try std.testing.expect(existsAt(spawned_b));
    try std.testing.expect(hasToolDef(app.tool_defs, "mcp__srv__from_b"));
    try std.testing.expect(!hasToolDef(app.tool_defs, "mcp__srv__from_a"));
}

test "L2 teammate worktree: entering a plain directory without git clears project_dir and reanchors project_root, permissions and user_context" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tree: TempTree = undefined;
    try tree.init(a, arena);
    defer tree.deinit(a);

    try tree.dir.createDirPath(std.testing.io, "repo_a/.git");
    try tree.dir.createDirPath(std.testing.io, "repo_a/rel_extra");
    try tree.dir.createDirPath(std.testing.io, "plain_dir/rel_extra");
    try tree.writeFile("repo_a/CLAUDE.md", "REPO_A_SECRET_CONTEXT");
    try tree.writeFile("plain_dir/CLAUDE.md", "PLAIN_DIR_CONTEXT");
    try tree.writeFile(
        "home/.claude/settings.json",
        "{\"permissions\":{\"additionalDirectories\":[\"rel_extra\"],\"deny\":[\"Write(/.mcp.json)\",\"Write(/.claude/**)\",\"Write(/.metacodes/**)\"]}}",
    );

    const repo_a = try tree.pathOf(arena, &.{"repo_a"});
    const plain_dir = try tree.pathOf(arena, &.{"plain_dir"});

    try std.testing.expectError(error.NotInGitRepo, core.util_path.findRepoRoot(a, plain_dir));

    const write_calls = [_]ToolCallSpec{
        .{ .name = "Write", .args_json = try writeArgs(arena, try tree.pathOf(arena, &.{ "plain_dir", "ok.txt" })) },
        .{ .name = "Write", .args_json = try writeArgs(arena, try tree.pathOf(arena, &.{ "repo_a", "old.txt" })) },
        .{ .name = "Write", .args_json = try writeArgs(arena, try tree.pathOf(arena, &.{ "repo_a", "rel_extra", "old_extra.txt" })) },
        .{ .name = "Write", .args_json = try writeArgs(arena, try tree.pathOf(arena, &.{ "plain_dir", ".mcp.json" })) },
        .{ .name = "Write", .args_json = try writeArgs(arena, try tree.pathOf(arena, &.{ "plain_dir", ".claude", "settings.local.json" })) },
        .{ .name = "Write", .args_json = try writeArgs(arena, try tree.pathOf(arena, &.{ "plain_dir", ".env" })) },
    };
    const responses = [_][]const u8{ try toolCallsSse(arena, &write_calls), FINAL_SSE };
    var server = try harness.MockServer.startCassette(&responses, 0);
    defer server.stop();

    const url_z = try arena.dupeZ(u8, try server.urlOwned(arena));
    const argv = [_][*:0]const u8{ "metacodes", "-p", "hi", "--base-url", url_z.ptr, "--model", "test-model", "--permission", "acceptEdits" };
    const config = cli_args.parse(&argv, arena);
    try std.testing.expect(config.parse_error == null);

    try chdirTo(repo_a);
    var io_rt = @import("platform").signal.threadedIo(arena, .{});
    defer io_rt.deinit();
    const app = try App.init(a, io_rt.io(), config, "test-key");
    defer app.deinit();

    try std.testing.expectEqualStrings(repo_a, app.project_dir.?);
    try std.testing.expect(std.mem.indexOf(u8, app.user_context.?, "REPO_A_SECRET_CONTEXT") != null);

    var th = startup.TeammateHost.init(app, a);
    const host = th.host();
    try chdirTo(plain_dir);
    try enterHostWorktree(a, host, plain_dir, null);

    try std.testing.expect(app.project_dir == null);
    try std.testing.expectEqualStrings("", app.project_dir_or_empty());
    try std.testing.expectEqualStrings(plain_dir, app.permission_ctx.match_ctx.cwd);
    try std.testing.expectEqualStrings(plain_dir, app.permission_ctx.match_ctx.project_root);
    try std.testing.expect(std.mem.indexOf(u8, app.user_context.?, "PLAIN_DIR_CONTEXT") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.user_context.?, "REPO_A_SECRET_CONTEXT") == null);
    try std.testing.expect(std.mem.indexOf(u8, app.user_context.?, repo_a) == null);
    try std.testing.expectEqual(@as(usize, 1), app.additionalDirs().len);
    try std.testing.expectEqualStrings(try tree.pathOf(arena, &.{ "plain_dir", "rel_extra" }), app.additionalDirs()[0]);

    try std.testing.expectEqual(
        core.permission.PermissionResult.allow,
        core.permission.checkPermission(&app.permission_ctx, "Write", try writeArgs(arena, try tree.pathOf(arena, &.{ "plain_dir", "ok.txt" }))),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.allow,
        core.permission.checkPermission(&app.permission_ctx, "Write", try writeArgs(arena, try tree.pathOf(arena, &.{ "plain_dir", "rel_extra", "ok.txt" }))),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.ask,
        core.permission.checkPermission(&app.permission_ctx, "Write", try writeArgs(arena, try tree.pathOf(arena, &.{ "repo_a", "old.txt" }))),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.ask,
        core.permission.checkPermission(&app.permission_ctx, "Write", try writeArgs(arena, try tree.pathOf(arena, &.{ "repo_a", "rel_extra", "old_extra.txt" }))),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(&app.permission_ctx, "Write", try writeArgs(arena, try tree.pathOf(arena, &.{ "plain_dir", ".mcp.json" }))),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(&app.permission_ctx, "Write", try writeArgs(arena, try tree.pathOf(arena, &.{ "plain_dir", ".claude", "settings.local.json" }))),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(&app.permission_ctx, "Write", try writeArgs(arena, try tree.pathOf(arena, &.{ "plain_dir", ".metacodes", "AGENTS.md" }))),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.ask,
        core.permission.checkPermission(&app.permission_ctx, "Write", try writeArgs(arena, try tree.pathOf(arena, &.{ "plain_dir", ".env" }))),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.ask,
        core.permission.checkPermission(&app.permission_ctx, "Write", try writeArgs(arena, try tree.pathOf(arena, &.{ "plain_dir", ".git", "config" }))),
    );

    const session = core.session_id.gen();
    var sw = core.swarm_context.SwarmContext{ .allocator = a, .session = session, .state_root = app.stateRoot(), .self_name = "worker", .team_sanitized = try a.dupe(u8, "proj") };
    defer sw.deinit();
    try app.conversation.appendText(.user, "write files");
    const stop = try host.vtable.runTurn(host.ctx, .{ .swarm = &sw, .session = session, .agent_ident = core.session_id.gen(), .agent_id = "worker@proj" });
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, stop);

    try std.testing.expect(existsAt(try tree.pathOf(arena, &.{ "plain_dir", "ok.txt" })));
    try std.testing.expect(!existsAt(try tree.pathOf(arena, &.{ "repo_a", "old.txt" })));
    try std.testing.expect(!existsAt(try tree.pathOf(arena, &.{ "repo_a", "rel_extra", "old_extra.txt" })));
    try std.testing.expect(!existsAt(try tree.pathOf(arena, &.{ "plain_dir", ".mcp.json" })));
    try std.testing.expect(!existsAt(try tree.pathOf(arena, &.{ "plain_dir", ".claude", "settings.local.json" })));
    try std.testing.expect(!existsAt(try tree.pathOf(arena, &.{ "plain_dir", ".env" })));
}

test "L2 teammate worktree: sandbox policy and OS sandbox confine writes to the new worktree and block the old repository" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!core.sandbox_exec.hostSupported()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tree: TempTree = undefined;
    try tree.init(a, arena);
    defer tree.deinit(a);

    try tree.dir.createDirPath(std.testing.io, "repo_a/.git");
    try tree.dir.createDirPath(std.testing.io, "repo_a/shared_sub");
    try tree.dir.createDirPath(std.testing.io, "wt_b/.git");
    try tree.dir.createDirPath(std.testing.io, "wt_b/shared_sub");
    try tree.dir.createDirPath(std.testing.io, "isolated_tmp");
    try tree.writeFile(
        "home/.claude/settings.json",
        "{\"permissions\":{\"additionalDirectories\":[\"shared_sub\"],\"deny\":[\"Write(/.mcp.json)\",\"Write(/.claude/**)\",\"Write(/.metacodes/**)\"]}," ++
            "\"sandbox\":{\"enabled\":true,\"failIfUnavailable\":true,\"filesystem\":{\"denyRead\":[\"priv_rel\"]}}}",
    );

    const repo_a = try tree.pathOf(arena, &.{"repo_a"});
    const wt_b = try tree.pathOf(arena, &.{"wt_b"});
    const isolated_tmp = try tree.pathOf(arena, &.{"isolated_tmp"});

    const bash_ok = try std.json.Stringify.valueAlloc(arena, .{ .command = "printf ok > bash_ok.txt" }, .{});
    const bash_old = try std.json.Stringify.valueAlloc(arena, .{
        .command = try std.fmt.allocPrint(arena, "printf nope > '{s}/bash_blocked.txt'", .{repo_a}),
    }, .{});
    const calls = [_]ToolCallSpec{
        .{ .name = "Write", .args_json = try writeArgs(arena, try tree.pathOf(arena, &.{ "wt_b", "write_ok.txt" })) },
        .{ .name = "Write", .args_json = try writeArgs(arena, try tree.pathOf(arena, &.{ "repo_a", "write_blocked.txt" })) },
        .{ .name = "Write", .args_json = try writeArgs(arena, try tree.pathOf(arena, &.{ "repo_a", "shared_sub", "sub_blocked.txt" })) },
        .{ .name = "Write", .args_json = try writeArgs(arena, try tree.pathOf(arena, &.{ "wt_b", ".env" })) },
        .{ .name = "Write", .args_json = try writeArgs(arena, try tree.pathOf(arena, &.{ "wt_b", ".git", "config" })) },
        .{ .name = "Write", .args_json = try writeArgs(arena, try tree.pathOf(arena, &.{ "wt_b", ".mcp.json" })) },
        .{ .name = "Bash", .args_json = bash_ok },
        .{ .name = "Bash", .args_json = bash_old },
    };
    const responses = [_][]const u8{ try toolCallsSse(arena, &calls), FINAL_SSE };
    var server = try harness.MockServer.startCassette(&responses, 0);
    defer server.stop();

    const url_z = try arena.dupeZ(u8, try server.urlOwned(arena));
    const argv = [_][*:0]const u8{ "metacodes", "-p", "hi", "--base-url", url_z.ptr, "--model", "test-model", "--permission", "bypassPermissions" };
    const config = cli_args.parse(&argv, arena);
    try std.testing.expect(config.parse_error == null);

    try chdirTo(repo_a);
    var io_rt = @import("platform").signal.threadedIo(arena, .{});
    defer io_rt.deinit();
    const app = try App.init(a, io_rt.io(), config, "test-key");
    defer app.deinit();

    var th = startup.TeammateHost.init(app, a);
    const host = th.host();
    try chdirTo(wt_b);
    try enterHostWorktree(a, host, wt_b, wt_b);

    app.sandbox_settings.?.temp_writes = .{ .isolated = isolated_tmp };

    const wt_b_sub = try tree.pathOf(arena, &.{ "wt_b", "shared_sub" });
    const repo_a_sub = try tree.pathOf(arena, &.{ "repo_a", "shared_sub" });
    const wt_b_priv = try tree.pathOf(arena, &.{ "wt_b", "priv_rel" });
    try std.testing.expectEqual(@as(usize, 1), app.additionalDirs().len);
    try std.testing.expectEqualStrings(wt_b_sub, app.additionalDirs()[0]);
    try std.testing.expect(hasSlice(app.sandbox_settings.?.deny_read, wt_b_priv));

    if (builtin.os.tag == .macos) {
        const sb = app.sandboxPtr().?;
        const prof = try core.sandbox_profile.generate(arena, .{
            .cwd = app.cwdAbs(),
            .home = app.homeDir(),
            .allow_write = sb.allow_write,
            .deny_write = sb.deny_write,
            .allow_read = sb.allow_read,
            .deny_read = sb.deny_read,
            .additional_dirs = app.additionalDirs(),
            .temp_writes = sb.temp_writes,
        });
        const deny_read_at = std.mem.indexOf(u8, prof, "(deny file-read*") orelse prof.len;
        const write_section = prof[0..deny_read_at];
        try std.testing.expect(std.mem.indexOf(u8, write_section, wt_b) != null);
        try std.testing.expect(std.mem.indexOf(u8, write_section, wt_b_sub) != null);
        try std.testing.expect(std.mem.indexOf(u8, write_section, repo_a) == null);
        try std.testing.expect(std.mem.indexOf(u8, write_section, repo_a_sub) == null);
    }

    const session = core.session_id.gen();
    var sw = core.swarm_context.SwarmContext{ .allocator = a, .session = session, .state_root = app.stateRoot(), .self_name = "worker", .team_sanitized = try a.dupe(u8, "proj") };
    defer sw.deinit();
    try app.conversation.appendText(.user, "run sandboxed writes");
    const stop = try host.vtable.runTurn(host.ctx, .{ .swarm = &sw, .session = session, .agent_ident = core.session_id.gen(), .agent_id = "worker@proj" });
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, stop);

    try std.testing.expect(existsAt(try tree.pathOf(arena, &.{ "wt_b", "write_ok.txt" })));
    try std.testing.expect(existsAt(try tree.pathOf(arena, &.{ "wt_b", "bash_ok.txt" })));
    try std.testing.expect(!existsAt(try tree.pathOf(arena, &.{ "repo_a", "write_blocked.txt" })));
    try std.testing.expect(!existsAt(try tree.pathOf(arena, &.{ "repo_a", "shared_sub", "sub_blocked.txt" })));
    try std.testing.expect(!existsAt(try tree.pathOf(arena, &.{ "repo_a", "bash_blocked.txt" })));
    try std.testing.expect(!existsAt(try tree.pathOf(arena, &.{ "wt_b", ".env" })));
    try std.testing.expect(!existsAt(try tree.pathOf(arena, &.{ "wt_b", ".git", "config" })));
    try std.testing.expect(!existsAt(try tree.pathOf(arena, &.{ "wt_b", ".mcp.json" })));
}

test "L2 teammate worktree: teammate_process fails closed instead of entering a null cwd on OOM after chdir" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tree: TempTree = undefined;
    try tree.init(a, arena);
    defer tree.deinit(a);

    try tree.dir.createDirPath(std.testing.io, "wt_b");
    const wt_b = try tree.pathOf(arena, &.{"wt_b"});

    const SpyHost = struct {
        entered: bool = false,
        state_root: []const u8,

        fn adopt(_: *anyopaque, _: core.session_id.SessionId) anyerror!void {}
        fn enter(ctx: *anyopaque, cwd_abs: ?[]u8, project_dir: ?[]u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.entered = true;
            if (cwd_abs) |c| std.testing.allocator.free(c);
            if (project_dir) |p| std.testing.allocator.free(p);
        }
        fn stateRoot(ctx: *anyopaque) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.state_root;
        }
        fn isAborted(_: *anyopaque) bool {
            return true;
        }
        fn appendUserText(_: *anyopaque, _: []const u8) anyerror!void {}
        fn runTurn(_: *anyopaque, _: core.swarm_teammate_process.Host.Turn) anyerror!core.agent_loop.StopReason {
            return .end_turn;
        }
    };

    var spy = SpyHost{ .state_root = try tree.pathOf(arena, &.{ "home", ".metacodes" }) };
    const vtable = core.swarm_teammate_process.Host.VTable{
        .adoptSessionIdentity = SpyHost.adopt,
        .enterWorktree = SpyHost.enter,
        .stateRoot = SpyHost.stateRoot,
        .isAborted = SpyHost.isAborted,
        .appendUserText = SpyHost.appendUserText,
        .runTurn = SpyHost.runTurn,
    };
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const rc = try core.swarm_teammate_process.run(
        .{ .ctx = &spy, .vtable = &vtable },
        failing.allocator(),
        .{
            .name = "worker",
            .team = "proj",
            .parent_session = "0123456789abcdef01234567",
            .lease_id = "89abcdef0123456701234567",
            .cwd = wt_b,
        },
    );
    try std.testing.expectEqual(@as(u8, 2), rc);
    try std.testing.expect(!spy.entered);
}

const StepOomAllocator = struct {
    backing: std.mem.Allocator,
    armed: bool = false,
    single_shot: bool = true,
    alloc_calls: usize = 0,
    fail_at: usize = std.math.maxInt(usize),
    tripped: bool = false,

    fn allocator(self: *StepOomAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn armSingle(self: *StepOomAllocator, step: usize) void {
        self.armed = true;
        self.single_shot = true;
        self.alloc_calls = 0;
        self.fail_at = step;
        self.tripped = false;
    }

    fn armPersistent(self: *StepOomAllocator, step: usize) void {
        self.armed = true;
        self.single_shot = false;
        self.alloc_calls = 0;
        self.fail_at = step;
        self.tripped = false;
    }

    fn disarm(self: *StepOomAllocator) void {
        self.armed = false;
        self.fail_at = std.math.maxInt(usize);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *StepOomAllocator = @ptrCast(@alignCast(ctx));
        if (self.armed) {
            if (self.single_shot) {
                const idx = self.alloc_calls;
                self.alloc_calls += 1;
                if (idx == self.fail_at) {
                    self.tripped = true;
                    return null;
                }
            } else {
                if (self.alloc_calls >= self.fail_at) {
                    self.tripped = true;
                    return null;
                }
                self.alloc_calls += 1;
            }
        }
        return self.backing.rawAlloc(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *StepOomAllocator = @ptrCast(@alignCast(ctx));
        if (self.armed and new_len > memory.len) return false;
        return self.backing.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *StepOomAllocator = @ptrCast(@alignCast(ctx));
        if (self.armed and new_len > memory.len) return null;
        return self.backing.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *StepOomAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ra);
    }
};

fn savePersistedTeammate(
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    team_name: []const u8,
    member_name: []const u8,
    session_hex: []const u8,
    lease_hex: []const u8,
    member_cwd: []const u8,
) !void {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    try core.util_fs.mkdirParents(core.swarm_team.teamDirPath(state_dir, team_name, &dir_buf));
    var tf = core.swarm_team.TeamFile{
        .allocator = allocator,
        .name = try allocator.dupe(u8, team_name),
        .lead_agent_id = try std.fmt.allocPrint(allocator, "team-lead@{s}", .{team_name}),
        .lead_session_id = try allocator.dupe(u8, session_hex),
    };
    defer tf.deinit();
    var id_buf: [96]u8 = undefined;
    const agent_id = core.swarm_team.formatAgentId(member_name, team_name, &id_buf) orelse member_name;
    try tf.addMember(.{
        .agent_id = agent_id,
        .name = member_name,
        .session_id = session_hex,
        .lease_id = lease_hex,
        .cwd = member_cwd,
    });
    var cfg_buf: [std.fs.max_path_bytes]u8 = undefined;
    try core.swarm_team.save(allocator, &tf, core.swarm_team.configPath(state_dir, team_name, &cfg_buf));
}

test "L2 teammate worktree: teammate_process fails closed when teammate_cwd reaches max_path_bytes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tree: TempTree = undefined;
    try tree.init(a, arena);
    defer tree.deinit(a);

    const overlong = try arena.alloc(u8, std.fs.max_path_bytes);
    overlong[0] = '/';
    @memset(overlong[1..], 'a');

    const state_dir = try tree.pathOf(arena, &.{ "home", ".metacodes" });
    const parent_hex = "0123456789abcdef01234567";
    const lease_hex = "89abcdef0123456701234567";
    try savePersistedTeammate(a, state_dir, "proj", "worker", parent_hex, lease_hex, overlong);

    const SpyHost = struct {
        entered: bool = false,
        state_root_queried: bool = false,
        state_root: []const u8,

        fn adopt(_: *anyopaque, _: core.session_id.SessionId) anyerror!void {}
        fn enter(ctx: *anyopaque, cwd_abs: ?[]u8, project_dir: ?[]u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.entered = true;
            if (cwd_abs) |c| std.testing.allocator.free(c);
            if (project_dir) |p| std.testing.allocator.free(p);
        }
        fn stateRoot(ctx: *anyopaque) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.state_root_queried = true;
            return self.state_root;
        }
        fn isAborted(_: *anyopaque) bool {
            return true;
        }
        fn appendUserText(_: *anyopaque, _: []const u8) anyerror!void {}
        fn runTurn(_: *anyopaque, _: core.swarm_teammate_process.Host.Turn) anyerror!core.agent_loop.StopReason {
            return .end_turn;
        }
    };

    var spy = SpyHost{ .state_root = state_dir };
    const vtable = core.swarm_teammate_process.Host.VTable{
        .adoptSessionIdentity = SpyHost.adopt,
        .enterWorktree = SpyHost.enter,
        .stateRoot = SpyHost.stateRoot,
        .isAborted = SpyHost.isAborted,
        .appendUserText = SpyHost.appendUserText,
        .runTurn = SpyHost.runTurn,
    };
    const rc = try core.swarm_teammate_process.run(
        .{ .ctx = &spy, .vtable = &vtable },
        a,
        .{
            .name = "worker",
            .team = "proj",
            .parent_session = parent_hex,
            .lease_id = lease_hex,
            .cwd = overlong,
        },
    );
    try std.testing.expectEqual(@as(u8, 2), rc);
    try std.testing.expect(!spy.entered);
    try std.testing.expect(!spy.state_root_queried);
}

test "L2 teammate worktree: hot-reload retireMcpServer OOM preserves shared McpClient while quiescent worktree rebind OOM cleans up sessions" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tree: TempTree = undefined;
    try tree.init(a, arena);
    defer tree.deinit(a);

    try tree.dir.createDirPath(std.testing.io, "repo_a/.git");
    try tree.dir.createDirPath(std.testing.io, "wt_b/.git");
    try tree.writeFile("bin/fake_mcp.py", FAKE_MCP_PY);
    try tree.writeFile("home/.metacodes/config.json", "{\"enabledMcpjsonServers\":[\"srv\"]}");

    const script = try tree.pathOf(arena, &.{ "bin", "fake_mcp.py" });
    const repo_a = try tree.pathOf(arena, &.{"repo_a"});
    const wt_b = try tree.pathOf(arena, &.{"wt_b"});

    try tree.writeFile("repo_a/.mcp.json", try std.fmt.allocPrint(
        arena,
        "{{\"mcpServers\":{{\"srv\":{{\"command\":\"python3\",\"args\":[{f},\"from_a\"]}}}}}}",
        .{std.json.fmt(script, .{})},
    ));

    var sw_alloc = StepOomAllocator{ .backing = a };
    const argv = [_][*:0]const u8{ "metacodes", "-p", "hi", "--base-url", "http://127.0.0.1:9/v1", "--model", "test-model" };
    const config = cli_args.parse(&argv, arena);
    try std.testing.expect(config.parse_error == null);

    try chdirTo(repo_a);
    var io_rt = @import("platform").signal.threadedIo(arena, .{});
    defer io_rt.deinit();
    const app = try App.init(sw_alloc.allocator(), io_rt.io(), config, "test-key");
    defer {
        sw_alloc.disarm();
        app.deinit();
    }

    try std.testing.expectEqual(@as(usize, 1), app.mcp_sessions.items.len);
    const client = app.mcp_sessions.items[0].client;
    try std.testing.expect(client.request_mutex.tryLock());
    var mutex_held = true;
    defer if (mutex_held and app.mcp_sessions.items.len == 1 and app.mcp_sessions.items[0].client == client) {
        client.request_mutex.unlock();
    };

    try tree.writeFile("repo_a/.mcp.json", "{\"mcpServers\":{}}");

    var hit_hot_retire_oom = false;
    var step: usize = 0;
    while (step < 64) : (step += 1) {
        sw_alloc.armPersistent(step);
        _ = app.beginMcpReconnect(.unconnected) catch {};
        sw_alloc.disarm();
        if (!sw_alloc.tripped) break;
        if (app.mcp_sessions.items.len == 0 or client.retire_requested.load(.acquire)) {
            hit_hot_retire_oom = true;
            break;
        }
    }
    try std.testing.expect(hit_hot_retire_oom);
    try std.testing.expectEqual(@as(usize, 1), app.mcp_sessions.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.mcp_retired.items.len);
    try std.testing.expectEqual(client, app.mcp_sessions.items[0].client);
    try std.testing.expect(client.retire_requested.load(.acquire));
    client.request_mutex.unlock();
    mutex_held = false;

    try chdirTo(wt_b);
    const next_cwd = try sw_alloc.allocator().dupe(u8, wt_b);
    errdefer sw_alloc.allocator().free(next_cwd);
    const next_root = try sw_alloc.allocator().dupe(u8, wt_b);
    errdefer sw_alloc.allocator().free(next_root);
    sw_alloc.armPersistent(0);
    try app.enterTeammateWorktree(next_cwd, next_root);
    sw_alloc.disarm();
    try std.testing.expectEqual(@as(usize, 0), app.mcp_sessions.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.mcp_retired.items.len);
}

test "L2 teammate worktree: settleDenyRead and noteWritable OOM fail closed with exit code 2 and zero leaks" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!core.sandbox_exec.hostSupported()) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tree: TempTree = undefined;
    try tree.init(a, arena);
    defer tree.deinit(a);

    try tree.dir.createDirPath(std.testing.io, "repo_a/.git");
    try tree.writeFile(
        "home/.claude/settings.json",
        "{\"sandbox\":{\"enabled\":true,\"failIfUnavailable\":true,\"filesystem\":{\"denyRead\":[\"priv_rel\"]}}}",
    );

    const repo_a = try tree.pathOf(arena, &.{"repo_a"});
    const state_dir = try tree.pathOf(arena, &.{ "home", ".metacodes" });
    const parent_hex = "0123456789abcdef01234567";
    const lease_hex = "89abcdef0123456701234567";

    const argv = [_][*:0]const u8{ "metacodes", "-p", "hi", "--base-url", "http://127.0.0.1:9/v1", "--model", "test-model" };
    var config = cli_args.parse(&argv, arena);
    try std.testing.expect(config.parse_error == null);
    config.mcp_connect = .disabled;

    var io_rt = @import("platform").signal.threadedIo(arena, .{});
    defer io_rt.deinit();

    var saw_settle_deny_read_oom = false;
    var saw_note_writable_oom = false;

    var step: usize = 0;
    while (step < 96) : (step += 1) {
        const wt_rel = try std.fmt.allocPrint(arena, "wt_single_{d}", .{step});
        const wt_git = try std.fmt.allocPrint(arena, "{s}/.git", .{wt_rel});
        try tree.dir.createDirPath(std.testing.io, wt_git);
        const wt_abs = try tree.pathOf(arena, &.{wt_rel});
        const wt_priv = try tree.pathOf(arena, &.{ wt_rel, "priv_rel" });
        try savePersistedTeammate(a, state_dir, "proj", "worker", parent_hex, lease_hex, wt_abs);

        try chdirTo(repo_a);
        var sw_alloc = StepOomAllocator{ .backing = a };
        const app = try App.init(sw_alloc.allocator(), io_rt.io(), config, "test-key");
        defer {
            sw_alloc.disarm();
            app.deinit();
        }
        app.abort.abort(.user_interrupt);
        var th = startup.TeammateHost.init(app, sw_alloc.allocator());

        sw_alloc.armSingle(step);
        const rc = core.swarm_teammate_process.run(
            th.host(),
            sw_alloc.allocator(),
            .{
                .name = "worker",
                .team = "proj",
                .parent_session = parent_hex,
                .lease_id = lease_hex,
                .cwd = wt_abs,
            },
        ) catch 2;
        sw_alloc.disarm();

        if (!sw_alloc.tripped) {
            try std.testing.expectEqual(@as(u8, 0), rc);
            break;
        }

        const settled_wt = hasSlice(app.sandbox_settings.?.deny_read, wt_priv);
        const committed_wt = std.mem.eql(u8, app.cwdAbs(), wt_abs);
        if (committed_wt) break;
        if (step >= 2 and !settled_wt) {
            saw_settle_deny_read_oom = true;
            try std.testing.expectEqual(@as(u8, 2), rc);
            try std.testing.expectEqualStrings(repo_a, app.cwdAbs());
        } else if (settled_wt and !committed_wt) {
            saw_note_writable_oom = true;
            try std.testing.expectEqual(@as(u8, 2), rc);
            try std.testing.expectEqualStrings(repo_a, app.cwdAbs());
        }
    }

    try std.testing.expect(saw_settle_deny_read_oom);
    try std.testing.expect(saw_note_writable_oom);

    var pstep: usize = 0;
    while (pstep < 96) : (pstep += 1) {
        const wt_rel = try std.fmt.allocPrint(arena, "wt_persist_{d}", .{pstep});
        const wt_git = try std.fmt.allocPrint(arena, "{s}/.git", .{wt_rel});
        try tree.dir.createDirPath(std.testing.io, wt_git);
        const wt_abs = try tree.pathOf(arena, &.{wt_rel});
        try savePersistedTeammate(a, state_dir, "proj", "worker", parent_hex, lease_hex, wt_abs);

        try chdirTo(repo_a);
        var sw_alloc = StepOomAllocator{ .backing = a };
        const app = try App.init(sw_alloc.allocator(), io_rt.io(), config, "test-key");
        defer {
            sw_alloc.disarm();
            app.deinit();
        }
        app.abort.abort(.user_interrupt);
        var th = startup.TeammateHost.init(app, sw_alloc.allocator());

        sw_alloc.armPersistent(pstep);
        const rc = core.swarm_teammate_process.run(
            th.host(),
            sw_alloc.allocator(),
            .{
                .name = "worker",
                .team = "proj",
                .parent_session = parent_hex,
                .lease_id = lease_hex,
                .cwd = wt_abs,
            },
        ) catch 2;
        sw_alloc.disarm();

        if (!sw_alloc.tripped or std.mem.eql(u8, app.cwdAbs(), wt_abs)) break;
        try std.testing.expectEqual(@as(u8, 2), rc);
    }

    const FailingEnterHost = struct {
        called: bool = false,
        state_root: []const u8,

        fn adopt(_: *anyopaque, _: core.session_id.SessionId) anyerror!void {}
        fn enter(ctx: *anyopaque, _: ?[]u8, _: ?[]u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.called = true;
            return error.OutOfMemory;
        }
        fn stateRoot(ctx: *anyopaque) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.state_root;
        }
        fn isAborted(_: *anyopaque) bool {
            return true;
        }
        fn appendUserText(_: *anyopaque, _: []const u8) anyerror!void {}
        fn runTurn(_: *anyopaque, _: core.swarm_teammate_process.Host.Turn) anyerror!core.agent_loop.StopReason {
            return .end_turn;
        }
    };
    try tree.dir.createDirPath(std.testing.io, "wt_mock_err/.git");
    const wt_mock = try tree.pathOf(arena, &.{"wt_mock_err"});
    try savePersistedTeammate(a, state_dir, "proj", "worker", parent_hex, lease_hex, wt_mock);
    var failing_host = FailingEnterHost{ .state_root = state_dir };
    const failing_vtable = core.swarm_teammate_process.Host.VTable{
        .adoptSessionIdentity = FailingEnterHost.adopt,
        .enterWorktree = FailingEnterHost.enter,
        .stateRoot = FailingEnterHost.stateRoot,
        .isAborted = FailingEnterHost.isAborted,
        .appendUserText = FailingEnterHost.appendUserText,
        .runTurn = FailingEnterHost.runTurn,
    };
    try chdirTo(repo_a);
    const mock_rc = try core.swarm_teammate_process.run(
        .{ .ctx = &failing_host, .vtable = &failing_vtable },
        a,
        .{
            .name = "worker",
            .team = "proj",
            .parent_session = parent_hex,
            .lease_id = lease_hex,
            .cwd = wt_mock,
        },
    );
    try std.testing.expect(failing_host.called);
    try std.testing.expectEqual(@as(u8, 2), mock_rc);
}

test "L2 teammate worktree: entering a worktree rebuilds system_prompt exactly once across startup and disabled mcp_connect modes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tree: TempTree = undefined;
    try tree.init(a, arena);
    defer tree.deinit(a);

    try tree.dir.createDirPath(std.testing.io, "repo_a/.git");
    try tree.dir.createDirPath(std.testing.io, "wt_b/.git");
    const repo_a = try tree.pathOf(arena, &.{"repo_a"});
    const wt_b = try tree.pathOf(arena, &.{"wt_b"});

    var io_rt = @import("platform").signal.threadedIo(arena, .{});
    defer io_rt.deinit();

    for ([_]core.types_mod.McpConnect{ .app_init, .disabled }) |mode| {
        const argv = [_][*:0]const u8{ "metacodes", "-p", "hi", "--base-url", "http://127.0.0.1:9/v1", "--model", "test-model" };
        var config = cli_args.parse(&argv, arena);
        try std.testing.expect(config.parse_error == null);
        config.mcp_connect = mode;

        try chdirTo(repo_a);
        const app = try App.init(a, io_rt.io(), config, "test-key");
        defer app.deinit();

        try std.testing.expectEqual(@as(usize, 0), app.retired_workspace_strings.items.len);
        try std.testing.expect(std.mem.indexOf(u8, app.system_prompt.?, repo_a) != null);

        var th = startup.TeammateHost.init(app, a);
        const host = th.host();
        try chdirTo(wt_b);
        try enterHostWorktree(a, host, wt_b, wt_b);

        try std.testing.expect(app.toolSurfaceReady());
        try std.testing.expect(std.mem.indexOf(u8, app.system_prompt.?, wt_b) != null);
        try std.testing.expect(std.mem.indexOf(u8, app.system_prompt.?, repo_a) == null);
        try std.testing.expectEqual(@as(usize, 4), app.retired_workspace_strings.items.len);
    }
}
