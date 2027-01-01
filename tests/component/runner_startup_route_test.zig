const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const core = @import("test_core");

const testing = std.testing;

const SESSION_TOKEN = "at-metask-session-one";
const RELAY_ENV = "HOUSE_RELAY_TOKEN";
const RELAY_KEY = "sk-relay-env-key";

const ANTHROPIC_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";
const OPENAI_SSE =
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"},\"finish_reason\":null}]}\n\n" ++
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1}}\n\n" ++
    "data: [DONE]\n\n";
const GATEWAY_MODELS = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5\",\"max_input_tokens\":200000,\"max_tokens\":32000},{\"id\":\"glm-5-air\",\"max_input_tokens\":128000,\"max_tokens\":16000}]}";

const Run = struct {
    exit_code: i32,
    stdout: []const u8,
    stderr: []const u8,
};

const Case = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    runner: []const u8,
    root: []const u8,
    state: []const u8,
    work: []const u8,
    home: []const u8,

    fn init(self: *Case) !void {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        const raw_runner = std.c.getenv("METACODES_TEST_RUNNER_BIN") orelse return error.SkipZigTest;
        self.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer self.arena_state.deinit();
        const a = self.arena_state.allocator();
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try a.dupe(u8, root_buf[0..try self.tmp.dir.realPath(testing.io, &root_buf)]);
        for ([_][]const u8{ "state", "state/oauth", "work", "home" }) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        self.state = try std.fs.path.join(a, &.{ self.root, "state" });
        self.work = try std.fs.path.join(a, &.{ self.root, "work" });
        self.home = try std.fs.path.join(a, &.{ self.root, "home" });
        self.runner = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.mem.span(raw_runner), a);
    }

    fn deinit(self: *Case) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn arena(self: *Case) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn write(self: *Case, sub_path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
    }

    fn path(self: *Case, sub_path: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena(), &.{ self.root, sub_path });
    }

    fn run(self: *Case, env: []const []const u8, args: []const []const u8) !Run {
        return self.runIn(self.work, env, args);
    }

    fn runIn(self: *Case, cwd: []const u8, env: []const []const u8, args: []const []const u8) !Run {
        return self.runWith(self.runner, cwd, env, args, true);
    }

    fn runProbing(self: *Case, env: []const []const u8, args: []const []const u8) !Run {
        return self.runWith(self.runner, self.work, env, args, false);
    }

    fn runCli(self: *Case, env: []const []const u8, args: []const []const u8, no_probe: bool) !Run {
        const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
        const cli = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.mem.span(raw_cli), self.arena());
        return self.runWith(cli, self.work, env, args, no_probe);
    }

    fn runCliBriefly(self: *Case, env: []const []const u8, args: []const []const u8, timeout_ms: u64, stderr_path: []const u8) !?Run {
        const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
        const cli = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.mem.span(raw_cli), self.arena());
        const wrap = [_][]const u8{ "/bin/sh", "-c", "exec \"$@\" 2>\"$0\"", stderr_path };
        return self.runTimed(&wrap, cli, self.work, env, args, false, timeout_ms) catch |err| switch (err) {
            error.Timeout => null,
            else => err,
        };
    }

    fn runWith(self: *Case, binary: []const u8, cwd: []const u8, env: []const []const u8, args: []const []const u8, no_probe: bool) !Run {
        return self.runTimed(&.{}, binary, cwd, env, args, no_probe, 60_000);
    }

    fn runTimed(self: *Case, wrap: []const []const u8, binary: []const u8, cwd: []const u8, env: []const []const u8, args: []const []const u8, no_probe: bool, timeout_ms: u64) !Run {
        const a = self.arena();
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        const base = [_][]const u8{
            "/usr/bin/env",
            "-i",
            try std.fmt.allocPrint(a, "HOME={s}", .{self.home}),
            "PATH=/usr/bin:/bin",
            "TZ=UTC",
            "LANG=C",
            "METACODES_KG_AUTOSTART=0",
            "METACODES_JEV_URL=off",
            "METACODES_NO_PROBE=1",
            "METACODES_NO_UPDATE_CHECK=1",
            "METASK_SITE_URL=http://127.0.0.1:9",
        };
        for (base) |arg| {
            if (!no_probe and std.mem.eql(u8, arg, "METACODES_NO_PROBE=1")) continue;
            try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        }
        for (env) |assignment| try argv.append(a, (try a.dupeZ(u8, assignment)).ptr);
        for (wrap) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        for ([_][]const u8{ binary, "--state-dir", self.state }) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        for (args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        try argv.append(a, null);
        const out = try core.tools_common.spawnCaptureWithStderrTimed(argv.items, a, null, timeout_ms, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, cwd);
        return .{ .exit_code = out.exit_code, .stdout = out.stdout, .stderr = out.stderr };
    }

    fn storeSession(self: *Case, origin: []const u8) !void {
        const token_json = try std.fmt.allocPrint(self.arena(),
            \\{{"access_token":"{s}","refresh_token":"mrt-{s}","token_type":"bearer","expires_in":3600,"gateway_url":"{s}","models_url":"{s}/v1/models","scope":"read model:invoke"}}
        , .{ SESSION_TOKEN, SESSION_TOKEN, origin, origin });
        try core.api_provider_login.importTokenResponse(testing.allocator, self.state, core.provider_ids.Slug.lit("metask"), token_json, null, null);
    }

    fn sessionDirectories(self: *Case) !usize {
        const projects = try std.fs.path.join(self.arena(), &.{ self.state, "projects" });
        var dir = std.Io.Dir.openDirAbsolute(testing.io, projects, .{ .iterate = true }) catch return 0;
        defer dir.close(testing.io);
        var found: usize = 0;
        var it = dir.iterate();
        while (try it.next(testing.io)) |project| {
            var sub = try dir.openDir(testing.io, project.name, .{ .iterate = true });
            defer sub.close(testing.io);
            var entries = sub.iterate();
            while (try entries.next(testing.io)) |entry| {
                if (!std.mem.eql(u8, entry.name, "memory")) found += 1;
            }
        }
        return found;
    }
};

fn originOf(a: std.mem.Allocator, server: *harness.MockServer) ![]const u8 {
    const url = try server.urlOwned(a);
    return url[0 .. url.len - "/v1/messages".len];
}

fn requestLine(captured: harness.CapturedRequest) []const u8 {
    const end = std.mem.indexOf(u8, captured.raw, "\r\n") orelse captured.raw.len;
    return captured.raw[0..end];
}

fn headerValue(captured: harness.CapturedRequest, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, captured.raw, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("expected to find `{s}` in:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedResult;
    }
}

fn expectAbsent(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("`{s}` must not appear in:\n{s}\n", .{ needle, haystack });
        return error.TestUnexpectedResult;
    }
}

fn expectRequest(run: Run, server: *harness.MockServer, count: usize, request_path: []const u8, key: []const u8, model: []const u8) !void {
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ run.exit_code, run.stderr });
    try testing.expectEqual(@as(i32, 0), run.exit_code);
    try testing.expectEqual(count, server.requestCount());
    const captured = server.lastRequest() orelse return error.NoRequestCaptured;
    var line_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&line_buf, "POST {s} HTTP/1.1", .{request_path}), requestLine(captured));
    var auth_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{key}), headerValue(captured, "authorization") orelse "");
    var model_buf: [128]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&model_buf, "\"{s}\"", .{model}), captured.jsonField("model") orelse "");
}

fn relayConfig(a: std.mem.Allocator, origin: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"custom_providers": {{"house-relay": {{
        \\  "display_name": "House relay",
        \\  "credential_kinds": ["api_key"],
        \\  "env_aliases": [{{"name": "{s}", "kind": "api_key", "canonical": true}}],
        \\  "channels": [{{"id": "primary", "base_url": "{s}/relay/v1", "protocol": "openai_chat"}}],
        \\  "models": [{{"request_model_id": "relay-model", "display_name": "Relay model"}}]}}}}}}
    , .{ RELAY_ENV, origin });
}

const Mocks = struct {
    a: *harness.MockServer,
    b: *harness.MockServer,
    c: *harness.MockServer,

    fn start() !Mocks {
        const a = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
        errdefer a.stop();
        const b = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
        errdefer b.stop();
        return .{ .a = a, .b = b, .c = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0) };
    }

    fn stop(self: *Mocks) void {
        self.a.stop();
        self.b.stop();
        self.c.stop();
    }

    fn total(self: *const Mocks) usize {
        return self.a.requestCount() + self.b.requestCount() + self.c.requestCount();
    }
};

fn presetConfig(arena: std.mem.Allocator, mocks: *const Mocks, extra: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena,
        \\{{"custom_providers": {{
        \\  "prov-a": {{"display_name": "Prov A", "credential_kinds": ["api_key"],
        \\    "env_aliases": [{{"name": "PROV_A_TOKEN", "kind": "api_key", "canonical": true}}],
        \\    "channels": [{{"id": "primary", "base_url": "{s}/a/v1", "protocol": "openai_chat"}}],
        \\    "models": [{{"request_model_id": "a-model", "display_name": "A model"}}]}},
        \\  "prov-b": {{"display_name": "Prov B", "credential_kinds": ["api_key"],
        \\    "env_aliases": [{{"name": "PROV_B_TOKEN", "kind": "api_key", "canonical": true}}],
        \\    "channels": [{{"id": "primary", "base_url": "{s}/b/v1", "protocol": "openai_chat"}}],
        \\    "models": [{{"request_model_id": "b-model", "display_name": "B model"}}]}},
        \\  "prov-c": {{"display_name": "Prov C", "credential_kinds": ["api_key"],
        \\    "env_aliases": [{{"name": "PROV_C_TOKEN", "kind": "api_key", "canonical": true}}],
        \\    "channels": [{{"id": "primary", "base_url": "{s}/c/v1", "protocol": "openai_chat"}}],
        \\    "models": [{{"request_model_id": "c-model", "display_name": "C model"}}]}}}},
        \\ "presets": {{
        \\  "a": {{"target": {{"kind": "auto_route", "selector": "a-model"}}}},
        \\  "b": {{"target": {{"kind": "auto_route", "selector": "b-model"}}}}}}{s}}}
    , .{ try originOf(arena, mocks.a), try originOf(arena, mocks.b), try originOf(arena, mocks.c), extra });
}

const provider_keys = [_][]const u8{ "PROV_A_TOKEN=sk-a", "PROV_B_TOKEN=sk-b", "PROV_C_TOKEN=sk-c" };

test "runner start: a plain -p with only a stored Metask sign-in sends its access token to the gateway it names with the model it chose, ahead of .env" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));
    try case.write("state/.env", RELAY_ENV ++ "=" ++ RELAY_KEY ++ "\nMETACODES_PROVIDER=house-relay\n");
    try case.storeSession(try originOf(a, gateway));
    try case.write("state/auth.json", "{\"selected_model\":\"glm-5\",\"reasoning_effort\":\"low\"}");

    const out = try case.run(&.{}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 0), relay.requestCount());
    const turn = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(turn, "authorization") orelse "");
    try testing.expectEqualStrings("\"glm-5\"", turn.jsonField("model") orelse "");
    try expectAbsent(out.stderr, SESSION_TOKEN);
}

test "runner start: a stored default pinned to a model only the Metask gateway lists is found in the list the start fetches with the session, and runs there" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    const pinned = core.provider_ids.OfferId.derive(.{
        .provider_id = core.provider_ids.Slug.lit("metask"),
        .channel_id = core.provider_ids.Slug.lit("default"),
        .protocol = "anthropic_messages",
        .endpoint_url = try std.fmt.allocPrint(a, "{s}/v1/messages", .{origin}),
        .request_model_id = "glm-5-air",
    });
    {
        var store = try core.provider_config_store.Store.initHome(a, case.state);
        defer store.deinit();
        _ = try core.provider_config_store.setGlobalSelection(&store, core.provider_selection.RuntimeSelection.pinned(pinned, 1, .global), null, null);
    }
    try case.storeSession(origin);

    const out = try case.run(&.{}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 3), gateway.requestCount());
    for (0..2) |index| {
        const listing = gateway.requestAt(index) orelse return error.NoRequestCaptured;
        try testing.expect(std.mem.startsWith(u8, requestLine(listing), "GET /v1/models"));
        try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(listing, "authorization") orelse "");
    }
    const turn = gateway.requestAt(2) orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(turn, "authorization") orelse "");
    try testing.expectEqualStrings("\"glm-5-air\"", turn.jsonField("model") orelse "");
}

test "runner start: a custom provider stored with the placeholder key none starts and its chat request carries Bearer none" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try std.fmt.allocPrint(a,
        \\{{"custom_providers": {{"relay": {{
        \\  "display_name": "House relay",
        \\  "credential_kinds": ["api_key"],
        \\  "channels": [{{"id": "primary", "base_url": "{s}/v1", "protocol": "openai_chat"}}],
        \\  "models": [{{"request_model_id": "glm-4.6", "display_name": "GLM 4.6"}}]}}}}}}
    , .{try originOf(a, relay)}));
    try core.provider_api_key_store.save(testing.allocator, case.state, core.provider_ids.Slug.lit("relay"), .api_key, "none", null, core.util_time.nowUnix());

    const out = try case.run(&.{}, &.{ "--provider", "relay", "--model", "glm-4.6", "-p", "hi" });
    try expectRequest(out, relay, 1, "/v1/chat/completions", "none", "glm-4.6");
}

test "runner start: a Metask key in .env beside a non-Metask METACODES_PRESET does not sign the start in; the preset's provider answers (#748)" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var mocks = try Mocks.start();
    defer mocks.stop();
    try case.write("state/config.json", try presetConfig(a, &mocks, ""));
    try case.write("state/.env", "METACODES_PRESET=b\nPROV_B_TOKEN=sk-b\nMETASK_API_KEY=mk-file-key\n");
    const every_route_at_b = try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}/b/v1", .{try originOf(a, mocks.b)});

    const out = try case.run(&.{every_route_at_b}, &.{ "-p", "hi" });
    try expectRequest(out, mocks.b, 1, "/b/v1/chat/completions", "sk-b", "b-model");
    try testing.expectEqual(@as(usize, 1), mocks.total());
    try expectAbsent((mocks.b.lastRequest() orelse return error.NoRequestCaptured).raw, "mk-file-key");
}

test "runner start: with global_default false a directory's preset still decides, and a directory with none stops before any request" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var mocks = try Mocks.start();
    defer mocks.stop();
    var metask = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer metask.stop();
    for ([_][]const u8{ "work/x/.git", "work/z/.git" }) |dir| try case.tmp.dir.createDirPath(testing.io, dir);
    const x = try case.path("work/x");
    const z = try case.path("work/z");
    try case.write("state/config.json", try presetConfig(a, &mocks, try std.fmt.allocPrint(a,
        \\, "directory_presets": {{"{s}": "a"}}, "global_selection": {{"target": {{"kind": "auto_route", "selector": "c-model"}}, "scope": "global"}}, "global_default": false
    , .{x})));
    try case.write("state/.env", "METACODES_PROVIDER=prov-c\nPROV_C_TOKEN=sk-c\n");

    try expectRequest(try case.runIn(x, &provider_keys, &.{ "-p", "hi" }), mocks.a, 1, "/a/v1/chat/completions", "sk-a", "a-model");

    const every_global_level = provider_keys ++ [_][]const u8{
        "METASK_API_KEY=mk-never-sent",
        try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}", .{try metask.urlOwned(a)}),
    };
    const unchosen = try case.runIn(z, &every_global_level, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ unchosen.exit_code, unchosen.stderr });
    try testing.expectEqual(@as(i32, 2), unchosen.exit_code);
    try expectContains(unchosen.stderr, try std.fmt.allocPrint(a, "error: {s} remembers no preset, and {s} sets \"global_default\": false, so nothing is chosen for this directory.\n", .{ z, try case.path("state/config.json") }));
    try testing.expectEqual(@as(usize, 1), mocks.total());
    try testing.expectEqual(@as(usize, 0), metask.requestCount());
    try testing.expectEqual(@as(usize, 0), mocks.c.requestCount());
}

