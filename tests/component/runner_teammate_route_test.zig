const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const runner = @import("test_runner");
const core = @import("test_core");
const ppaths = @import("platform").paths;
const pfs = @import("platform").fs;

const tp = core.swarm_teammate_process;
const team = core.swarm_team;

const ANSWER_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const TEAMMATE_PROMPT = "TEAMMATE-ROUTE-MARK reply briefly";
const TEAMMATE_WAIT_MS: u64 = 30_000;

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try std.testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            std.testing.allocator.free(previous);
        } else ppaths.unsetEnv(self.name);
    }
};

fn runnerBin(a: std.mem.Allocator) ![]const u8 {
    if (std.c.getenv("METACODES_TEST_RUNNER_BIN")) |raw| return std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, std.mem.span(raw), a) catch error.SkipZigTest;
    const cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
    const dir = std.fs.path.dirname(std.mem.span(cli)) orelse return error.SkipZigTest;
    const sibling = try std.fs.path.join(a, &.{ dir, "metacodes-runner" });
    return std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, sibling, a) catch error.SkipZigTest;
}

var g_runner_exe: []const u8 = "";

fn spawnRunnerTeammate(a: std.mem.Allocator, p: tp.SpawnProcessParams) anyerror!i64 {
    return tp.forkExecTeammateAt(a, g_runner_exe, p);
}

fn writeFile(arena: std.mem.Allocator, dir: []const u8, name: []const u8, text: []const u8) !void {
    const path = try std.fs.path.join(arena, &.{ dir, name });
    const path_z = try arena.dupeZ(u8, path);
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.FileNotWritten;
    defer _ = pfs.close(fd);
    if (!pfs.writeAll(fd, text)) return error.FileNotWritten;
}

fn providerJson(w: *std.Io.Writer, letter: u8, port: u16) !void {
    const upper = std.ascii.toUpper(letter);
    try w.print(
        \\"prov-{c}":{{"display_name":"Prov {c}","credential_kinds":["api_key"],"env_aliases":[{{"name":"PROV_{c}_TOKEN","kind":"api_key","canonical":true}}],"channels":[{{"id":"primary","base_url":"http://127.0.0.1:{d}/{c}","protocol":"anthropic_messages"}}],"models":[{{"request_model_id":"{c}-model","display_name":"{c} model"}},{{"request_model_id":"{c}-model-2","display_name":"{c} model 2"}}]}}
    , .{ letter, upper, upper, port, letter, letter, upper, letter, upper });
}

const Workspace = struct {
    arena_state: std.heap.ArenaAllocator,
    home: []const u8,
    state_root: []const u8,
    work: []const u8,
    server: *harness.MockServer,
    guards: [12]EnvGuard,

    fn start(self: *Workspace, home_buffer: []u8, tag: []const u8, global_default: bool) !void {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        self.arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena_state.deinit();
        const a = self.arena_state.allocator();
        g_runner_exe = try runnerBin(a);
        self.home = core.util_fs.testing.uniqueDir(home_buffer, tag);
        errdefer core.util_fs.testing.rmrfBestEffort(self.home);
        self.state_root = try std.fs.path.join(a, &.{ self.home, ".metacodes" });
        try core.util_fs.mkdirParents(self.state_root);
        self.work = try std.fs.path.join(a, &.{ self.home, "work" });
        try core.util_fs.mkdirParents(self.work);
        self.server = try harness.MockServer.startCassette(&.{ ANSWER_SSE, ANSWER_SSE, ANSWER_SSE, ANSWER_SSE }, 0);
        errdefer self.server.stop();

        var config: std.Io.Writer.Allocating = .init(a);
        const w = &config.writer;
        try w.writeAll("{\"custom_providers\":{");
        for ("abc", 0..) |letter, i| {
            if (i > 0) try w.writeByte(',');
            try providerJson(w, letter, self.server.port);
        }
        try w.writeAll(
            \\},"presets":{"a":{"target":{"kind":"auto_route","selector":"a-model"},"controls":{"reasoning_effort":{"text":"high"}}},"b":{"target":{"kind":"auto_route","selector":"b-model"}},"c":{"target":{"kind":"auto_route","selector":"c-model"}}}
        );
        if (!global_default) try w.writeAll(",\"global_default\":false");
        try w.writeByte('}');
        try writeFile(a, self.state_root, "config.json", config.written());
        try writeFile(a, self.state_root, ".env", "METACODES_PRESET=c\n");

        const home_z = try a.dupeZ(u8, self.home);
        self.guards = .{
            try EnvGuard.set("HOME", home_z.ptr),
            try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
            try EnvGuard.set("METACODES_JEV_URL", "off"),
            try EnvGuard.set("METACODES_NO_PROBE", "1"),
            try EnvGuard.set("METACODES_BASE_URL", null),
            try EnvGuard.set("METACODES_PRESET", null),
            try EnvGuard.set("METACODES_PROVIDER", null),
            try EnvGuard.set("METACODES_API_KEY_FD", null),
            try EnvGuard.set("METASK_API_KEY", null),
            try EnvGuard.set("PROV_A_TOKEN", "sk-a"),
            try EnvGuard.set("PROV_B_TOKEN", "sk-b"),
            try EnvGuard.set("PROV_C_TOKEN", "sk-c"),
        };
    }

    fn stop(self: *Workspace) void {
        self.server.stop();
        var i = self.guards.len;
        while (i > 0) {
            i -= 1;
            self.guards[i].restore();
        }
        core.util_fs.testing.rmrfBestEffort(self.home);
        self.arena_state.deinit();
    }

    fn requestAfter(self: *Workspace, index: usize) !harness.CapturedRequest {
        var waited: u64 = 0;
        while (self.server.requestCount() <= index) : (waited += 50) {
            if (waited >= TEAMMATE_WAIT_MS) return error.TeammateSentNoRequest;
            core.util_time.sleepMs(50);
        }
        return self.server.requestAt(index).?;
    }
};

