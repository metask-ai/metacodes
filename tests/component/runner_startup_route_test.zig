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
        for (base) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        for (env) |assignment| try argv.append(a, (try a.dupeZ(u8, assignment)).ptr);
        for ([_][]const u8{ self.runner, "--state-dir", self.state }) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        for (args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        try argv.append(a, null);
        const out = try core.tools_common.spawnCaptureWithStderrTimed(argv.items, a, null, 60_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, cwd);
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

    const run = try case.run(&.{
        "METASK_API_KEY=mk-resume",
        try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}", .{try originOf(a, server)}),
    }, &.{ "--resume", "nosuchsession" });
    errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ run.exit_code, run.stderr });
    try testing.expectEqual(@as(i32, 1), run.exit_code);
    try expectContains(run.stderr, "error: no session matching 'nosuchsession' in ");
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