test "runner start: with no provider decided -p stops non-zero, sends nothing and creates no session directory" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var server = try harness.MockServer.startRepeatingStatus("{\"data\":[]}", "HTTP/1.1 200 OK", "");
    defer server.stop();
    const base_url = try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}", .{try originOf(a, server)});

    const run = try case.run(&.{base_url}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ run.exit_code, run.stderr });
    try testing.expect(run.exit_code != 0);
    try expectContains(run.stderr, "Authentication required.");
    try testing.expectEqual(@as(usize, 0), server.requestCount());
    try testing.expectEqual(@as(usize, 0), try case.sessionDirectories());
}

test "runner start: an auth.json holding only an OAuth sign-in, no key and no model, stops -p, sends nothing and creates no session directory" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var server = try harness.MockServer.startRepeatingStatus("{\"data\":[]}", "HTTP/1.1 200 OK", "");
    defer server.stop();
    const base_url = try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}", .{try originOf(a, server)});
    try case.write("state/auth.json", try std.fmt.allocPrint(a,
        \\{{"oauth":{{"access_token":"at-incomplete","refresh_token":"rt-incomplete","token_type":"Bearer","expires_at":{d}}}}}
    , .{core.util_time.nowUnix() + 86_400}));
    const auth_path = try std.fs.path.joinZ(a, &.{ case.state, "auth.json" });
    _ = @import("platform").fs.chmod(auth_path.ptr, 0o600);

    const run = try case.run(&.{base_url}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ run.exit_code, run.stderr });
    try testing.expect(run.exit_code != 0);
    try expectContains(run.stderr, "Metask login is incomplete.");
    try expectAbsent(run.stderr, "at-incomplete");
    try testing.expectEqual(@as(usize, 0), server.requestCount());
    try testing.expectEqual(@as(usize, 0), try case.sessionDirectories());
}

test "runner start: --resume of an unknown session exits 1 naming it before anything starts, and creates no session directory" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var server = try harness.MockServer.startRepeatingStatus("{\"data\":[]}", "HTTP/1.1 200 OK", "");
    defer server.stop();

    const env: []const []const u8 = &.{
        "METASK_API_KEY=mk-resume",
        try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}", .{try originOf(a, server)}),
    };
    const run = try case.run(env, &.{ "-p", "hi", "--resume", "nosuchsession" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ run.exit_code, run.stderr });
    try testing.expectEqual(@as(i32, 1), run.exit_code);
    try expectContains(run.stderr, "error: --resume: no session matching 'nosuchsession' (0 sessions in this directory).");
    try testing.expectEqual(@as(usize, 0), server.requestCount());
    try testing.expectEqual(@as(usize, 0), try case.sessionDirectories());

    const bare = try case.run(env, &.{ "--resume", "nosuchsession" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ bare.exit_code, bare.stderr });
    try testing.expectEqual(@as(i32, 2), bare.exit_code);
    try expectContains(bare.stderr, "error: no prompt: pass -p <prompt>");
    try testing.expectEqual(@as(usize, 0), server.requestCount());
    try testing.expectEqual(@as(usize, 0), try case.sessionDirectories());
}

const UNAUTHORIZED = "HTTP/1.1 401 Unauthorized";
const PAYMENT_REQUIRED = "HTTP/1.1 402 Payment Required";
const FORBIDDEN = "HTTP/1.1 403 Forbidden";
const AUTHENTICATION_BODY = "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}";
const BALANCE_BODY = "{\"error\":\"insufficient_balance\",\"message\":\"Your balance is insufficient. Please top up.\"}";
const SUSPENDED_BODY = "{\"error\":\"account_suspended\",\"message\":\"This account is suspended.\"}";
const METASK_KEY = "sk-placeholder-metask-key";
const DEEPSEEK_KEY = "sk-placeholder-deepseek-key";

fn lastLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    const start = if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |index| index + 1 else 0;
    return trimmed[start..];
}

fn expectOneRequestThenNextStep(run: Run, server: *harness.MockServer, status: []const u8, line_start: []const u8) !void {
    errdefer std.debug.print("exit {d}; requests {d}; stderr:\n{s}\n", .{ run.exit_code, server.requestCount(), run.stderr });
    try testing.expectEqual(@as(i32, 1), run.exit_code);
    try testing.expectEqual(@as(usize, 1), server.requestCount());
    const raw_error = std.mem.lastIndexOf(u8, run.stderr, status) orelse return error.RawErrorMissing;
    const line = lastLine(run.stderr);
    try testing.expect(std.mem.startsWith(u8, line, line_start));
    try testing.expect((std.mem.lastIndexOf(u8, run.stderr, line_start) orelse 0) > raw_error);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, run.stderr, line_start));
}

test "runner -p: a rejected Metask sign-in, a used-up balance and a suspended account are sent once and say what to do next" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();

    var rejected = try harness.MockServer.startRepeatingStatus(AUTHENTICATION_BODY, UNAUTHORIZED, "");
    defer rejected.stop();
    try expectOneRequestThenNextStep(try case.run(&.{
        "METASK_API_KEY=" ++ METASK_KEY,
        try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}/v1/messages", .{try originOf(a, rejected)}),
    }, &.{ "-p", "hi" }), rejected, "HTTP 401", "Your Metask sign-in is no longer valid. Sign in again: ");

    var broke = try harness.MockServer.startRepeatingStatus(BALANCE_BODY, PAYMENT_REQUIRED, "");
    defer broke.stop();
    try expectOneRequestThenNextStep(try case.run(&.{
        "METASK_API_KEY=" ++ METASK_KEY,
        try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}/v1/messages", .{try originOf(a, broke)}),
    }, &.{ "-p", "hi" }), broke, "HTTP 402", "Your Metask balance has run out. Top up your Metask account, or switch provider: --provider");

    var suspended = try harness.MockServer.startRepeatingStatus(SUSPENDED_BODY, FORBIDDEN, "");
    defer suspended.stop();
    try expectOneRequestThenNextStep(try case.run(&.{
        "METASK_API_KEY=" ++ METASK_KEY,
        try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}/v1/messages", .{try originOf(a, suspended)}),
    }, &.{ "-p", "hi" }), suspended, "HTTP 403", "Your Metask account is suspended. See to it at https://www.metask-ai.com, or switch provider: --provider");
}

test "runner -p: a provider key the provider rejects, or whose balance ran out, is sent once and names its variable, never the key" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    try case.write("state/.env", "DEEPSEEK_API_KEY=" ++ DEEPSEEK_KEY ++ "\nMETACODES_PROVIDER=deepseek\n");
    const env_path = try std.fs.path.join(a, &.{ case.state, ".env" });

    var rejected = try harness.MockServer.startRepeatingStatus(AUTHENTICATION_BODY, UNAUTHORIZED, "");
    defer rejected.stop();
    const bad_key = try case.run(&.{try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}", .{try originOf(a, rejected)})}, &.{ "-p", "hi" });
    try expectOneRequestThenNextStep(bad_key, rejected, "HTTP 401", try std.fmt.allocPrint(a, "DeepSeek rejected the API key. Check DEEPSEEK_API_KEY in {s} or your shell, then restart.", .{env_path}));
    try testing.expect(std.mem.startsWith(u8, (rejected.lastRequest() orelse return error.NoRequestCaptured).raw, "POST /chat/completions "));
    try expectAbsent(bad_key.stderr, DEEPSEEK_KEY);

    var broke = try harness.MockServer.startRepeatingStatus(BALANCE_BODY, PAYMENT_REQUIRED, "");
    defer broke.stop();
    try expectOneRequestThenNextStep(try case.run(&.{try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}", .{try originOf(a, broke)})}, &.{ "-p", "hi" }), broke, "HTTP 402", "DeepSeek reports no balance or quota left. Top up with DeepSeek, or switch provider: --provider");
}

const KEPT_MODELS = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-kept\",\"max_input_tokens\":64000,\"max_tokens\":8000}]}";
const UNCHOSEN = "error: This headless run has no chosen model for the Metask sign-in: start with --model <id>, or open metacodes once in a terminal to choose a default model.";
const LISTING_KEY = "sk-unit-metask-listing-1276";

fn listingRequests(server: *harness.MockServer) usize {
    var count: usize = 0;
    for (0..server.requestCount()) |index| {
        const captured = server.requestAt(index) orelse continue;
        if (std.mem.startsWith(u8, requestLine(captured), "GET /v1/models")) count += 1;
    }
    return count;
}

fn expectListingThenTurn(run: Run, server: *harness.MockServer, bearer: []const u8, model: []const u8) !void {
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ run.exit_code, run.stderr });
    try testing.expectEqual(@as(i32, 0), run.exit_code);
    try testing.expectEqual(@as(usize, 2), server.requestCount());
    const listing = server.requestAt(0) orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(listing), "GET /v1/models"));
    var auth_buf: [256]u8 = undefined;
    const authorization = try std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{bearer});
    try testing.expectEqualStrings(authorization, headerValue(listing, "authorization") orelse "");
    const turn = server.requestAt(1) orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
    try testing.expectEqualStrings(authorization, headerValue(turn, "authorization") orelse "");
    var model_buf: [128]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&model_buf, "\"{s}\"", .{model}), turn.jsonField("model") orelse "");
}

fn closedOrigin(a: std.mem.Allocator) ![]const u8 {
    const listener = try @import("platform").net.listenLoopback(0, 1);
    const port = listener.port;
    @import("platform").net.closeSocket(listener.sock);
    return std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{port});
}

fn keptSessionListing(case: *Case, gateway: []const u8) ?[]u8 {
    return core.api_metask_listing.kept(testing.allocator, case.state, .{ .session = .{ .gateway = gateway, .bearer = "" } });
}

test "runner start #1276: a Metask session with no chosen model and no DeepSeek model listed stops -p, with and without --provider metask, after the listing and before any turn" {
    for ([_][]const []const u8{ &.{ "-p", "hi" }, &.{ "--provider", "metask", "-p", "hi" } }) |args| {
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        const a = case.arena();
        var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
        defer gateway.stop();
        try case.storeSession(try originOf(a, gateway));

        const out = try case.runProbing(&.{}, args);
        try testing.expectEqual(@as(i32, 2), out.exit_code);
        try expectContains(out.stderr, UNCHOSEN);
        try expectAbsent(out.stderr, SESSION_TOKEN);
        try testing.expectEqual(@as(usize, 1), gateway.requestCount());
        try testing.expectEqual(@as(usize, 1), listingRequests(gateway));
    }
}

const DEEPSEEK_V4_PRO_MODELS = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5\",\"max_input_tokens\":200000,\"max_tokens\":32000},{\"id\":\"deepseek-v3.2\",\"max_input_tokens\":128000,\"max_tokens\":8000},{\"id\":\"deepseek-v4-pro\",\"max_input_tokens\":128000,\"max_tokens\":8000}]}";
const OTHER_DEEPSEEK_MODELS = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5\",\"max_input_tokens\":200000,\"max_tokens\":32000},{\"id\":\"deepseek-v3.2\",\"max_input_tokens\":128000,\"max_tokens\":8000},{\"id\":\"deepseek-r2\",\"max_input_tokens\":128000,\"max_tokens\":8000}]}";

test "runner start: a Metask session with no chosen model binds deepseek-v4-pro for -p, with and without --provider metask, when the gateway lists it" {
    for ([_][]const []const u8{ &.{ "-p", "hi" }, &.{ "--provider", "metask", "-p", "hi" } }) |args| {
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        const a = case.arena();
        var gateway = try harness.MockServer.startCassette(&.{ DEEPSEEK_V4_PRO_MODELS, ANTHROPIC_SSE }, 0);
        defer gateway.stop();
        try case.storeSession(try originOf(a, gateway));

        const out = try case.runProbing(&.{}, args);
        try expectListingThenTurn(out, gateway, SESSION_TOKEN, "deepseek-v4-pro");
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, "No model was chosen; started on deepseek-v4-pro. /model chooses another.\n"));
        try expectAbsent(out.stderr, UNCHOSEN);
        try expectAbsent(out.stderr, SESSION_TOKEN);
    }
}

test "runner start: a Metask session with no chosen model binds the first listed deepseek model for -p when deepseek-v4-pro is not listed" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ OTHER_DEEPSEEK_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));

    const out = try case.runProbing(&.{}, &.{ "-p", "hi" });
    try expectListingThenTurn(out, gateway, SESSION_TOKEN, "deepseek-v3.2");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, "No model was chosen; started on deepseek-v3.2. /model chooses another.\n"));
    try expectAbsent(out.stderr, UNCHOSEN);
}

const MIXED_CASE_DEEPSEEK_MODELS = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5\",\"max_input_tokens\":200000,\"max_tokens\":32000},{\"id\":\"DeepSeek-V3.2\",\"max_input_tokens\":128000,\"max_tokens\":8000},{\"id\":\"deepseek-r2\",\"max_input_tokens\":128000,\"max_tokens\":8000}]}";

test "runner start: a Metask session with no chosen model matches the deepseek prefix in any case for -p" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ MIXED_CASE_DEEPSEEK_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));

    const out = try case.runProbing(&.{}, &.{ "-p", "hi" });
    try expectListingThenTurn(out, gateway, SESSION_TOKEN, "DeepSeek-V3.2");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, "No model was chosen; started on DeepSeek-V3.2. /model chooses another.\n"));
}

test "runner start: a Metask session with no chosen model leaves the chosen model to a later start" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ DEEPSEEK_V4_PRO_MODELS, ANTHROPIC_SSE, OTHER_DEEPSEEK_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));

    const first = try case.runProbing(&.{}, &.{ "-p", "hi" });
    try testing.expectEqual(@as(i32, 0), first.exit_code);
    try testing.expectEqualStrings("\"deepseek-v4-pro\"", (gateway.requestAt(1) orelse return error.NoRequestCaptured).jsonField("model") orelse "");
    const second = try case.runProbing(&.{}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ second.exit_code, second.stderr });
    try testing.expectEqual(@as(i32, 0), second.exit_code);
    try testing.expectEqual(@as(usize, 4), gateway.requestCount());
    try testing.expectEqualStrings("\"deepseek-v3.2\"", (gateway.requestAt(3) orelse return error.NoRequestCaptured).jsonField("model") orelse "");
}