const Lead = struct {
    io_rt: std.Io.Threaded,
    arena_state: std.heap.ArenaAllocator,
    app: *runner.app_module.App,

    fn start(self: *Lead, ws: *Workspace, args: []const []const u8, api_key: []const u8) !void {
        self.io_rt = @import("platform").signal.threadedIo(std.testing.allocator, .{});
        errdefer self.io_rt.deinit();
        self.arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena_state.deinit();
        const arena = self.arena_state.allocator();
        var argv: std.ArrayList([*:0]const u8) = .empty;
        for (args) |arg| try argv.append(arena, (try arena.dupeZ(u8, arg)).ptr);
        var config = runner.startup.parseArgsForTest(argv.items, arena, noHelp);
        try std.testing.expect(config.parse_error == null);
        config.state_root = ws.state_root;
        const host = try core.provider_host.Host.create(arena);
        defer host.destroy();
        var store = try core.provider_config_store.Store.initHome(arena, ws.state_root);
        defer store.deinit();
        host.adoptDurableState(&store);
        const outcome = try core.provider_startup.resolve(arena, &host.registry, .{
            .provider = config.provider_profile,
            .channel = config.provider_channel,
            .model = config.model,
            .base_url = config.base_url,
        });
        if (outcome == .failure) return error.LeadRouteNotResolved;
        runner.startup.applyStartupOutcome(&config, arena, outcome);
        self.app = try runner.app_module.App.initWithOptions(arena, self.io_rt.io(), config, api_key, .{
            .route_state = .{ .bound = .flag },
        });
    }

    fn ask(self: *Lead) !void {
        const code = try runner.repl_headless.run(self.app, self.arena_state.allocator(), "go", null, false, null);
        try std.testing.expectEqual(@as(u8, 0), code);
    }

    fn spawnTeammate(self: *Lead, ws: *Workspace) !void {
        var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
        try core.util_fs.mkdirParents(team.teamDirPath(ws.state_root, "proj", &dir_buffer));
        var team_file = team.TeamFile{
            .allocator = std.testing.allocator,
            .name = try std.testing.allocator.dupe(u8, "proj"),
            .lead_agent_id = try std.testing.allocator.dupe(u8, "team-lead@proj"),
            .lead_session_id = try std.testing.allocator.dupe(u8, self.app.session_id.asSlice()),
        };
        defer team_file.deinit();
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        try team.save(std.testing.allocator, &team_file, team.configPath(ws.state_root, "proj", &path_buffer));
        self.app.swarm.team_sanitized = try self.app.swarm.allocator.dupe(u8, "proj");
        _ = try tp.spawnTeammateProcess(&self.app.swarm, "worker", TEAMMATE_PROMPT, ws.work, "", "", self.app.session_id.asSlice(), null, &spawnRunnerTeammate, false, .{});
    }

    fn stop(self: *Lead) void {
        self.app.deinit();
        self.arena_state.deinit();
        self.io_rt.deinit();
    }
};

fn noHelp() void {}

const Seen = struct {
    path: []const u8,
    model: []u8,
    thinking: []u8,
    output_config: []u8,
};