test "runner start: serve on a Metask session with no chosen model lists the gateway and keeps serving on a DeepSeek model, and stops with exit 2 when none is listed" {
    {
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        const a = case.arena();
        var gateway = try harness.MockServer.startCassette(&.{DEEPSEEK_V4_PRO_MODELS}, 0);
        defer gateway.stop();
        try case.storeSession(try originOf(a, gateway));
        const stderr_path = try case.path("serve.stderr");
        if (try case.runCliBriefly(&.{"METACODES_TUI=zig"}, &.{ "serve", "0" }, 8_000, stderr_path)) |out| {
            std.debug.print("serve exited {d}\n", .{out.exit_code});
            return error.ServeExited;
        }
        try testing.expectEqual(@as(usize, 1), listingRequests(gateway));
        const stderr = try case.tmp.dir.readFileAlloc(testing.io, "serve.stderr", a, .limited(1 << 20));
        errdefer std.debug.print("serve stderr:\n{s}\n", .{stderr});
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, stderr, "No model was chosen; started on deepseek-v4-pro. /model chooses another.\n"));
    }
    {
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        const a = case.arena();
        var gateway = try harness.MockServer.startCassette(&.{GATEWAY_MODELS}, 0);
        defer gateway.stop();
        try case.storeSession(try originOf(a, gateway));
        const out = (try case.runCliBriefly(&.{"METACODES_TUI=zig"}, &.{ "serve", "0" }, 60_000, try case.path("serve.stderr"))) orelse return error.ServeKeptRunning;
        const stderr = try case.tmp.dir.readFileAlloc(testing.io, "serve.stderr", a, .limited(1 << 20));
        errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, stderr });
        try testing.expectEqual(@as(i32, 2), out.exit_code);
        try expectContains(stderr, UNCHOSEN);
        try expectAbsent(stderr, "No model was chosen");
        try testing.expectEqual(@as(usize, 1), listingRequests(gateway));
    }
}
test "runner start #1276: --provider metask with a Metask key and no model lists the key's gateway with the key, once, and binds its first model" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    for ([_][]const []const u8{
        &.{ "--provider", "metask", "--base-url", origin, "-p", "hi" },
    }) |args| {
        const out = try case.runProbing(&.{"METASK_API_KEY=" ++ LISTING_KEY}, args);
        try expectListingThenTurn(out, gateway, LISTING_KEY, "glm-5");
        try expectAbsent(out.stderr, LISTING_KEY);
    }
    const models = try std.fs.path.join(a, &.{ case.state, "cache", "models" });
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, models, .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    var files: usize = 0;
    while (try it.next(testing.io)) |entry| {
        const bytes = try dir.readFileAlloc(testing.io, entry.name, a, .limited(1 << 20));
        try expectAbsent(bytes, LISTING_KEY);
        files += 1;
    }
    try testing.expectEqual(@as(usize, 1), files);
}

fn expectDefaultTurnWithoutListing(run: Run, server: *harness.MockServer, key: []const u8) !void {
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ run.exit_code, run.stderr });
    try testing.expectEqual(@as(i32, 0), run.exit_code);
    try testing.expectEqual(@as(usize, 0), listingRequests(server));
    try testing.expectEqual(@as(usize, 1), server.requestCount());
    const turn = server.requestAt(0) orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
    var auth_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{key}), headerValue(turn, "authorization") orelse "");
    try testing.expectEqualStrings("\"claude-opus-4-6\"", turn.jsonField("model") orelse "");
}

fn startNamingTheAlias(probing: bool, env: []const []const u8, config_json: ?[]const u8, args: []const []const u8) !void {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    if (config_json) |text| try case.write("state/config.json", text);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, args);
    try argv.appendSlice(a, &.{ "--base-url", origin, "-p", "hi" });
    const out = if (probing) try case.runProbing(env, argv.items) else try case.run(env, argv.items);
    try expectDefaultTurnWithoutListing(out, gateway, LISTING_KEY);
    try expectAbsent(out.stderr, LISTING_KEY);
}

test "runner start #1276: --provider anthropic with a key and no model starts on claude-opus-4-6 and sends no listing request" {
    try startNamingTheAlias(false, &.{}, null, &.{ "--provider", "anthropic", "--api-key", LISTING_KEY });
}

test "runner start #1276: METACODES_PROVIDER=anthropic in the shell with a key and no model starts on claude-opus-4-6 and sends no listing request" {
    try startNamingTheAlias(false, &.{ "METACODES_PROVIDER=anthropic", "METASK_API_KEY=" ++ LISTING_KEY }, null, &.{});
}

test "runner start #1276: naming the anthropic alias with probing allowed sends no GET /v1/models, by flag and by the shell" {
    try startNamingTheAlias(true, &.{}, null, &.{ "--provider", "anthropic", "--api-key", LISTING_KEY });
    try startNamingTheAlias(true, &.{ "METACODES_PROVIDER=anthropic", "METASK_API_KEY=" ++ LISTING_KEY }, null, &.{});
}

test "runner start #1276: METACODES_PROVIDER=anthropic in .env beside its key takes the historical key route, which lists nothing and keeps its default model" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer gateway.stop();
    try case.write("state/.env", "METACODES_PROVIDER=anthropic\nMETASK_API_KEY=" ++ LISTING_KEY ++ "\n");
    const out = try case.run(&.{}, &.{ "--base-url", try originOf(a, gateway), "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 0), listingRequests(gateway));
    try testing.expectEqual(@as(usize, 1), gateway.requestCount());
    const turn = gateway.requestAt(0) orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"claude-sonnet-4-20250514\"", turn.jsonField("model") orelse "");
    try expectAbsent(out.stderr, "no model is chosen");
}

test "runner start #1276: a preset whose route is the anthropic alias's Claude model starts on it and sends no listing request" {
    try startNamingTheAlias(false, &.{}, "{\"presets\":{\"claude\":{\"target\":{\"kind\":\"auto_route\",\"selector\":\"claude-opus-4-6\"}}}}", &.{ "--preset", "claude", "--api-key", LISTING_KEY });
}

test "runner start #1276: --provider metask with a key on a gateway and no model still lists it and binds its first model" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    const out = try case.runProbing(&.{}, &.{ "--provider", "metask", "--api-key", LISTING_KEY, "--base-url", origin, "-p", "hi" });
    try expectListingThenTurn(out, gateway, LISTING_KEY, "glm-5");
}

test "runner start #1276: a Metask session started with --provider metask --base-url and no chosen model lists only the named address and stops -p when it lists no DeepSeek model" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var stored = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer stored.stop();
    var named = try harness.MockServer.startCassette(&.{ KEPT_MODELS, ANTHROPIC_SSE }, 0);
    defer named.stop();
    try case.storeSession(try originOf(a, stored));

    const out = try case.runProbing(&.{}, &.{ "--provider", "metask", "--base-url", try originOf(a, named), "-p", "hi" });
    try testing.expectEqual(@as(i32, 2), out.exit_code);
    try expectContains(out.stderr, UNCHOSEN);
    try testing.expectEqual(@as(usize, 0), stored.requestCount());
    try testing.expectEqual(@as(usize, 1), named.requestCount());
    try testing.expectEqual(@as(usize, 1), listingRequests(named));
}
test "runner start #1276: a Metask session whose gateway does not list uses the list kept on this machine, and METACODES_NO_PROBE uses it without asking" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var failing = try harness.MockServer.startHttpCassette(&.{ "{\"error\":\"unavailable\"}", ANTHROPIC_SSE }, &.{ "HTTP/1.1 503 Service Unavailable", "HTTP/1.1 200 OK" });
    defer failing.stop();
    const origin = try originOf(a, failing);
    try case.storeSession(origin);
    try case.write("state/auth.json", "{\"selected_model\":\"glm-kept\"}");
    core.api_metask_listing.keep(testing.allocator, case.state, .{ .session = .{ .gateway = origin, .bearer = "" } }, KEPT_MODELS);

    const out = try case.runProbing(&.{}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 2), failing.requestCount());
    try testing.expect(std.mem.startsWith(u8, requestLine(failing.requestAt(0).?), "GET /v1/models"));
    const turn = failing.requestAt(1).?;
    try testing.expectEqualStrings("\"glm-kept\"", turn.jsonField("model") orelse "");
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(turn, "authorization") orelse "");

    var quiet = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer quiet.stop();
    const quiet_origin = try originOf(a, quiet);
    try case.storeSession(quiet_origin);
    try case.write("state/auth.json", "{\"selected_model\":\"glm-kept\"}");
    core.api_metask_listing.keep(testing.allocator, case.state, .{ .session = .{ .gateway = quiet_origin, .bearer = "" } }, KEPT_MODELS);
    const offline = try case.run(&.{}, &.{ "-p", "hi" });
    try expectRequest(offline, quiet, 2, "/v1/messages", SESSION_TOKEN, "glm-kept");
    try testing.expect(std.mem.startsWith(u8, requestLine(quiet.requestAt(0).?), "GET /v1/models"));
}

test "runner start #1276: with no model list and no kept copy, -p and serve stop with exit 2 and send nothing" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    try case.storeSession(try closedOrigin(a));
    for ([_][]const []const u8{ &.{ "-p", "hi" }, &.{ "serve", "0" } }) |args| {
        const out = if (std.mem.eql(u8, args[0], "-p")) try case.runProbing(&.{}, args) else try case.runCli(&.{"METACODES_TUI=zig"}, args, false);
        errdefer std.debug.print("{s}: exit {d}; stderr:\n{s}\n", .{ args[0], out.exit_code, out.stderr });
        try testing.expectEqual(@as(i32, 2), out.exit_code);
        try expectContains(out.stderr, UNCHOSEN);
        try expectAbsent(out.stderr, SESSION_TOKEN);
    }
    try testing.expectEqual(@as(usize, 0), try case.sessionDirectories());

    var quiet = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer quiet.stop();
    try case.storeSession(try originOf(a, quiet));
    const offline = try case.run(&.{}, &.{ "-p", "hi" });
    try testing.expectEqual(@as(i32, 2), offline.exit_code);
    try expectContains(offline.stderr, UNCHOSEN);
    try testing.expectEqual(@as(usize, 0), quiet.requestCount());
}

test "runner start #1276: a chosen model makes no listing request of the start's own" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));
    const out = try case.runProbing(&.{}, &.{ "--model", "glm-5-air", "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 1), listingRequests(gateway));
    try testing.expectEqualStrings("\"glm-5-air\"", (gateway.lastRequest() orelse return error.NoRequestCaptured).jsonField("model") orelse "");
}

test "runner start #1276: signing out deletes the kept list, and the next start with no chosen model lists again and stops" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    try case.storeSession(origin);
    try case.write("state/auth.json", "{\"selected_model\":\"glm-5\"}");
    core.api_metask_listing.keep(testing.allocator, case.state, .{ .session = .{ .gateway = origin, .bearer = "" } }, GATEWAY_MODELS);
    const first = try case.runProbing(&.{}, &.{ "-p", "hi" });
    try testing.expectEqual(@as(i32, 0), first.exit_code);
    const kept = keptSessionListing(&case, origin) orelse return error.NotKept;
    testing.allocator.free(kept);

    const signed_out = try case.runCli(&.{}, &.{"logout"}, true);
    errdefer std.debug.print("logout exit {d}; stderr:\n{s}\n", .{ signed_out.exit_code, signed_out.stderr });
    try testing.expect(keptSessionListing(&case, origin) == null);

    try case.storeSession(origin);
    const again = try case.runProbing(&.{}, &.{ "-p", "hi" });
    try testing.expectEqual(@as(i32, 2), again.exit_code);
    try expectContains(again.stderr, UNCHOSEN);
    try testing.expectEqual(@as(usize, 3), gateway.requestCount());
    try testing.expectEqual(@as(usize, 2), listingRequests(gateway));
}
test "runner start #1276: an expired session with a chosen model is renewed once and the turn carries the renewed token" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ GATEWAY_MODELS, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    const renewed = try std.fmt.allocPrint(a,
        \\{{"access_token":"at-metask-session-two","refresh_token":"mrt-two","token_type":"bearer","expires_in":3600,"gateway_url":"{s}","models_url":"{s}/v1/models","scope":"read model:invoke"}}
    , .{ origin, origin });
    var site = try harness.MockServer.startHttpCassette(&.{renewed}, &.{"HTTP/1.1 200 OK"});
    defer site.stop();
    const expired = try std.fmt.allocPrint(a,
        \\{{"schema_version":1,"access_token":"{s}","refresh_token":"mrt-one","token_type":"bearer","expires_at":1,"scope":"read model:invoke","gateway_url":"{s}","models_url":"{s}/v1/models"}}
    , .{ SESSION_TOKEN, origin, origin });
    try case.write("state/oauth/metask.json", expired);

    const out = try case.runProbing(&.{try std.fmt.allocPrint(a, "METASK_SITE_URL={s}", .{try originOf(a, site)})}, &.{ "--model", "glm-5", "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 1), site.requestCount());
    try expectContains(site.requestAt(0).?.raw, "\"grant_type\":\"refresh_token\",\"refresh_token\":\"mrt-one\"");
    const turn = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("Bearer at-metask-session-two", headerValue(turn, "authorization") orelse "");
    try testing.expectEqualStrings("\"glm-5\"", turn.jsonField("model") orelse "");
}

const REASONING_GATEWAY_MODELS =
    "{\"object\":\"list\",\"data\":[" ++
    "{\"id\":\"hy4-flash\",\"max_input_tokens\":200000,\"max_tokens\":32000,\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}},\"reasoning\":{\"supported\":true,\"translated\":true,\"efforts\":[\"low\",\"high\"],\"default_effort\":\"high\",\"disable\":{\"supported\":true}}}}," ++
    "{\"id\":\"gemini-3.8-flash\",\"max_input_tokens\":200000,\"max_tokens\":32000,\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}}}}" ++
    "]}";

test "runner start 1A: --model and METACODES_MODEL keep auth.json reasoning_effort for same model and drop it for different model" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{
        REASONING_GATEWAY_MODELS, ANTHROPIC_SSE,
        REASONING_GATEWAY_MODELS, ANTHROPIC_SSE,
        REASONING_GATEWAY_MODELS, ANTHROPIC_SSE,
        REASONING_GATEWAY_MODELS, ANTHROPIC_SSE,
    }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    try case.storeSession(origin);
    try case.write("state/auth.json", "{\"selected_model\":\"hy4-flash\",\"reasoning_effort\":\"high\"}");

    const by_flag_diff = try case.runProbing(&.{}, &.{ "--model", "gemini-3.8-flash", "-p", "hi" });
    errdefer std.debug.print("by_flag_diff exit {d}; stderr:\n{s}\n", .{ by_flag_diff.exit_code, by_flag_diff.stderr });
    try testing.expectEqual(@as(i32, 0), by_flag_diff.exit_code);
    const turn_flag_diff = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"gemini-3.8-flash\"", turn_flag_diff.jsonField("model") orelse "");
    try testing.expect(turn_flag_diff.jsonField("thinking") == null);
    try testing.expect(turn_flag_diff.jsonField("output_config") == null);
    try testing.expect(turn_flag_diff.jsonField("reasoning_effort") == null);

    const by_env_diff = try case.runProbing(&.{"METACODES_MODEL=gemini-3.8-flash"}, &.{ "-p", "hi" });
    errdefer std.debug.print("by_env_diff exit {d}; stderr:\n{s}\n", .{ by_env_diff.exit_code, by_env_diff.stderr });
    try testing.expectEqual(@as(i32, 0), by_env_diff.exit_code);
    const turn_env_diff = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"gemini-3.8-flash\"", turn_env_diff.jsonField("model") orelse "");
    try testing.expect(turn_env_diff.jsonField("thinking") == null);
    try testing.expect(turn_env_diff.jsonField("output_config") == null);
    try testing.expect(turn_env_diff.jsonField("reasoning_effort") == null);

    const by_flag_same = try case.runProbing(&.{}, &.{ "--model", "hy4-flash", "-p", "hi" });
    errdefer std.debug.print("by_flag_same exit {d}; stderr:\n{s}\n", .{ by_flag_same.exit_code, by_flag_same.stderr });
    try testing.expectEqual(@as(i32, 0), by_flag_same.exit_code);
    const turn_flag_same = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"hy4-flash\"", turn_flag_same.jsonField("model") orelse "");
    try testing.expectEqualStrings("{\"type\":\"adaptive\"}", turn_flag_same.jsonField("thinking") orelse "");
    try testing.expectEqualStrings("{\"effort\":\"high\"}", turn_flag_same.jsonField("output_config") orelse "");

    const by_env_same = try case.runProbing(&.{"METACODES_MODEL=hy4-flash"}, &.{ "-p", "hi" });
    errdefer std.debug.print("by_env_same exit {d}; stderr:\n{s}\n", .{ by_env_same.exit_code, by_env_same.stderr });
    try testing.expectEqual(@as(i32, 0), by_env_same.exit_code);
    const turn_env_same = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"hy4-flash\"", turn_env_same.jsonField("model") orelse "");
    try testing.expectEqualStrings("{\"type\":\"adaptive\"}", turn_env_same.jsonField("thinking") orelse "");
    try testing.expectEqualStrings("{\"effort\":\"high\"}", turn_env_same.jsonField("output_config") orelse "");
}

const MIXED_CASE_GATEWAY_MODELS =
    "{\"object\":\"list\",\"data\":[" ++
    "{\"id\":\"DeepSeek-V4.1-Flash-1017\",\"max_input_tokens\":200000,\"max_tokens\":32000,\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}},\"reasoning\":{\"supported\":true,\"translated\":true,\"efforts\":[\"low\",\"medium\",\"high\",\"max\"],\"disable\":{\"supported\":true}}}}," ++
    "{\"id\":\"gpt-5.3-codex\",\"max_input_tokens\":200000,\"max_tokens\":32000,\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true},\"chat_completions\":{\"supported\":true}},\"reasoning\":{\"supported\":true,\"translated\":true,\"efforts\":[\"low\",\"medium\",\"high\",\"max\"],\"disable\":{\"supported\":true}}}}" ++
    "]}";

test "runner start 1A inferred direct route: direct OpenAI drops auth.json effort while --provider metask --openai-protocol chat keeps it" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var direct = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer direct.stop();
    const direct_url = try std.fmt.allocPrint(a, "{s}/v1/chat/completions", .{try originOf(a, direct)});
    try case.write("state/auth.json", "{\"selected_model\":\"gpt-5.3-codex\",\"reasoning_effort\":\"max\"}");

    const direct_run = try case.run(&.{}, &.{ "--api-key", "sk-openai-test", "--base-url", direct_url, "--openai-protocol", "chat", "--model", "gpt-5.3-codex", "-p", "hi" });
    errdefer std.debug.print("direct_run exit {d}; stderr:\n{s}\n", .{ direct_run.exit_code, direct_run.stderr });
    try testing.expectEqual(@as(i32, 0), direct_run.exit_code);
    const direct_turn = direct.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"gpt-5.3-codex\"", direct_turn.jsonField("model") orelse "");
    try testing.expect(direct_turn.jsonField("reasoning_effort") == null);
    try testing.expect(direct_turn.jsonField("reasoning") == null);

    var gateway = try harness.MockServer.startCassette(&.{ MIXED_CASE_GATEWAY_MODELS, OPENAI_SSE }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    try case.storeSession(origin);

    const metask_chat = try case.runProbing(&.{}, &.{ "--provider", "metask", "--openai-protocol", "chat", "--model", "gpt-5.3-codex", "-p", "hi" });
    errdefer std.debug.print("metask_chat exit {d}; stderr:\n{s}\n", .{ metask_chat.exit_code, metask_chat.stderr });
    try testing.expectEqual(@as(i32, 0), metask_chat.exit_code);
    const metask_turn = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"gpt-5.3-codex\"", metask_turn.jsonField("model") orelse "");
    try testing.expectEqualStrings("\"max\"", metask_turn.jsonField("reasoning_effort") orelse "");
}

test "runner start 1A byte-exact: case-mismatched --model and METACODES_MODEL drop auth.json reasoning_effort while exact case keeps it" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{
        MIXED_CASE_GATEWAY_MODELS, ANTHROPIC_SSE,
        MIXED_CASE_GATEWAY_MODELS, ANTHROPIC_SSE,
        MIXED_CASE_GATEWAY_MODELS, ANTHROPIC_SSE,
    }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    try case.storeSession(origin);
    try case.write("state/auth.json", "{\"selected_model\":\"DeepSeek-V4.1-Flash-1017\",\"reasoning_effort\":\"max\"}");

    const by_flag_mismatch = try case.runProbing(&.{}, &.{ "--model", "deepseek-v4.1-flash-1017", "-p", "hi" });
    errdefer std.debug.print("by_flag_mismatch exit {d}; stderr:\n{s}\n", .{ by_flag_mismatch.exit_code, by_flag_mismatch.stderr });
    try testing.expectEqual(@as(i32, 0), by_flag_mismatch.exit_code);
    const turn_flag_mismatch = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"deepseek-v4.1-flash-1017\"", turn_flag_mismatch.jsonField("model") orelse "");
    try testing.expect(turn_flag_mismatch.jsonField("thinking") == null);
    try testing.expect(turn_flag_mismatch.jsonField("output_config") == null);
    try testing.expect(turn_flag_mismatch.jsonField("reasoning_effort") == null);

    const by_env_mismatch = try case.runProbing(&.{"METACODES_MODEL=deepseek-v4.1-flash-1017"}, &.{ "-p", "hi" });
    errdefer std.debug.print("by_env_mismatch exit {d}; stderr:\n{s}\n", .{ by_env_mismatch.exit_code, by_env_mismatch.stderr });
    try testing.expectEqual(@as(i32, 0), by_env_mismatch.exit_code);
    const turn_env_mismatch = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"deepseek-v4.1-flash-1017\"", turn_env_mismatch.jsonField("model") orelse "");
    try testing.expect(turn_env_mismatch.jsonField("thinking") == null);
    try testing.expect(turn_env_mismatch.jsonField("output_config") == null);
    try testing.expect(turn_env_mismatch.jsonField("reasoning_effort") == null);

    const by_flag_exact = try case.runProbing(&.{}, &.{ "--model", "DeepSeek-V4.1-Flash-1017", "-p", "hi" });
    errdefer std.debug.print("by_flag_exact exit {d}; stderr:\n{s}\n", .{ by_flag_exact.exit_code, by_flag_exact.stderr });
    try testing.expectEqual(@as(i32, 0), by_flag_exact.exit_code);
    const turn_flag_exact = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"DeepSeek-V4.1-Flash-1017\"", turn_flag_exact.jsonField("model") orelse "");
    try testing.expectEqualStrings("{\"type\":\"adaptive\"}", turn_flag_exact.jsonField("thinking") orelse "");
    try testing.expectEqualStrings("{\"effort\":\"max\"}", turn_flag_exact.jsonField("output_config") orelse "");
}

test "runner start 1B: Metask preset and global_selection with null effort do not inherit auth.json reasoning_effort" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{
        REASONING_GATEWAY_MODELS, REASONING_GATEWAY_MODELS, ANTHROPIC_SSE,
        REASONING_GATEWAY_MODELS, REASONING_GATEWAY_MODELS, ANTHROPIC_SSE,
        REASONING_GATEWAY_MODELS, REASONING_GATEWAY_MODELS, ANTHROPIC_SSE,
        REASONING_GATEWAY_MODELS, REASONING_GATEWAY_MODELS, ANTHROPIC_SSE,
    }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    const endpoint = try std.fmt.allocPrint(a, "{s}/v1/messages", .{origin});
    try case.storeSession(origin);
    try case.write("state/auth.json", "{\"selected_model\":\"hy4-flash\",\"reasoning_effort\":\"high\"}");

    const hy4_offer = core.provider_ids.OfferId.derive(.{
        .provider_id = core.provider_ids.Slug.lit("metask"),
        .channel_id = core.provider_ids.Slug.lit("default"),
        .protocol = "anthropic_messages",
        .endpoint_url = endpoint,
        .request_model_id = "hy4-flash",
    });
    const gem_offer = core.provider_ids.OfferId.derive(.{
        .provider_id = core.provider_ids.Slug.lit("metask"),
        .channel_id = core.provider_ids.Slug.lit("default"),
        .protocol = "anthropic_messages",
        .endpoint_url = endpoint,
        .request_model_id = "gemini-3.8-flash",
    });
    const hy4_id = hy4_offer.render();
    const gem_id = gem_offer.render();

    try case.write("state/config.json", try std.fmt.allocPrint(a,
        \\{{"presets":{{
        \\  "same":{{"target":{{"kind":"pinned_offer","offer_id":"{s}","offer_revision":1}},"controls":{{}}}},
        \\  "other":{{"target":{{"kind":"pinned_offer","offer_id":"{s}","offer_revision":1}},"controls":{{}}}}
        \\}}}}
    , .{ &hy4_id, &gem_id }));

    const preset_same = try case.runProbing(&.{}, &.{ "--preset", "same", "-p", "hi" });
    errdefer std.debug.print("preset_same exit {d}; stderr:\n{s}\n", .{ preset_same.exit_code, preset_same.stderr });
    try testing.expectEqual(@as(i32, 0), preset_same.exit_code);
    const turn_preset_same = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"hy4-flash\"", turn_preset_same.jsonField("model") orelse "");
    try testing.expect(turn_preset_same.jsonField("thinking") == null);
    try testing.expect(turn_preset_same.jsonField("output_config") == null);
    try testing.expect(turn_preset_same.jsonField("reasoning_effort") == null);

    const preset_other = try case.runProbing(&.{}, &.{ "--preset", "other", "-p", "hi" });
    errdefer std.debug.print("preset_other exit {d}; stderr:\n{s}\n", .{ preset_other.exit_code, preset_other.stderr });
    try testing.expectEqual(@as(i32, 0), preset_other.exit_code);
    const turn_preset_other = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"gemini-3.8-flash\"", turn_preset_other.jsonField("model") orelse "");
    try testing.expect(turn_preset_other.jsonField("thinking") == null);
    try testing.expect(turn_preset_other.jsonField("output_config") == null);
    try testing.expect(turn_preset_other.jsonField("reasoning_effort") == null);

    {
        var store = try core.provider_config_store.Store.initHome(a, case.state);
        defer store.deinit();
        _ = try core.provider_config_store.setGlobalSelection(&store, core.provider_selection.RuntimeSelection.pinned(hy4_offer, 1, .global), null, null);
    }
    const global_same = try case.runProbing(&.{}, &.{ "-p", "hi" });
    errdefer std.debug.print("global_same exit {d}; stderr:\n{s}\n", .{ global_same.exit_code, global_same.stderr });
    try testing.expectEqual(@as(i32, 0), global_same.exit_code);
    const turn_global_same = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"hy4-flash\"", turn_global_same.jsonField("model") orelse "");
    try testing.expect(turn_global_same.jsonField("thinking") == null);
    try testing.expect(turn_global_same.jsonField("output_config") == null);
    try testing.expect(turn_global_same.jsonField("reasoning_effort") == null);

    {
        var store = try core.provider_config_store.Store.initHome(a, case.state);
        defer store.deinit();
        _ = try core.provider_config_store.setGlobalSelection(&store, core.provider_selection.RuntimeSelection.pinned(gem_offer, 1, .global), null, null);
    }
    const global_other = try case.runProbing(&.{}, &.{ "-p", "hi" });
    errdefer std.debug.print("global_other exit {d}; stderr:\n{s}\n", .{ global_other.exit_code, global_other.stderr });
    try testing.expectEqual(@as(i32, 0), global_other.exit_code);
    const turn_global_other = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("\"gemini-3.8-flash\"", turn_global_other.jsonField("model") orelse "");
    try testing.expect(turn_global_other.jsonField("thinking") == null);
    try testing.expect(turn_global_other.jsonField("output_config") == null);
    try testing.expect(turn_global_other.jsonField("reasoning_effort") == null);
}

const GLM_FLASH_NICE = "GLM-5.3-Flash-Nice";

fn chatOnlyListing(comptime messages_endpoint: []const u8) []const u8 {
    return "{\"object\":\"list\",\"has_more\":false,\"data\":[" ++
        "{\"id\":\"GLM-5.3-Flash-Nice\",\"object\":\"model\",\"created\":1756771200,\"owned_by\":\"metask\",\"display_name\":\"GLM-5.3-Flash-Nice\",\"type\":\"model\"," ++
        "\"capabilities\":{\"audio_input\":{\"supported\":false},\"audio_output\":{\"supported\":false}," ++
        "\"endpoints\":{\"videos\":{\"supported\":false}," ++ messages_endpoint ++ "\"responses\":{\"supported\":false},\"embeddings\":{\"supported\":false},\"audio_speech\":{\"supported\":false},\"chat_completions\":{\"supported\":true},\"images_generations\":{\"supported\":false}}," ++
        "\"image_input\":{\"supported\":true},\"limits\":{\"context_window\":204798,\"max_output_tokens\":2048},\"thinking\":{\"supported\":false}}," ++
        "\"max_input_tokens\":204798,\"max_tokens\":2048}," ++
        "{\"id\":\"glm-5.3\",\"max_input_tokens\":200000,\"max_tokens\":32000,\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true},\"chat_completions\":{\"supported\":true}}}}" ++
        "]}";
}

const MESSAGES_FALSE = chatOnlyListing("\"messages\":{\"supported\":false},");
const MESSAGES_MISSING = chatOnlyListing("");
const MESSAGES_UNKNOWN = chatOnlyListing("\"messages\":{\"supported\":\"unknown\"},");
const MESSAGES_STALE = "{\"object\":\"list\",\"data\":[{\"id\":\"GLM-5.3-Flash-Nice\",\"max_input_tokens\":204798,\"max_tokens\":2048,\"capabilities\":{\"endpoints\":{\"messages\":{\"supported\":true}}}}]}";

fn messagesRequests(server: *harness.MockServer) usize {
    var count: usize = 0;
    for (0..server.requestCount()) |index| {
        const captured = server.requestAt(index) orelse continue;
        if (std.mem.indexOf(u8, requestLine(captured), "/v1/messages") != null) count += 1;
    }
    return count;
}

fn chatTurns(server: *harness.MockServer) usize {
    var count: usize = 0;
    for (0..server.requestCount()) |index| {
        const captured = server.requestAt(index) orelse continue;
        if (std.mem.startsWith(u8, requestLine(captured), "POST /v1/chat/completions ")) count += 1;
    }
    return count;
}

fn expectChatTurn(run: Run, gateway: *harness.MockServer, model: []const u8) !void {
    errdefer {
        std.debug.print("exit {d}; stderr:\n{s}\n", .{ run.exit_code, run.stderr });
        for (0..gateway.requestCount()) |index| std.debug.print("request {d}: {s}\n", .{ index, requestLine(gateway.requestAt(index).?) });
    }
    try testing.expectEqual(@as(usize, 0), messagesRequests(gateway));
    try testing.expectEqual(@as(i32, 0), run.exit_code);
    try testing.expectEqual(@as(usize, 1), chatTurns(gateway));
    const turn = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/chat/completions "));
    try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(turn, "authorization") orelse "");
    var model_buf: [128]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&model_buf, "\"{s}\"", .{model}), turn.jsonField("model") orelse "");
}

fn sessionChatRun(listing: []const u8, args: []const []const u8, selected: ?[]const u8) !void {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ listing, OPENAI_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));
    if (selected) |model| try case.write("state/auth.json", try std.fmt.allocPrint(a, "{{\"selected_model\":\"{s}\"}}", .{model}));
    const out = try case.runProbing(&.{}, args);
    try expectChatTurn(out, gateway, GLM_FLASH_NICE);
    try testing.expectEqual(@as(usize, 1), listingRequests(gateway));
}