fn seen(a: std.mem.Allocator, request: harness.CapturedRequest) !Seen {
    const line_end = std.mem.indexOf(u8, request.raw, "\r\n") orelse return error.MalformedRequest;
    var parts = std.mem.splitScalar(u8, request.raw[0..line_end], ' ');
    _ = parts.next();
    const path = parts.next() orelse return error.MalformedRequest;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, request.body(), .{});
    const object = parsed.object;
    return .{
        .path = path,
        .model = try std.json.Stringify.valueAlloc(a, object.get("model") orelse .null, .{}),
        .thinking = try std.json.Stringify.valueAlloc(a, object.get("thinking") orelse .null, .{}),
        .output_config = try std.json.Stringify.valueAlloc(a, object.get("output_config") orelse .null, .{}),
    };
}

fn expectTeammateOnLeadRoute(ws: *Workspace, letter: u8) !void {
    const a = ws.arena_state.allocator();
    const lead = try seen(a, ws.server.requestAt(0).?);
    const teammate_request = try ws.requestAfter(1);
    errdefer std.debug.print("teammate request:\n{s}\n", .{teammate_request.raw});
    try std.testing.expect(std.mem.indexOf(u8, teammate_request.body(), "TEAMMATE-ROUTE-MARK") != null);
    const teammate = try seen(a, teammate_request);
    const expected_path = try std.fmt.allocPrint(a, "/{c}/v1/messages", .{letter});
    const expected_model = try std.fmt.allocPrint(a, "\"{c}-model\"", .{letter});
    try std.testing.expectEqualStrings(expected_path, lead.path);
    try std.testing.expectEqualStrings(expected_model, lead.model);
    try std.testing.expectEqualStrings(expected_path, teammate.path);
    try std.testing.expectEqualStrings(expected_model, teammate.model);
    try std.testing.expectEqualStrings(lead.thinking, teammate.thinking);
    try std.testing.expectEqualStrings(lead.output_config, teammate.output_config);
}

const LEAD_ON_A = [_][]const u8{ "metacodes", "--provider", "prov-a", "--model", "a-model", "--reasoning-effort", "high" };

test "L2 a process teammate runs on the lead's provider, model and reasoning, not the preset its state root names" {
    var home_buffer: [256]u8 = undefined;
    var ws: Workspace = undefined;
    try ws.start(&home_buffer, "cc-zig-runner-teammate-route", true);
    defer ws.stop();
    var lead: Lead = undefined;
    try lead.start(&ws, &LEAD_ON_A, "sk-a");
    defer lead.stop();
    try lead.ask();
    const first = try seen(ws.arena_state.allocator(), ws.server.requestAt(0).?);
    try std.testing.expect(!std.mem.eql(u8, first.output_config, "null"));
    try lead.spawnTeammate(&ws);
    try expectTeammateOnLeadRoute(&ws, 'a');
}

test "L2 a process teammate starts on the lead's route when the state root turns global_default off" {
    var home_buffer: [256]u8 = undefined;
    var ws: Workspace = undefined;
    try ws.start(&home_buffer, "cc-zig-runner-teammate-route-local", false);
    defer ws.stop();
    var lead: Lead = undefined;
    try lead.start(&ws, &LEAD_ON_A, "sk-a");
    defer lead.stop();
    try lead.ask();
    try lead.spawnTeammate(&ws);
    try expectTeammateOnLeadRoute(&ws, 'a');
}

test "L2 a process teammate follows the route the lead moved to mid-session" {
    var home_buffer: [256]u8 = undefined;
    var ws: Workspace = undefined;
    try ws.start(&home_buffer, "cc-zig-runner-teammate-route-moved", true);
    defer ws.stop();
    var lead: Lead = undefined;
    try lead.start(&ws, &LEAD_ON_A, "sk-a");
    defer lead.stop();
    const host = try lead.app.providerHost();
    const catalog = host.kernel.catalogSnapshot();
    const target = for (catalog.items()) |*offer| {
        if (std.mem.eql(u8, offer.request_model_id, "b-model")) break offer;
    } else return error.OfferNotListed;
    const outcome = try lead.app.commitModelSelection(.{
        .offer_id = target.offer_id,
        .offer_revision = target.offer_revision,
        .controls = .{},
        .scope = .session,
    });
    try std.testing.expect(outcome == .committed);
    try lead.ask();
    try lead.spawnTeammate(&ws);
    try expectTeammateOnLeadRoute(&ws, 'b');
}