test "runner start #1559: a Metask session restarted on the chat-only model its sign-in chose sends the turn to /v1/chat/completions, never /v1/messages" {
    try sessionChatRun(MESSAGES_FALSE, &.{ "-p", "hi" }, GLM_FLASH_NICE);
}

test "runner start #1559: -p --model a chat-only Metask model on a session sends the turn to /v1/chat/completions" {
    try sessionChatRun(MESSAGES_FALSE, &.{ "--model", GLM_FLASH_NICE, "-p", "hi" }, null);
}

test "runner start #1559: --provider metask --model a chat-only model on a session sends the turn to /v1/chat/completions, and --verbose names that endpoint" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ MESSAGES_FALSE, OPENAI_SSE }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    try case.storeSession(origin);
    const out = try case.runProbing(&.{}, &.{ "--provider", "metask", "--model", GLM_FLASH_NICE, "--verbose", "-p", "hi" });
    try expectChatTurn(out, gateway, GLM_FLASH_NICE);
    try expectContains(out.stderr, "[openai_chat]");
    try expectContains(out.stderr, try std.fmt.allocPrint(a, "endpoint {s}/v1/chat/completions", .{origin}));
}

test "runner start #1559: a chat-only model whose catalog entry has no messages field goes to /v1/chat/completions" {
    try sessionChatRun(MESSAGES_MISSING, &.{ "--provider", "metask", "--model", GLM_FLASH_NICE, "-p", "hi" }, null);
}

test "runner start #1559: a chat-only model whose catalog entry says messages is unknown goes to /v1/chat/completions" {
    try sessionChatRun(MESSAGES_UNKNOWN, &.{ "--model", GLM_FLASH_NICE, "-p", "hi" }, null);
}

test "runner start #1559: a /model default pinned to the chat-only model's Chat offer starts on /v1/chat/completions" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ MESSAGES_FALSE, MESSAGES_FALSE, OPENAI_SSE }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    {
        const host = try core.provider_host.Host.create(testing.allocator);
        defer host.destroy();
        try host.ingestMetask(origin, MESSAGES_FALSE, .messages_and_chat);
        var pinned: ?core.provider_selection.RuntimeSelection = null;
        for (host.kernel.catalogSnapshot().items()) |item| {
            if (item.provider_id.eqlText("metask") and std.mem.eql(u8, item.request_model_id, GLM_FLASH_NICE)) {
                try testing.expectEqualStrings("openai_chat", item.protocol);
                pinned = core.provider_selection.RuntimeSelection.pinned(item.offer_id, item.offer_revision, .global);
            }
        }
        var store = try core.provider_config_store.Store.initHome(a, case.state);
        defer store.deinit();
        _ = try core.provider_config_store.setGlobalSelection(&store, pinned orelse return error.NoChatOffer, null, null);
    }
    try case.storeSession(origin);
    const out = try case.runProbing(&.{}, &.{ "-p", "hi" });
    try expectChatTurn(out, gateway, GLM_FLASH_NICE);
}

test "runner start #1559: the gateway's current list wins over a kept list that still offered the model on Messages" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ MESSAGES_FALSE, OPENAI_SSE }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    try case.storeSession(origin);
    try case.write("state/auth.json", "{\"selected_model\":\"" ++ GLM_FLASH_NICE ++ "\"}");
    core.api_metask_listing.keep(testing.allocator, case.state, .{ .session = .{ .gateway = origin, .bearer = "" } }, MESSAGES_STALE);
    const out = try case.runProbing(&.{}, &.{ "-p", "hi" });
    try expectChatTurn(out, gateway, GLM_FLASH_NICE);
    const kept = keptSessionListing(&case, origin) orelse return error.NotKept;
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings(MESSAGES_FALSE, kept);
}

test "runner start #1559: when the gateway does not answer with a model list, the kept chat-only list routes the turn to /v1/chat/completions" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var failing = try harness.MockServer.startHttpCassette(&.{ "{\"error\":\"unavailable\"}", OPENAI_SSE }, &.{ "HTTP/1.1 503 Service Unavailable", "HTTP/1.1 200 OK" });
    defer failing.stop();
    const origin = try originOf(a, failing);
    try case.storeSession(origin);
    try case.write("state/auth.json", "{\"selected_model\":\"" ++ GLM_FLASH_NICE ++ "\"}");
    core.api_metask_listing.keep(testing.allocator, case.state, .{ .session = .{ .gateway = origin, .bearer = "" } }, MESSAGES_FALSE);
    const out = try case.runProbing(&.{}, &.{ "-p", "hi" });
    try expectChatTurn(out, failing, GLM_FLASH_NICE);
    try testing.expectEqual(@as(usize, 1), listingRequests(failing));

    var garbled = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer garbled.stop();
    const garbled_origin = try originOf(a, garbled);
    try case.storeSession(garbled_origin);
    core.api_metask_listing.keep(testing.allocator, case.state, .{ .session = .{ .gateway = garbled_origin, .bearer = "" } }, MESSAGES_FALSE);
    const offline = try case.run(&.{}, &.{ "-p", "hi" });
    try expectChatTurn(offline, garbled, GLM_FLASH_NICE);
    try testing.expectEqual(@as(usize, 1), listingRequests(garbled));
}

test "runner start #1559: the Metask key route keeps its compiled Messages route for a chosen model and makes no listing request of the start's own" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer gateway.stop();
    const out = try case.run(&.{}, &.{ "--provider", "metask", "--api-key", LISTING_KEY, "--base-url", try originOf(a, gateway), "--model", "claude-opus-4-6", "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 0), listingRequests(gateway));
    const turn = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
}

test "runner start #1560: the Metask key route sends a chat-only model to /v1/chat/completions and nothing to /v1/messages" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ MESSAGES_FALSE, OPENAI_SSE }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    const out = try case.runProbing(&.{}, &.{ "--provider", "metask", "--api-key", LISTING_KEY, "--base-url", origin, "--model", GLM_FLASH_NICE, "-p", "hi" });
    errdefer {
        std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
        for (0..gateway.requestCount()) |index| std.debug.print("request {d}: {s}\n", .{ index, requestLine(gateway.requestAt(index).?) });
    }
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 1), listingRequests(gateway));
    try testing.expectEqual(@as(usize, 0), messagesRequests(gateway));
    try testing.expectEqual(@as(usize, 1), chatTurns(gateway));
    const turn = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/chat/completions "));
    try testing.expectEqualStrings("Bearer " ++ LISTING_KEY, headerValue(turn, "authorization") orelse "");
    try testing.expectEqualStrings("\"" ++ GLM_FLASH_NICE ++ "\"", turn.jsonField("model") orelse "");
}

test "runner start #1560: the Metask key route keeps /v1/messages for a model served on both wires" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    const both_models =
        \\{"object":"list","data":[
        \\ {"id":"glm-5.3-flash","capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}}}},
        \\ {"id":"GLM-5.3-Flash-Nice","capabilities":{"endpoints":{"messages":{"supported":false},"chat_completions":{"supported":true}}}}
        \\]}
    ;
    var gateway = try harness.MockServer.startCassette(&.{ both_models, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    const origin = try originOf(a, gateway);
    const out = try case.runProbing(&.{}, &.{ "--provider", "metask", "--api-key", LISTING_KEY, "--base-url", origin, "--model", "glm-5.3-flash", "-p", "hi" });
    errdefer {
        std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
        for (0..gateway.requestCount()) |index| std.debug.print("request {d}: {s}\n", .{ index, requestLine(gateway.requestAt(index).?) });
    }
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 1), listingRequests(gateway));
    try testing.expectEqual(@as(usize, 1), messagesRequests(gateway));
    try testing.expectEqual(@as(usize, 0), chatTurns(gateway));
    const turn = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
    try testing.expectEqualStrings("Bearer " ++ LISTING_KEY, headerValue(turn, "authorization") orelse "");
    try testing.expectEqualStrings("\"glm-5.3-flash\"", turn.jsonField("model") orelse "");
}

const UNSUPPORTED_ENDPOINT_BODY = "{\"error\":{\"code\":\"unsupported_endpoint\",\"message\":\"该模型不支持接口 /v1/messages: GLM-5.3-Flash-Nice\",\"type\":\"invalid_request_error\"}}";

test "runner -p #1559: on the Metask key route a chat-only model still goes to /v1/messages, and the gateway's unsupported_endpoint ends with the Chat Completions flags" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var refused = try harness.MockServer.startRepeatingStatus(UNSUPPORTED_ENDPOINT_BODY, "HTTP/1.1 400 Bad Request", "");
    defer refused.stop();
    const out = try case.run(&.{
        "METASK_API_KEY=" ++ METASK_KEY,
        try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}/v1/messages", .{try originOf(a, refused)}),
    }, &.{ "--model", GLM_FLASH_NICE, "-p", "hi" });
    try expectOneRequestThenNextStep(out, refused, "HTTP 400", "Metask does not serve this model on the endpoint this route sent it to. Send it to Chat Completions: --provider metask --openai-protocol chat_completions");
    try testing.expect(std.mem.startsWith(u8, requestLine(refused.lastRequest().?), "POST /v1/messages "));
    try expectAbsent(out.stderr, METASK_KEY);
}

const UNSUPPORTED_CHAT_BODY = "{\"error\":{\"code\":\"unsupported_endpoint\",\"message\":\"该模型不支持接口 /v1/chat/completions: glm-5.3\",\"type\":\"invalid_request_error\"}}";
const CHAT_NEXT_STEP = "Send it to Chat Completions";

fn expectChatRefusedWithoutChatNextStep(out: Run, gateway: *harness.MockServer, turns: usize) !void {
    errdefer {
        std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
        for (0..gateway.requestCount()) |index| std.debug.print("request {d}: {s}\n", .{ index, requestLine(gateway.requestAt(index).?) });
    }
    try testing.expectEqual(@as(i32, 1), out.exit_code);
    try testing.expectEqual(@as(usize, 0), messagesRequests(gateway));
    try testing.expectEqual(turns, chatTurns(gateway));
    try expectContains(out.stderr, "HTTP 400");
    try expectAbsent(out.stderr, CHAT_NEXT_STEP);
    try expectAbsent(out.stderr, "--openai-protocol chat_completions");
}

test "runner -p #1572: an explicit --openai-protocol chat_completions on the Metask key route that the gateway refuses with unsupported_endpoint is not told to send it to Chat Completions" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var refused = try harness.MockServer.startRepeatingStatus(UNSUPPORTED_CHAT_BODY, "HTTP/1.1 400 Bad Request", "");
    defer refused.stop();
    const out = try case.run(&.{
        "METASK_API_KEY=" ++ METASK_KEY,
        try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}", .{try originOf(a, refused)}),
    }, &.{ "--provider", "metask", "--openai-protocol", "chat_completions", "--model", "glm-5.3", "-p", "hi" });
    try expectChatRefusedWithoutChatNextStep(out, refused, 1);
    try expectAbsent(out.stderr, METASK_KEY);
}

test "runner -p #1572: an explicit --openai-protocol chat_completions on the Metask session route that the gateway refuses with unsupported_endpoint is not told to send it to Chat Completions, though the chosen offer is the Messages one" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startHttpCassette(
        &.{ MESSAGES_FALSE, UNSUPPORTED_CHAT_BODY },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 400 Bad Request" },
    );
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));
    const out = try case.runProbing(&.{}, &.{ "--provider", "metask", "--openai-protocol", "chat_completions", "--model", "glm-5.3", "-p", "hi" });
    try expectChatRefusedWithoutChatNextStep(out, gateway, 1);
    try testing.expectEqual(@as(usize, 1), listingRequests(gateway));
}

test "runner -p #1572: a Metask session turn the gateway refuses on /v1/messages with unsupported_endpoint is still told to send it to Chat Completions" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startHttpCassette(
        &.{ MESSAGES_STALE, UNSUPPORTED_ENDPOINT_BODY },
        &.{ "HTTP/1.1 200 OK", "HTTP/1.1 400 Bad Request" },
    );
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));
    const out = try case.runProbing(&.{}, &.{ "--model", GLM_FLASH_NICE, "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 1), out.exit_code);
    try testing.expectEqual(@as(usize, 1), messagesRequests(gateway));
    try testing.expect(std.mem.startsWith(u8, lastLine(out.stderr), "Metask does not serve this model on the endpoint this route sent it to. Send it to Chat Completions: --provider metask --openai-protocol chat_completions"));
}

const KeyRouteBinary = enum { runner, cli };

fn expectKeyRoutePaths(binary: KeyRouteBinary) !void {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    for ([_][]const u8{ "", "/v1/messages", "/v1/messages/" }) |suffix| {
        for ([_]bool{ false, true }) |chat| {
            var gateway = try harness.MockServer.startRepeatingStatus(UNSUPPORTED_ENDPOINT_BODY, "HTTP/1.1 400 Bad Request", "");
            defer gateway.stop();
            const env = [_][]const u8{
                "METASK_API_KEY=" ++ METASK_KEY,
                try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}{s}", .{ try originOf(a, gateway), suffix }),
            };
            const args: []const []const u8 = if (chat)
                &.{ "--provider", "metask", "--openai-protocol", "chat_completions", "--model", "glm-5.3", "-p", "hi" }
            else
                &.{ "--provider", "metask", "--model", "glm-5.3", "-p", "hi" };
            const out = switch (binary) {
                .runner => try case.run(&env, args),
                .cli => try case.runCli(&env, args, true),
            };
            const expected = if (chat) "POST /v1/chat/completions HTTP/1.1" else "POST /v1/messages HTTP/1.1";
            errdefer {
                std.debug.print("{s} METACODES_BASE_URL=<origin>{s} chat={}: exit {d}; stderr:\n{s}\n", .{ @tagName(binary), suffix, chat, out.exit_code, out.stderr });
                for (0..gateway.requestCount()) |index| std.debug.print("request {d}: {s}\n", .{ index, requestLine(gateway.requestAt(index).?) });
            }
            try testing.expectEqual(@as(usize, 1), gateway.requestCount());
            try testing.expectEqualStrings(expected, requestLine(gateway.lastRequest().?));
            try expectAbsent(out.stderr, METASK_KEY);
        }
        var alias_gateway = try harness.MockServer.startRepeatingStatus(UNSUPPORTED_ENDPOINT_BODY, "HTTP/1.1 400 Bad Request", "");
        defer alias_gateway.stop();
        const alias_env = [_][]const u8{"METASK_API_KEY=" ++ METASK_KEY};
        const alias_args = [_][]const u8{ "--provider", "anthropic", "--base-url", try std.fmt.allocPrint(a, "{s}{s}", .{ try originOf(a, alias_gateway), suffix }), "--model", "glm-5.3", "-p", "hi" };
        const alias_out = switch (binary) {
            .runner => try case.run(&alias_env, &alias_args),
            .cli => try case.runCli(&alias_env, &alias_args, true),
        };
        errdefer {
            std.debug.print("{s} --provider anthropic --base-url <origin>{s}: exit {d}; stderr:\n{s}\n", .{ @tagName(binary), suffix, alias_out.exit_code, alias_out.stderr });
            for (0..alias_gateway.requestCount()) |index| std.debug.print("request {d}: {s}\n", .{ index, requestLine(alias_gateway.requestAt(index).?) });
        }
        try testing.expectEqual(@as(usize, 1), alias_gateway.requestCount());
        try testing.expectEqualStrings("POST /v1/messages HTTP/1.1", requestLine(alias_gateway.lastRequest().?));
        try expectAbsent(alias_out.stderr, METASK_KEY);
    }
}

test "runner -p #1605: metacodes-runner --provider metask or its alias anthropic with the base URL at the origin or the Messages URL sends to /v1/messages, and metask with --openai-protocol chat_completions to /v1/chat/completions" {
    try expectKeyRoutePaths(.runner);
}

test "runner -p #1605: metacodes --provider metask or its alias anthropic with the base URL at the origin or the Messages URL sends to /v1/messages, and metask with --openai-protocol chat_completions to /v1/chat/completions" {
    try expectKeyRoutePaths(.cli);
}

const TASK_CALL_SSE =
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_task\",\"type\":\"function\",\"function\":{\"name\":\"Task\",\"arguments\":\"{\\\"subagent_type\\\":\\\"general-purpose\\\",\\\"prompt\\\":\\\"say ok\\\",\\\"description\\\":\\\"probe\\\"}\"}}]}}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
    "data: [DONE]\n\n";

test "runner start #1559: a subagent of a session started on the chat-only model sends its turns to /v1/chat/completions too" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ MESSAGES_FALSE, TASK_CALL_SSE, OPENAI_SSE, OPENAI_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));
    const out = try case.runProbing(&.{}, &.{ "--model", GLM_FLASH_NICE, "-p", "hi" });
    errdefer {
        std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
        for (0..gateway.requestCount()) |index| std.debug.print("request {d}: {s}\n", .{ index, requestLine(gateway.requestAt(index).?) });
    }
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 0), messagesRequests(gateway));
    try testing.expectEqual(@as(usize, 1), listingRequests(gateway));
    try testing.expectEqual(@as(usize, 3), chatTurns(gateway));
    for (1..4) |index| {
        const turn = gateway.requestAt(index).?;
        try testing.expectEqualStrings("\"" ++ GLM_FLASH_NICE ++ "\"", turn.jsonField("model") orelse "");
        try testing.expectEqualStrings("Bearer " ++ SESSION_TOKEN, headerValue(turn, "authorization") orelse "");
    }
}

test "runner start #1559: a model the list serves on both wires keeps the Messages route after a restart on the sign-in's choice" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ MESSAGES_FALSE, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));
    try case.write("state/auth.json", "{\"selected_model\":\"glm-5.3\"}");
    const out = try case.runProbing(&.{}, &.{ "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 0), chatTurns(gateway));
    try testing.expectEqual(@as(usize, 1), listingRequests(gateway));
    const turn = gateway.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expect(std.mem.startsWith(u8, requestLine(turn), "POST /v1/messages "));
    try testing.expectEqualStrings("\"glm-5.3\"", turn.jsonField("model") orelse "");
}

const TASK_TOOL_USE_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_task\",\"name\":\"Task\",\"input\":{}}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"subagent_type\\\":\\\"general-purpose\\\",\\\"prompt\\\":\\\"say ok\\\",\\\"description\\\":\\\"probe\\\"}\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn messagesTurns(server: *harness.MockServer) usize {
    var count: usize = 0;
    for (0..server.requestCount()) |index| {
        const captured = server.requestAt(index) orelse continue;
        if (std.mem.startsWith(u8, requestLine(captured), "POST /v1/messages ")) count += 1;
    }
    return count;
}

test "runner start #1559: -p --model a model the list serves on both wires keeps /v1/messages" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ MESSAGES_FALSE, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));
    const out = try case.runProbing(&.{}, &.{ "--model", "glm-5.3", "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 0), chatTurns(gateway));
    try testing.expectEqual(@as(usize, 1), messagesTurns(gateway));
    try testing.expectEqualStrings("\"glm-5.3\"", (gateway.lastRequest() orelse return error.NoRequestCaptured).jsonField("model") orelse "");
}

test "runner start #1559: a subagent of a session on a model the list serves on both wires keeps /v1/messages" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try harness.MockServer.startCassette(&.{ MESSAGES_FALSE, TASK_TOOL_USE_SSE, ANTHROPIC_SSE, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));
    const out = try case.runProbing(&.{}, &.{ "--model", "glm-5.3", "-p", "hi" });
    errdefer {
        std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
        for (0..gateway.requestCount()) |index| std.debug.print("request {d}: {s}\n", .{ index, requestLine(gateway.requestAt(index).?) });
    }
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    try testing.expectEqual(@as(usize, 0), chatTurns(gateway));
    try testing.expectEqual(@as(usize, 3), messagesTurns(gateway));
}

test "runner -p: --openai-protocol wins over METACODES_OPENAI_PROTOCOL, and the variable applies without the flag" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var flagged = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer flagged.stop();
    const flagged_url = try std.fmt.allocPrint(a, "{s}/v1/chat/completions", .{try originOf(a, flagged)});
    const out = try case.run(&.{"METACODES_OPENAI_PROTOCOL=responses"}, &.{ "--api-key", "sk-openai-test", "--base-url", flagged_url, "--openai-protocol", "chat", "--model", "gpt-5.3-codex", "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
    try testing.expectEqual(@as(i32, 0), out.exit_code);
    const chat_turn = flagged.requestAt(0) orelse return error.NoRequestCaptured;
    try testing.expect(chat_turn.jsonField("messages") != null);
    try testing.expect(chat_turn.jsonField("input") == null);

    var by_variable = try harness.MockServer.startCassette(&.{RESPONSES_SSE}, 0);
    defer by_variable.stop();
    const variable_url = try std.fmt.allocPrint(a, "{s}/v1/chat/completions", .{try originOf(a, by_variable)});
    const variable_out = try case.run(&.{"METACODES_OPENAI_PROTOCOL=responses"}, &.{ "--api-key", "sk-openai-test", "--base-url", variable_url, "--model", "gpt-5.3-codex", "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ variable_out.exit_code, variable_out.stderr });
    try testing.expectEqual(@as(i32, 0), variable_out.exit_code);
    const responses_turn = by_variable.requestAt(0) orelse return error.NoRequestCaptured;
    try testing.expect(responses_turn.jsonField("input") != null);
    try testing.expect(responses_turn.jsonField("messages") == null);
}

test "runner -p: --auth-precedence wins over METACODES_AUTH_PRECEDENCE, and the variable applies without the flag" {
    const shell_key = "sk-metask-shell-precedence";
    const stored_token = "at-auth-json-precedence";
    const Row = struct { flag: ?[]const u8, variable: []const u8, shell_key_sent: bool };
    for ([_]Row{
        .{ .flag = "api-key-first", .variable = "oauth-first", .shell_key_sent = true },
        .{ .flag = "oauth-first", .variable = "api-key-first", .shell_key_sent = false },
        .{ .flag = null, .variable = "oauth-first", .shell_key_sent = false },
        .{ .flag = null, .variable = "api-key-first", .shell_key_sent = true },
    }) |row| {
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        const a = case.arena();
        var creds = core.core_auth.StoredCredentials{ .oauth = .{
            .access_token = try testing.allocator.dupe(u8, stored_token),
            .refresh_token = try testing.allocator.dupe(u8, "rt-auth-json-precedence"),
            .expires_at = 4102444800,
        } };
        defer creds.deinit(testing.allocator);
        try core.core_auth.saveToPath(testing.allocator, try std.fs.path.join(a, &.{ case.state, "auth.json" }), creds);
        var server = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
        defer server.stop();
        const env = [_][]const u8{
            "METASK_API_KEY=" ++ shell_key,
            try std.fmt.allocPrint(a, "METACODES_AUTH_PRECEDENCE={s}", .{row.variable}),
            try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}/v1/messages", .{try originOf(a, server)}),
        };
        const with_flag = [_][]const u8{ "--auth-precedence", row.flag orelse "", "--model", "glm-5", "-p", "hi" };
        const args: []const []const u8 = if (row.flag != null) &with_flag else with_flag[2..];
        const out = try case.run(&env, args);
        errdefer std.debug.print("flag {?s} variable {s}\n", .{ row.flag, row.variable });
        if (row.shell_key_sent) {
            try expectRequest(out, server, 1, "/v1/messages", shell_key, "glm-5");
        } else {
            errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
            try testing.expectEqual(@as(i32, 1), out.exit_code);
            try expectContains(out.stderr, "Metask login is incomplete.");
            try testing.expectEqual(@as(usize, 0), server.requestCount());
        }
        try expectAbsent(out.stderr, shell_key);
        try expectAbsent(out.stderr, stored_token);
    }
}

const HOUSE_KEY_ENV = "HOUSE_MESSAGES_KEY";
const HOUSE_KEY = "sk-placeholder-house-messages-key";

fn houseConfig(a: std.mem.Allocator, origin: []const u8, messages_base: []const u8, with_openai: bool) ![]const u8 {
    const openai_channel = if (with_openai)
        try std.fmt.allocPrint(a, ", {{\"id\": \"openai\", \"base_url\": \"{s}/relay/v1\", \"protocol\": \"openai_chat\"}}", .{origin})
    else
        "";
    return std.fmt.allocPrint(a,
        \\{{"custom_providers": {{"house-messages": {{
        \\  "display_name": "House messages",
        \\  "credential_kinds": ["api_key"],
        \\  "env_aliases": [{{"name": "{s}", "kind": "api_key", "canonical": true}}],
        \\  "channels": [{{"id": "anthropic", "base_url": "{s}{s}", "protocol": "anthropic_messages"}}{s}],
        \\  "models": [{{"request_model_id": "house-model", "display_name": "House model"}}]}}}}}}
    , .{ HOUSE_KEY_ENV, origin, messages_base, openai_channel });
}

fn runBinary(case: *Case, binary: KeyRouteBinary, env: []const []const u8, args: []const []const u8) !Run {
    return switch (binary) {
        .runner => try case.run(env, args),
        .cli => try case.runCli(env, args, true),
    };
}

fn expectMessagesBaseDropsV1(binary: KeyRouteBinary) !void {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();

    var deepseek = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer deepseek.stop();
    const deepseek_base = try std.fmt.allocPrint(a, "{s}/anthropic/v1", .{try originOf(a, deepseek)});
    const flag = try runBinary(&case, binary, &.{"DEEPSEEK_API_KEY=" ++ DEEPSEEK_KEY}, &.{ "--provider", "deepseek", "--channel", "anthropic", "--model", "deepseek-flash", "--base-url", deepseek_base, "-p", "hi" });
    try expectRequest(flag, deepseek, 1, "/anthropic/v1/messages", DEEPSEEK_KEY, "deepseek-flash");
    try expectAbsent(flag.stderr, DEEPSEEK_KEY);

    var metask = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer metask.stop();
    const metask_base = try std.fmt.allocPrint(a, "{s}/v1", .{try originOf(a, metask)});
    const metask_run = try runBinary(&case, binary, &.{"METASK_API_KEY=" ++ METASK_KEY}, &.{ "--provider", "metask", "--model", "glm-5.3", "--base-url", metask_base, "-p", "hi" });
    try expectRequest(metask_run, metask, 1, "/v1/messages", METASK_KEY, "glm-5.3");
    try expectAbsent(metask_run.stderr, METASK_KEY);

    var relay = try harness.MockServer.startCassette(&.{ANTHROPIC_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try houseConfig(a, try originOf(a, relay), "/relay/v1/", false));
    const config_run = try runBinary(&case, binary, &.{HOUSE_KEY_ENV ++ "=" ++ HOUSE_KEY}, &.{ "--provider", "house-messages", "--model", "house-model", "-p", "hi" });
    try expectRequest(config_run, relay, 1, "/relay/v1/messages", HOUSE_KEY, "house-model");
    try expectAbsent(config_run.stderr, HOUSE_KEY);
}

test "runner -p protocol route: metacodes-runner sends a Messages base ending in /v1 to <base>/messages: --base-url on a built-in channel, a Metask --base-url, and a hand-written config.json channel" {
    try expectMessagesBaseDropsV1(.runner);
}

test "runner -p protocol route: metacodes sends a Messages base ending in /v1 to <base>/messages: --base-url on a built-in channel, a Metask --base-url, and a hand-written config.json channel" {
    try expectMessagesBaseDropsV1(.cli);
}

fn expectChatBody(captured: harness.CapturedRequest) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, captured.body(), .{});
    defer parsed.deinit();
    const body = parsed.value.object;
    try testing.expect(body.get("messages") != null);
    try testing.expect(body.get("stream_options") != null);
    try testing.expect(body.get("input") == null);
}

const PROTOCOL_MOVE_NOTE = "note: the OpenAI protocol chat_completions moves House messages from its Anthropic Messages route to its OpenAI route: ";

fn expectExplicitProtocolMoves(binary: KeyRouteBinary) !void {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{ OPENAI_SSE, OPENAI_SSE }, 0);
    defer relay.stop();
    const origin = try originOf(a, relay);
    try case.write("state/config.json", try houseConfig(a, origin, "/relay", true));
    const note = try std.fmt.allocPrint(a, "{s}{s}/relay/v1/chat/completions\n", .{ PROTOCOL_MOVE_NOTE, origin });

    const flag = try runBinary(&case, binary, &.{HOUSE_KEY_ENV ++ "=" ++ HOUSE_KEY}, &.{ "--provider", "house-messages", "--model", "house-model", "--openai-protocol", "chat_completions", "-p", "hi" });
    try expectRequest(flag, relay, 1, "/relay/v1/chat/completions", HOUSE_KEY, "house-model");
    try testing.expect(headerValue(relay.lastRequest().?, "anthropic-version") == null);
    try expectChatBody(relay.lastRequest().?);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, flag.stderr, note));

    const env = try runBinary(&case, binary, &.{ HOUSE_KEY_ENV ++ "=" ++ HOUSE_KEY, "METACODES_OPENAI_PROTOCOL=chat" }, &.{ "--provider", "house-messages", "--model", "house-model", "-p", "hi" });
    try expectRequest(env, relay, 2, "/relay/v1/chat/completions", HOUSE_KEY, "house-model");
    try expectChatBody(relay.lastRequest().?);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, env.stderr, note));
    try expectAbsent(env.stderr, HOUSE_KEY);
}

test "runner -p protocol route: metacodes-runner with an explicit OpenAI protocol on a provider whose default route is Messages moves to its OpenAI route and says so in one line" {
    try expectExplicitProtocolMoves(.runner);
}

test "runner -p protocol route: metacodes with an explicit OpenAI protocol on a provider whose default route is Messages moves to its OpenAI route and says so in one line" {
    try expectExplicitProtocolMoves(.cli);
}

test "runner -p protocol route: an explicit OpenAI protocol on a provider with only a Messages route, or with --channel naming its Messages route, exits 2 before any request and says why" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{ ANTHROPIC_SSE, ANTHROPIC_SSE }, 0);
    defer relay.stop();
    const origin = try originOf(a, relay);

    try case.write("state/config.json", try houseConfig(a, origin, "/relay", false));
    const only_messages = try case.run(&.{HOUSE_KEY_ENV ++ "=" ++ HOUSE_KEY}, &.{ "--provider", "house-messages", "--model", "house-model", "--openai-protocol", "chat_completions", "-p", "hi" });
    errdefer std.debug.print("only Messages: exit {d}; stderr:\n{s}\n", .{ only_messages.exit_code, only_messages.stderr });
    try testing.expectEqual(@as(i32, 2), only_messages.exit_code);
    try testing.expectEqual(@as(usize, 0), relay.requestCount());
    try testing.expectEqualStrings("error: the OpenAI protocol chat_completions (--openai-protocol or METACODES_OPENAI_PROTOCOL) needs an OpenAI route, and House messages has none: its route speaks Anthropic Messages. Drop the protocol, or choose a provider with an OpenAI route.", lastLine(only_messages.stderr));

    try case.write("state/config.json", try houseConfig(a, origin, "/relay", true));
    const named_channel = try case.run(&.{ HOUSE_KEY_ENV ++ "=" ++ HOUSE_KEY, "METACODES_OPENAI_PROTOCOL=chat_completions" }, &.{ "--provider", "house-messages", "--channel", "anthropic", "--model", "house-model", "-p", "hi" });
    errdefer std.debug.print("--channel anthropic: exit {d}; stderr:\n{s}\n", .{ named_channel.exit_code, named_channel.stderr });
    try testing.expectEqual(@as(i32, 2), named_channel.exit_code);
    try testing.expectEqual(@as(usize, 0), relay.requestCount());
    try testing.expectEqualStrings("error: --channel or --offer chose the Anthropic Messages route of House messages, and the OpenAI protocol chat_completions (--openai-protocol or METACODES_OPENAI_PROTOCOL) needs an OpenAI route. Drop one of them, or choose its OpenAI route: --channel openai", lastLine(named_channel.stderr));
}

const RESPONSE_FORMAT_WARNING = "warning: --response-format json_object is not sent: Anthropic Messages has no response_format field. Ask for JSON in the prompt, or use an OpenAI route (--openai-protocol).\n";

test "runner -p protocol route: --response-format on a Messages route is left out of the request with one warning; without it, or on an OpenAI route, there is none" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{ ANTHROPIC_SSE, ANTHROPIC_SSE, OPENAI_SSE }, 0);
    defer relay.stop();
    try case.write("state/config.json", try houseConfig(a, try originOf(a, relay), "/relay", true));
    const env = [_][]const u8{HOUSE_KEY_ENV ++ "=" ++ HOUSE_KEY};

    const asked = try case.run(&env, &.{ "--provider", "house-messages", "--model", "house-model", "--response-format", "json_object", "-p", "hi" });
    try expectRequest(asked, relay, 1, "/relay/v1/messages", HOUSE_KEY, "house-model");
    try testing.expect(relay.lastRequest().?.jsonField("response_format") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, asked.stderr, RESPONSE_FORMAT_WARNING));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, asked.stderr, "response_format"));

    const plain = try case.run(&env, &.{ "--provider", "house-messages", "--model", "house-model", "-p", "hi" });
    try expectRequest(plain, relay, 2, "/relay/v1/messages", HOUSE_KEY, "house-model");
    try expectAbsent(plain.stderr, "response_format");

    const chat = try case.run(&env, &.{ "--provider", "house-messages", "--channel", "openai", "--model", "house-model", "--response-format", "json_object", "-p", "hi" });
    try expectRequest(chat, relay, 3, "/relay/v1/chat/completions", HOUSE_KEY, "house-model");
    try testing.expectEqualStrings("{\"type\":\"json_object\"}", relay.lastRequest().?.jsonField("response_format") orelse "");
    try expectAbsent(chat.stderr, "response_format");
}

test "runner -p protocol route: --response-format on a Bedrock Converse route is left out of the request with one warning that names Bedrock Converse" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    const es = core.api_aws_event_stream;
    var reply: std.ArrayList(u8) = .empty;
    for ([_][2][]const u8{
        .{ "messageStart", "{\"role\":\"assistant\"}" },
        .{ "contentBlockDelta", "{\"contentBlockIndex\":0,\"delta\":{\"text\":\"done\"}}" },
        .{ "contentBlockStop", "{\"contentBlockIndex\":0}" },
        .{ "messageStop", "{\"stopReason\":\"end_turn\"}" },
        .{ "metadata", "{\"usage\":{\"inputTokens\":3,\"outputTokens\":1}}" },
    }) |event| try reply.appendSlice(a, try es.encodeEvent(a, event[0], event[1]));
    var relay = try harness.MockServer.startCassette(&.{reply.items}, 0);
    defer relay.stop();
    try case.write("state/config.json", try std.fmt.allocPrint(a,
        \\{{"custom_providers": {{"house-bedrock": {{
        \\  "display_name": "House Bedrock",
        \\  "credential_kinds": ["api_key"],
        \\  "env_aliases": [{{"name": "{s}", "kind": "api_key", "canonical": true}}],
        \\  "channels": [{{"id": "bedrock", "base_url": "{s}/relay", "protocol": "bedrock_converse"}}],
        \\  "models": [{{"request_model_id": "house-model", "display_name": "House model"}}]}}}}}}
    , .{ HOUSE_KEY_ENV, try originOf(a, relay) }));

    const asked = try case.run(&.{HOUSE_KEY_ENV ++ "=" ++ HOUSE_KEY}, &.{ "--provider", "house-bedrock", "--model", "house-model", "--response-format", "json_object", "-p", "hi" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ asked.exit_code, asked.stderr });
    try testing.expectEqual(@as(i32, 0), asked.exit_code);
    try testing.expectEqual(@as(usize, 1), relay.requestCount());
    const captured = relay.lastRequest() orelse return error.NoRequestCaptured;
    try testing.expectEqualStrings("POST /relay/model/house-model/converse-stream HTTP/1.1", requestLine(captured));
    try testing.expect(std.mem.indexOf(u8, captured.body(), "response_format") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, asked.stderr, "warning: --response-format json_object is not sent: Bedrock Converse has no response_format field. Ask for JSON in the prompt, or use an OpenAI route (--openai-protocol).\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, asked.stderr, "response_format"));
}

const RESPONSES_SSE =
    "event: response.output_text.delta\n" ++
    "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"delta\":\"ok\"}\n\n" ++
    "event: response.completed\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":1}}}\n\n";

const OpenAiWire = enum { chat_completions, responses };

fn expectOpenAiTurn(run: Run, server: *harness.MockServer, request_path: []const u8, wire: OpenAiWire) !void {
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ run.exit_code, run.stderr });
    const captured = server.lastRequest() orelse return error.NoRequestCaptured;
    var line_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&line_buf, "POST {s} HTTP/1.1", .{request_path}), requestLine(captured));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, captured.body(), .{});
    defer parsed.deinit();
    const body = parsed.value.object;
    const own_field, const other_field = switch (wire) {
        .chat_completions => .{ "messages", "input" },
        .responses => .{ "input", "messages" },
    };
    try testing.expect(body.get(own_field) != null);
    try testing.expect(body.get(other_field) == null);
    try testing.expectEqual(@as(i32, 0), run.exit_code);
}

test "runner -p: --provider openai --openai-protocol chat sends a Chat Completions body to /v1/chat/completions" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var openai = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer openai.stop();
    const base = try std.fmt.allocPrint(a, "{s}/v1", .{try originOf(a, openai)});

    const out = try case.run(&.{"OPENAI_API_KEY=sk-openai-test"}, &.{ "--provider", "openai", "--base-url", base, "--model", "gpt-4o", "--openai-protocol", "chat", "-p", "hi" });
    try expectOpenAiTurn(out, openai, "/v1/chat/completions", .chat_completions);
}

test "runner -p: METACODES_OPENAI_PROTOCOL=chat with --provider openai sends a Chat Completions body to /v1/chat/completions" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var openai = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer openai.stop();
    const base = try std.fmt.allocPrint(a, "{s}/v1", .{try originOf(a, openai)});

    const out = try case.run(&.{ "OPENAI_API_KEY=sk-openai-test", "METACODES_OPENAI_PROTOCOL=chat" }, &.{ "--provider", "openai", "--base-url", base, "--model", "gpt-4o", "-p", "hi" });
    try expectOpenAiTurn(out, openai, "/v1/chat/completions", .chat_completions);
}

test "runner -p: --openai-protocol responses on a provider that lists only Chat Completions sends a Responses body to /responses" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{RESPONSES_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));

    const out = try case.run(&.{RELAY_ENV ++ "=" ++ RELAY_KEY}, &.{ "--provider", "house-relay", "--model", "relay-model", "--openai-protocol", "responses", "-p", "hi" });
    try expectOpenAiTurn(out, relay, "/relay/v1/responses", .responses);
}

test "runner -p: --openai-protocol responses with --provider openai keeps a Responses body on /v1/responses" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var openai = try harness.MockServer.startCassette(&.{RESPONSES_SSE}, 0);
    defer openai.stop();
    const base = try std.fmt.allocPrint(a, "{s}/v1", .{try originOf(a, openai)});

    const out = try case.run(&.{"OPENAI_API_KEY=sk-openai-test"}, &.{ "--provider", "openai", "--base-url", base, "--model", "gpt-4o", "--openai-protocol", "responses", "-p", "hi" });
    try expectOpenAiTurn(out, openai, "/v1/responses", .responses);
}

test "runner -p: --openai-protocol chat on a provider that lists only Chat Completions keeps a Chat Completions body on /chat/completions" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try relayConfig(a, try originOf(a, relay)));

    const out = try case.run(&.{RELAY_ENV ++ "=" ++ RELAY_KEY}, &.{ "--provider", "house-relay", "--model", "relay-model", "--openai-protocol", "chat", "-p", "hi" });
    try expectOpenAiTurn(out, relay, "/relay/v1/chat/completions", .chat_completions);
}

fn queryRelayConfig(a: std.mem.Allocator, origin: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"custom_providers": {{"house-relay": {{
        \\  "display_name": "House relay",
        \\  "credential_kinds": ["api_key"],
        \\  "env_aliases": [{{"name": "{s}", "kind": "api_key", "canonical": true}}],
        \\  "channels": [{{"id": "primary", "base_url": "{s}/relay/v1/?api-version=2024-10-21&user=a", "protocol": "openai_chat"}}],
        \\  "models": [{{"request_model_id": "relay-model", "display_name": "Relay model"}}]}}}}}}
    , .{ RELAY_ENV, origin });
}

test "runner -p: a channel base_url with a query string sends Chat Completions to the path with the query kept after it" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{OPENAI_SSE}, 0);
    defer relay.stop();
    try case.write("state/config.json", try queryRelayConfig(a, try originOf(a, relay)));

    const out = try case.run(&.{RELAY_ENV ++ "=" ++ RELAY_KEY}, &.{ "--provider", "house-relay", "--model", "relay-model", "-p", "hi" });
    try expectOpenAiTurn(out, relay, "/relay/v1/chat/completions?api-version=2024-10-21&user=a", .chat_completions);
}

test "runner -p: --openai-protocol responses on a channel base_url with a query string moves the path, keeps the query, and --verbose names the Responses wire" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{RESPONSES_SSE}, 0);
    defer relay.stop();
    const origin = try originOf(a, relay);
    try case.write("state/config.json", try queryRelayConfig(a, origin));

    const out = try case.run(&.{RELAY_ENV ++ "=" ++ RELAY_KEY}, &.{ "--provider", "house-relay", "--model", "relay-model", "--openai-protocol", "responses", "--verbose", "-p", "hi" });
    try expectOpenAiTurn(out, relay, "/relay/v1/responses?api-version=2024-10-21&user=a", .responses);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, "provider route: house-relay/primary [openai_responses]"));
    try expectAbsent(out.stderr, "[openai_chat]");
    const endpoint = try std.fmt.allocPrint(a, "  endpoint {s}/relay/v1/responses?api-version=2024-10-21&user=a\n", .{origin});
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, endpoint));
}

test "runner -p protocol route: an explicit responses protocol on a provider whose only OpenAI channel speaks Chat Completions moves there, sends to /responses, and the note names /responses" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var relay = try harness.MockServer.startCassette(&.{RESPONSES_SSE}, 0);
    defer relay.stop();
    const origin = try originOf(a, relay);
    try case.write("state/config.json", try houseConfig(a, origin, "/relay", true));
    const note = try std.fmt.allocPrint(a, "note: the OpenAI protocol responses moves House messages from its Anthropic Messages route to its OpenAI route: {s}/relay/v1/responses\n", .{origin});

    const out = try case.run(&.{HOUSE_KEY_ENV ++ "=" ++ HOUSE_KEY}, &.{ "--provider", "house-messages", "--model", "house-model", "--openai-protocol", "responses", "-p", "hi" });
    try expectOpenAiTurn(out, relay, "/relay/v1/responses", .responses);
    try testing.expectEqual(@as(usize, 1), relay.requestCount());
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, note));
    try expectAbsent(out.stderr, "/relay/v1/chat/completions");
    try expectAbsent(out.stderr, HOUSE_KEY);
}

test "runner -p retired model: stored auth.json switches to same family with effort fallback, keeps --stream-json stdout clean, and never writes back" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    const live_models =
        "{\"object\":\"list\",\"data\":[{" ++
        "\"id\":\"DeepSeek-V4.1-Flash-1214\"," ++
        "\"capabilities\":{\"reasoning\":{\"supported\":true,\"translated\":true,\"efforts\":[\"low\",\"medium\",\"high\"],\"default_effort\":\"medium\"}}" ++
        "}]}";
    var gateway = try harness.MockServer.startCassette(&.{ live_models, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));
    const auth_before = "{\"selected_model\":\"DeepSeek-V4.1-Flash-1017\",\"reasoning_effort\":\"xhigh\"}\n";
    try case.write("state/auth.json", auth_before);

    const out = try case.runProbing(&.{}, &.{ "--stream-json", "-p", "hi" });
    try expectListingThenTurn(out, gateway, SESSION_TOKEN, "DeepSeek-V4.1-Flash-1214");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, "warning: model DeepSeek-V4.1-Flash-1017 is retired; switched to DeepSeek-V4.1-Flash-1214 for this run."));
    try expectAbsent(out.stdout, "warning:");
    try expectAbsent(out.stdout, "retired");
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, out.stdout, "\r\n"), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
        parsed.deinit();
    }
    const auth_after = try std.Io.Dir.cwd().readFileAlloc(testing.io, try case.path("state/auth.json"), a, .limited(4096));
    try testing.expectEqualStrings(auth_before, auth_after);
}

test "runner -p retired model: no same-family warns once on stderr and still sends the request without modifying auth.json" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    const live_models = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5.4\"}]}";
    var gateway = try harness.MockServer.startCassette(&.{ live_models, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));
    const auth_before = "{\"selected_model\":\"glm-5.3\"}\n";
    try case.write("state/auth.json", auth_before);

    const out = try case.runProbing(&.{}, &.{ "-p", "hi" });
    try expectListingThenTurn(out, gateway, SESSION_TOKEN, "glm-5.3");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, "warning: model glm-5.3 is retired; no same-family replacement is available."));
    const auth_after = try std.Io.Dir.cwd().readFileAlloc(testing.io, try case.path("state/auth.json"), a, .limited(4096));
    try testing.expectEqualStrings(auth_before, auth_after);
}

test "runner -p retired model: explicit --model is never replaced and only warns once on stderr" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    const live_models = "{\"object\":\"list\",\"data\":[{\"id\":\"DeepSeek-V4.1-Flash-1214\"}]}";
    var gateway = try harness.MockServer.startCassette(&.{ live_models, ANTHROPIC_SSE }, 0);
    defer gateway.stop();
    try case.storeSession(try originOf(a, gateway));
    const auth_before = "{\"selected_model\":\"DeepSeek-V4.1-Flash-1214\"}\n";
    try case.write("state/auth.json", auth_before);

    const out = try case.runProbing(&.{}, &.{ "--model", "DeepSeek-V4.1-Flash-1017", "-p", "hi" });
    try expectListingThenTurn(out, gateway, SESSION_TOKEN, "DeepSeek-V4.1-Flash-1017");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, "warning: model DeepSeek-V4.1-Flash-1017 is not in Metask's current model list; continuing with it as requested."));
    const auth_after = try std.Io.Dir.cwd().readFileAlloc(testing.io, try case.path("state/auth.json"), a, .limited(4096));
    try testing.expectEqualStrings(auth_before, auth_after);
}

test "runner -p retired model: custom --base-url and METACODES_BASE_URL never replace, warn, or write back" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    const gw_b_models = "{\"object\":\"list\",\"data\":[{\"id\":\"DeepSeek-V4.1-Flash-1214\"}]}";
    var gateway_a = try harness.MockServer.startCassette(&.{ gw_b_models, ANTHROPIC_SSE }, 0);
    defer gateway_a.stop();
    var gateway_b = try harness.MockServer.startCassette(&.{ gw_b_models, ANTHROPIC_SSE }, 0);
    defer gateway_b.stop();
    var gateway_c = try harness.MockServer.startCassette(&.{ gw_b_models, ANTHROPIC_SSE }, 0);
    defer gateway_c.stop();
    try case.storeSession(try originOf(a, gateway_a));
    const auth_before = "{\"selected_model\":\"DeepSeek-V4.1-Flash-1017\",\"reasoning_effort\":\"xhigh\"}\n";
    try case.write("state/auth.json", auth_before);

    const out_flag = try case.runProbing(&.{}, &.{ "--base-url", try originOf(a, gateway_b), "-p", "hi" });
    try expectListingThenTurn(out_flag, gateway_b, SESSION_TOKEN, "DeepSeek-V4.1-Flash-1017");
    try expectAbsent(out_flag.stderr, "retired");
    try expectAbsent(out_flag.stderr, "not in Metask's current model list");
    try testing.expectEqual(@as(usize, 0), gateway_a.requestCount());
    const auth_after_flag = try std.Io.Dir.cwd().readFileAlloc(testing.io, try case.path("state/auth.json"), a, .limited(4096));
    try testing.expectEqualStrings(auth_before, auth_after_flag);

    const env_base = try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}", .{try originOf(a, gateway_c)});
    const out_env = try case.runProbing(&.{env_base}, &.{ "-p", "hi" });
    try expectListingThenTurn(out_env, gateway_c, SESSION_TOKEN, "DeepSeek-V4.1-Flash-1017");
    try expectAbsent(out_env.stderr, "retired");
    try expectAbsent(out_env.stderr, "not in Metask's current model list");
    try testing.expectEqual(@as(usize, 0), gateway_a.requestCount());
    const auth_after_env = try std.Io.Dir.cwd().readFileAlloc(testing.io, try case.path("state/auth.json"), a, .limited(4096));
    try testing.expectEqualStrings(auth_before, auth_after_env);
}

const RETIRED_DEFAULT = "DeepSeek-V4.1-Flash-1017";
const RETIRED_SUCCESSOR = "DeepSeek-V4.1-Flash-1214";
const RETIRED_BUILTIN = "claude-sonnet-4-20250514";
const LISTS_DEFAULT = "{\"object\":\"list\",\"data\":[{\"id\":\"" ++ RETIRED_DEFAULT ++ "\"},{\"id\":\"glm-5\"}]}";
const LISTS_SUCCESSOR = "{\"object\":\"list\",\"data\":[{\"id\":\"" ++ RETIRED_SUCCESSOR ++ "\"},{\"id\":\"glm-5\"}]}";
const LISTS_NO_SUCCESSOR = "{\"object\":\"list\",\"data\":[{\"id\":\"glm-5\"}]}";
const LISTS_BUILTIN_SUCCESSOR = "{\"object\":\"list\",\"data\":[{\"id\":\"claude-sonnet-4-20250929\"},{\"id\":\"glm-5\"}]}";

fn startListingGateway(comptime listing: []const u8) !*harness.MockServer {
    const Routes = struct {
        var routes = [_]harness.MockServer.Route{.{ .needle = "GET /v1/models", .bodies = &.{listing} }};
    };
    return harness.MockServer.startCassetteRouted(&.{ ANTHROPIC_SSE, ANTHROPIC_SSE }, &Routes.routes);
}

fn metaskSelection(origin: []const u8, listing: ?[]const u8, model: []const u8, scope: core.provider_selection.Scope) !core.provider_selection.RuntimeSelection {
    const host = try core.provider_host.Host.create(testing.allocator);
    defer host.destroy();
    if (listing) |body| try host.ingestMetask(origin, body, .messages_and_chat);
    for (host.kernel.catalogSnapshot().items()) |item| {
        if (item.provider_id.eqlText("metask") and std.mem.eql(u8, item.request_model_id, model) and std.mem.eql(u8, item.protocol, "anthropic_messages"))
            return core.provider_selection.RuntimeSelection.pinned(item.offer_id, item.offer_revision, scope);
    }
    return error.NoMessagesOffer;
}

fn storeMetaskDefault(case: *Case, origin: []const u8, listing: ?[]const u8, model: []const u8) !void {
    var store = try core.provider_config_store.Store.initHome(case.arena(), case.state);
    defer store.deinit();
    _ = try core.provider_config_store.setGlobalSelection(&store, try metaskSelection(origin, listing, model, .global), null, null);
    try case.storeSession(origin);
    if (listing) |body| core.api_metask_listing.keep(testing.allocator, case.state, .{ .session = .{ .gateway = origin, .bearer = "" } }, body);
}

fn storedConfig(case: *Case) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, try case.path("state/config.json"), case.arena(), .limited(1 << 16));
}

fn expectTurnOn(run: Run, gateway: *harness.MockServer, model: []const u8) !void {
    errdefer std.debug.print("expected a turn on {s}; exit {d}; stderr:\n{s}\n", .{ model, run.exit_code, run.stderr });
    try testing.expectEqual(@as(i32, 0), run.exit_code);
    try testing.expectEqual(@as(usize, 1), messagesRequests(gateway));
    const turn = gateway.lastRequest() orelse return error.NoRequestCaptured;
    var model_buf: [128]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&model_buf, "\"{s}\"", .{model}), turn.jsonField("model") orelse "");
}

fn expectStoppedOnRetiredDefault(case: *Case, exit_code: i32, stderr: []const u8, gateway: *harness.MockServer) !void {
    errdefer std.debug.print("exit {d}; {d} turns; stderr:\n{s}\n", .{ exit_code, messagesRequests(gateway), stderr });
    try testing.expectEqual(@as(usize, 0), messagesRequests(gateway));
    try testing.expectEqual(@as(i32, 2), exit_code);
    const a = case.arena();
    const stored = try metaskSelection(try originOf(a, gateway), LISTS_DEFAULT, RETIRED_DEFAULT, .global);
    const command_start = (std.mem.indexOf(u8, stderr, "another route (`") orelse return error.NoAdvice) + "another route (`".len;
    const command = stderr[command_start .. std.mem.indexOfPos(u8, stderr, command_start, " --provider metask`") orelse return error.NoAdvice];
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "error: the default model stored with /model (offer {s}) cannot be used: Metask's model list does not have it.\n" ++
        "Pass --provider/--model to choose another route (`{s} --provider metask` starts on your Metask sign-in without it), choose another default with /model in `{s}`, or remove \"global_selection\" from {s}\n", .{
        &stored.target.pinned_offer.offer_id.render(), command, command, try case.path("state/config.json"),
    }), stderr);
}

fn namedModelStops(comptime listing: []const u8, env: []const []const u8, flags: []const []const u8) !void {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    const a = case.arena();
    var gateway = try startListingGateway(listing);
    defer gateway.stop();
    try storeMetaskDefault(&case, try originOf(a, gateway), LISTS_DEFAULT, RETIRED_DEFAULT);
    const before = try storedConfig(&case);
    const out = try case.runProbing(env, try std.mem.concat(a, []const u8, &.{ &.{ "-p", "hi" }, flags }));
    try expectStoppedOnRetiredDefault(&case, out.exit_code, out.stderr, gateway);
    try testing.expectEqualStrings(before, try storedConfig(&case));
}

test "runner named model: -p --model stops with exit 2 and sends nothing when the stored default is retired and has a same-family successor" {
    try namedModelStops(LISTS_SUCCESSOR, &.{}, &.{ "--model", "glm-5" });
}

test "runner named model: -p --model stops with exit 2 and sends nothing when the stored default is retired and has no successor" {
    try namedModelStops(LISTS_NO_SUCCESSOR, &.{}, &.{ "--model", "glm-5" });
}

test "runner named model: METACODES_MODEL in the shell counts as naming the model when the stored default is retired" {
    try namedModelStops(LISTS_SUCCESSOR, &.{"METACODES_MODEL=glm-5"}, &.{});
    try namedModelStops(LISTS_NO_SUCCESSOR, &.{"METACODES_MODEL=glm-5"}, &.{});
}

test "runner named model: serve --model stops with exit 2 and sends nothing when the stored default is retired" {
    inline for (.{ LISTS_SUCCESSOR, LISTS_NO_SUCCESSOR }) |listing| {
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        const a = case.arena();
        var gateway = try startListingGateway(listing);
        defer gateway.stop();
        try storeMetaskDefault(&case, try originOf(a, gateway), LISTS_DEFAULT, RETIRED_DEFAULT);
        const out = (try case.runCliBriefly(&.{}, &.{ "serve", "0", "--model", "glm-5" }, 60_000, try case.path("serve.stderr"))) orelse {
            std.debug.print("serve kept running; stderr:\n{s}\n", .{try case.tmp.dir.readFileAlloc(testing.io, "serve.stderr", a, .limited(1 << 20))});
            return error.ServeKeptRunning;
        };
        const stderr = try case.tmp.dir.readFileAlloc(testing.io, "serve.stderr", a, .limited(1 << 20));
        try expectStoppedOnRetiredDefault(&case, out.exit_code, stderr, gateway);
    }
}

test "runner named model: a built-in stored default the list no longer has is not switched to its successor when a model is named" {
    for ([_]bool{ true, false }) |by_flag| {
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        const a = case.arena();
        var gateway = try startListingGateway(LISTS_BUILTIN_SUCCESSOR);
        defer gateway.stop();
        try storeMetaskDefault(&case, try originOf(a, gateway), null, RETIRED_BUILTIN);
        const out = if (by_flag)
            try case.runProbing(&.{}, &.{ "-p", "hi", "--model", "glm-5" })
        else
            try case.runProbing(&.{"METACODES_MODEL=glm-5"}, &.{ "-p", "hi" });
        try expectTurnOn(out, gateway, RETIRED_BUILTIN);
        try expectAbsent(out.stderr, "switched to");
    }
}

test "runner named model: --resume keeps the named model when the session's own model is retired, and still switches when none is named" {
    for ([_]bool{ true, false }) |named| {
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        const a = case.arena();
        var gateway = try startListingGateway(LISTS_SUCCESSOR);
        defer gateway.stop();
        const origin = try originOf(a, gateway);
        try case.storeSession(origin);
        try case.write("state/auth.json", "{\"selected_model\":\"glm-5\"}");
        const first = try case.runProbing(&.{}, &.{ "-p", "hi" });
        try expectTurnOn(first, gateway, "glm-5");
        const session = try onlySessionDirectory(&case);
        {
            var store = try core.provider_config_store.Store.initSessionFile(a, session);
            defer store.deinit();
            _ = try core.provider_config_store.setSessionSelection(&store, try metaskSelection(origin, LISTS_DEFAULT, RETIRED_DEFAULT, .session), null, null);
        }
        core.api_metask_listing.keep(testing.allocator, case.state, .{ .session = .{ .gateway = origin, .bearer = "" } }, LISTS_DEFAULT);
        const id = std.fs.path.basename(session);
        const resumed = if (named)
            try case.runProbing(&.{}, &.{ "-p", "again", "--resume", id, "--model", "glm-5" })
        else
            try case.runProbing(&.{}, &.{ "-p", "again", "--resume", id });
        errdefer std.debug.print("named {}; exit {d}; stderr:\n{s}\n", .{ named, resumed.exit_code, resumed.stderr });
        try testing.expectEqual(@as(i32, 0), resumed.exit_code);
        try testing.expectEqual(@as(usize, 2), messagesRequests(gateway));
        const turn = gateway.lastRequest() orelse return error.NoRequestCaptured;
        try testing.expectEqualStrings(if (named) "\"glm-5\"" else "\"" ++ RETIRED_SUCCESSOR ++ "\"", turn.jsonField("model") orelse "");
        try testing.expectEqual(@as(usize, if (named) 0 else 1), std.mem.count(u8, resumed.stderr, "switched to " ++ RETIRED_SUCCESSOR ++ " for this resumed session."));
    }
}

fn onlySessionDirectory(case: *Case) ![]const u8 {
    const a = case.arena();
    const projects = try std.fs.path.join(a, &.{ case.state, "projects" });
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, projects, .{ .iterate = true });
    defer dir.close(testing.io);
    var found: ?[]const u8 = null;
    var it = dir.iterate();
    while (try it.next(testing.io)) |project| {
        var sub = try dir.openDir(testing.io, project.name, .{ .iterate = true });
        defer sub.close(testing.io);
        var entries = sub.iterate();
        while (try entries.next(testing.io)) |entry| {
            if (entry.kind != .directory or std.mem.eql(u8, entry.name, "memory")) continue;
            if (found != null) return error.MoreThanOneSession;
            found = try std.fs.path.join(a, &.{ projects, project.name, entry.name });
        }
    }
    return found orelse error.NoSession;
}

test "runner unnamed model: a retired stored default still switches to its successor for the run, also when only .env sets METACODES_MODEL" {
    for ([_]bool{ false, true }) |file_model| {
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        const a = case.arena();
        var gateway = try startListingGateway(LISTS_SUCCESSOR);
        defer gateway.stop();
        try storeMetaskDefault(&case, try originOf(a, gateway), LISTS_DEFAULT, RETIRED_DEFAULT);
        if (file_model) try case.write("state/.env", "METACODES_MODEL=glm-5\n");
        const before = try storedConfig(&case);
        const out = try case.runProbing(&.{}, &.{ "-p", "hi" });
        try expectTurnOn(out, gateway, RETIRED_SUCCESSOR);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, "warning: model " ++ RETIRED_DEFAULT ++ " is retired; switched to " ++ RETIRED_SUCCESSOR ++ " for this run."));
        try testing.expectEqualStrings(before, try storedConfig(&case));
    }
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try startListingGateway(LISTS_BUILTIN_SUCCESSOR);
    defer gateway.stop();
    try storeMetaskDefault(&case, try originOf(case.arena(), gateway), null, RETIRED_BUILTIN);
    const out = try case.runProbing(&.{}, &.{ "-p", "hi" });
    try expectTurnOn(out, gateway, "claude-sonnet-4-20250929");
}

test "runner named model: --provider metask --model runs on the named model while the stored default is retired" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try startListingGateway(LISTS_SUCCESSOR);
    defer gateway.stop();
    try storeMetaskDefault(&case, try originOf(case.arena(), gateway), LISTS_DEFAULT, RETIRED_DEFAULT);
    const out = try case.runProbing(&.{}, &.{ "-p", "hi", "--provider", "metask", "--model", "glm-5" });
    try expectTurnOn(out, gateway, "glm-5");
    try expectAbsent(out.stderr, "retired");
}

test "runner named model: a stored default the list still has keeps deciding the model" {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var gateway = try startListingGateway(LISTS_DEFAULT);
    defer gateway.stop();
    try storeMetaskDefault(&case, try originOf(case.arena(), gateway), LISTS_DEFAULT, RETIRED_DEFAULT);
    const out = try case.runProbing(&.{}, &.{ "-p", "hi", "--model", "glm-5" });
    try expectTurnOn(out, gateway, RETIRED_DEFAULT);
    try expectAbsent(out.stderr, "retired");
}
