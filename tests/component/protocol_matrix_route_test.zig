const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const core = @import("test_core");

const testing = std.testing;
const gateway = harness.protocol_gateway;

const FIXTURE = @embedFile("../fixtures/protocol_matrix/v1.json");
const SESSION_TOKEN = "at-matrix-session";
const SECRETS = [_][]const u8{ "sk-matrix-", SESSION_TOKEN };

const Group = enum { base_url, protocol, custom, metask_session, subagent, request_fields };

const Header = struct { name: []const u8, value: []const u8 };

const ExpectedRequest = struct {
    line: []const u8,
    wire: ?gateway.Wire = null,
    model: ?[]const u8 = null,
    headers: []const Header = &.{},
    absent_headers: []const []const u8 = &.{},
    fields: []const []const u8 = &.{},
    absent_fields: []const []const u8 = &.{},
};

const Expect = struct {
    exit: i32 = 0,
    requests: []const ExpectedRequest,
    stdout: ?[]const u8 = null,
    stderr: ?[]const u8 = null,
    stderr_absent: ?[]const u8 = null,
};

const Pending = struct { cell: []const u8, reason: []const u8 };

const Row = struct {
    id: []const u8,
    group: Group,
    cell: []const u8,
    args: []const []const u8,
    env: []const []const u8 = &.{},
    config: ?[]const u8 = null,
    models: ?std.json.Value = null,
    metask_session: bool = false,
    probe: bool = false,
    script: gateway.Script = .{},
    expect: Expect,
    pending: ?Pending = null,
};

const Fixture = struct {
    version: u32,
    configs: std.json.ArrayHashMap(std.json.Value),
    rows: []const Row,
};

const Binary = enum {
    runner,
    cli,

    fn variable(self: Binary) [*:0]const u8 {
        return switch (self) {
            .runner => "METACODES_TEST_RUNNER_BIN",
            .cli => "METACODES_TEST_CLI_BIN",
        };
    }
};

const Run = struct { exit_code: i32, stdout: []const u8, stderr: []const u8 };

fn parseFixture(arena: std.mem.Allocator) !Fixture {
    return std.json.parseFromSliceLeaky(Fixture, arena, FIXTURE, .{});
}

fn withOrigin(arena: std.mem.Allocator, text: []const u8, origin: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, arena, text, "{origin}", origin);
}

const Case = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    state: []const u8,
    work: []const u8,
    home: []const u8,

    fn init(arena: std.mem.Allocator) !Case {
        var self: Case = undefined;
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try arena.dupe(u8, root_buf[0..try self.tmp.dir.realPath(testing.io, &root_buf)]);
        for ([_][]const u8{ "state", "state/oauth", "work", "home" }) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        self.state = try std.fs.path.join(arena, &.{ self.root, "state" });
        self.work = try std.fs.path.join(arena, &.{ self.root, "work" });
        self.home = try std.fs.path.join(arena, &.{ self.root, "home" });
        return self;
    }

    fn deinit(self: *Case) void {
        self.tmp.cleanup();
    }

    fn run(self: *Case, arena: std.mem.Allocator, binary_path: []const u8, env: []const []const u8, args: []const []const u8, probe: bool) !Run {
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        const base = [_][]const u8{
            "/usr/bin/env",
            "-i",
            try std.fmt.allocPrint(arena, "HOME={s}", .{self.home}),
            "PATH=/usr/bin:/bin",
            "TZ=UTC",
            "LANG=C",
            "METACODES_KG_AUTOSTART=0",
            "METACODES_JEV_URL=off",
            "METACODES_NO_UPDATE_CHECK=1",
            "METASK_SITE_URL=http://127.0.0.1:9",
        };
        for (base) |arg| try argv.append(arena, (try arena.dupeZ(u8, arg)).ptr);
        if (!probe) try argv.append(arena, "METACODES_NO_PROBE=1");
        for (env) |assignment| try argv.append(arena, (try arena.dupeZ(u8, assignment)).ptr);
        for ([_][]const u8{ binary_path, "--state-dir", self.state }) |arg| try argv.append(arena, (try arena.dupeZ(u8, arg)).ptr);
        for (args) |arg| try argv.append(arena, (try arena.dupeZ(u8, arg)).ptr);
        try argv.append(arena, null);
        const out = try core.tools_common.spawnCaptureWithStderrTimed(argv.items, arena, null, 60_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, self.work);
        return .{ .exit_code = out.exit_code, .stdout = out.stdout, .stderr = out.stderr };
    }

    fn storeSession(self: *Case, arena: std.mem.Allocator, origin: []const u8) !void {
        const token_json = try std.fmt.allocPrint(arena,
            \\{{"access_token":"{s}","refresh_token":"mrt-{s}","token_type":"bearer","expires_in":3600,"gateway_url":"{s}","models_url":"{s}/v1/models","scope":"read model:invoke"}}
        , .{ SESSION_TOKEN, SESSION_TOKEN, origin, origin });
        try core.api_provider_login.importTokenResponse(testing.allocator, self.state, core.provider_ids.Slug.lit("metask"), token_json, null, null);
    }
};

fn binaryPath(arena: std.mem.Allocator, binary: Binary) ![]const u8 {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const raw = std.c.getenv(binary.variable()) orelse return error.SkipZigTest;
    return std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.mem.span(raw), arena);
}

fn bodyFields(arena: std.mem.Allocator, body: []const u8) ?std.json.ObjectMap {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return null;
    return if (parsed == .object) parsed.object else null;
}

fn bodyModel(arena: std.mem.Allocator, body: []const u8) ?[]const u8 {
    const fields = bodyFields(arena, body) orelse return null;
    const model = fields.get("model") orelse return null;
    return if (model == .string) model.string else null;
}

fn evaluate(arena: std.mem.Allocator, row: Row, run: Run, gw: *gateway.ProtocolGateway) !?[]const u8 {
    const expect = row.expect;
    if (run.exit_code != expect.exit) return try std.fmt.allocPrint(arena, "exit {d}, expected {d}", .{ run.exit_code, expect.exit });
    if (gw.captureOverflowed()) return "the gateway recorded more requests than it keeps";
    for (0..gw.requestCount()) |index| {
        const request = gw.requestAt(index).?;
        const by_path = gateway.pathWire(request.path()) orelse continue;
        const by_body = gateway.bodyWire(arena, request.body()) orelse continue;
        if (by_path != by_body) return try std.fmt.allocPrint(arena, "request {d} `{s}` carries a {s} body", .{ index, request.line(), @tagName(by_body) });
    }
    if (gw.requestCount() != expect.requests.len) return try std.fmt.allocPrint(arena, "{d} requests, expected {d}", .{ gw.requestCount(), expect.requests.len });
    for (expect.requests, 0..) |wanted, index| {
        const request = gw.requestAt(index).?;
        if (!std.mem.eql(u8, request.line(), wanted.line)) return try std.fmt.allocPrint(arena, "request {d} is `{s}`, expected `{s}`", .{ index, request.line(), wanted.line });
        if (wanted.wire) |wire| {
            const body_wire = gateway.bodyWire(arena, request.body());
            if (body_wire != wire) return try std.fmt.allocPrint(arena, "request {d} carries a {s} body, expected {s}", .{ index, if (body_wire) |found| @tagName(found) else "unrecognized", @tagName(wire) });
        }
        if (wanted.model) |model| {
            const sent = bodyModel(arena, request.body()) orelse "";
            if (!std.mem.eql(u8, sent, model)) return try std.fmt.allocPrint(arena, "request {d} names model `{s}`, expected `{s}`", .{ index, sent, model });
        }
        for (wanted.headers) |header| {
            const sent = request.header(header.name) orelse return try std.fmt.allocPrint(arena, "request {d} has no {s} header", .{ index, header.name });
            if (!std.mem.eql(u8, sent, header.value)) return try std.fmt.allocPrint(arena, "request {d} {s} header differs from the expected value", .{ index, header.name });
        }
        for (wanted.absent_headers) |name| {
            if (request.header(name) != null) return try std.fmt.allocPrint(arena, "request {d} carries a {s} header", .{ index, name });
        }
        if (wanted.fields.len + wanted.absent_fields.len > 0) {
            const fields = bodyFields(arena, request.body()) orelse return try std.fmt.allocPrint(arena, "request {d} has no JSON object body", .{index});
            for (wanted.fields) |name| {
                if (fields.get(name) == null) return try std.fmt.allocPrint(arena, "request {d} body lacks {s}", .{ index, name });
            }
            for (wanted.absent_fields) |name| {
                if (fields.get(name) != null) return try std.fmt.allocPrint(arena, "request {d} body carries {s}", .{ index, name });
            }
        }
    }
    if (expect.stdout) |text| if (std.mem.indexOf(u8, run.stdout, text) == null) return try std.fmt.allocPrint(arena, "stdout lacks `{s}`", .{text});
    if (expect.stderr) |raw| {
        const text = try withOrigin(arena, raw, try gw.origin(arena));
        if (std.mem.indexOf(u8, run.stderr, text) == null) return try std.fmt.allocPrint(arena, "stderr lacks `{s}`", .{text});
    }
    if (expect.stderr_absent) |text| if (std.mem.indexOf(u8, run.stderr, text) != null) return try std.fmt.allocPrint(arena, "stderr carries `{s}`", .{text});
    for (SECRETS) |secret| {
        if (std.mem.indexOf(u8, run.stdout, secret) != null or std.mem.indexOf(u8, run.stderr, secret) != null)
            return "a credential reached stdout or stderr";
    }
    return null;
}

fn report(row: Row, binary: Binary, verdict: []const u8, run: Run, gw: *gateway.ProtocolGateway) void {
    std.debug.print("protocol matrix row {s} ({s}) on {s}: {s}\n", .{ row.id, row.cell, @tagName(binary), verdict });
    for (0..gw.requestCount()) |index| std.debug.print("  request {d}: {s}\n", .{ index, gw.requestAt(index).?.line() });
    const tail = run.stderr[run.stderr.len -| 2000..];
    std.debug.print("  exit {d}; stderr tail:\n{s}\n", .{ run.exit_code, tail });
}

fn runRow(arena: std.mem.Allocator, fixture: Fixture, row: Row, binary: Binary, binary_path: []const u8) !bool {
    const models_body = if (row.models) |models| try std.json.Stringify.valueAlloc(arena, models, .{}) else "{\"object\":\"list\",\"data\":[]}";
    const gw = try gateway.ProtocolGateway.start(.{ .models_body = models_body, .script = row.script });
    defer gw.stop();
    const origin = try gw.origin(arena);
    var case = try Case.init(arena);
    defer case.deinit();
    if (row.config) |name| {
        const config = fixture.configs.map.get(name) orelse return error.UnknownMatrixConfig;
        const text = try withOrigin(arena, try std.json.Stringify.valueAlloc(arena, config, .{}), origin);
        try case.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/config.json", .data = text });
    }
    if (row.metask_session) try case.storeSession(arena, origin);
    var env: std.ArrayList([]const u8) = .empty;
    for (row.env) |assignment| try env.append(arena, try withOrigin(arena, assignment, origin));
    var args: std.ArrayList([]const u8) = .empty;
    for (row.args) |arg| try args.append(arena, try withOrigin(arena, arg, origin));
    const run = try case.run(arena, binary_path, env.items, args.items, row.probe);
    const mismatch = try evaluate(arena, row, run, gw);
    if (row.pending) |pending| {
        if (mismatch == null) {
            report(row, binary, try std.fmt.allocPrint(arena, "meets its expectation now; remove its pending mark ({s})", .{pending.cell}), run, gw);
            return false;
        }
        return true;
    }
    if (mismatch) |text| {
        report(row, binary, text, run, gw);
        return false;
    }
    return true;
}

fn runGroup(group: Group) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fixture = try parseFixture(arena);
    var failed: usize = 0;
    var ran: usize = 0;
    for ([_]Binary{ .runner, .cli }) |binary| {
        const binary_path = try binaryPath(arena, binary);
        for (fixture.rows) |row| {
            if (row.group != group) continue;
            if (!try runRow(arena, fixture, row, binary, binary_path)) failed += 1;
            ran += 1;
        }
    }
    try testing.expect(ran > 0);
    try testing.expectEqual(@as(usize, 0), failed);
}

test "protocol matrix fixture: unique row ids, rows in every group, every config used and defined, an expectation on each row and a named cell and reason on every pending row" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fixture = try parseFixture(arena);
    try testing.expectEqual(@as(u32, 1), fixture.version);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var per_group = std.EnumArray(Group, usize).initFill(0);
    var used: std.StringHashMapUnmanaged(void) = .empty;
    for (fixture.rows) |row| {
        const slot = try seen.getOrPut(arena, row.id);
        try testing.expect(!slot.found_existing);
        per_group.getPtr(row.group).* += 1;
        try testing.expect(row.cell.len > 0);
        try testing.expect(row.expect.requests.len > 0 or row.expect.exit != 0);
        for (row.expect.requests) |request| try testing.expect(std.mem.startsWith(u8, request.line, "POST ") or std.mem.startsWith(u8, request.line, "GET "));
        if (row.pending) |pending| {
            try testing.expect(std.mem.startsWith(u8, pending.cell, "K"));
            try testing.expect(pending.reason.len > 0);
        }
        if (row.metask_session) try testing.expect(row.probe);
        if (row.config) |name| {
            try testing.expect(fixture.configs.map.contains(name));
            try used.put(arena, name, {});
        }
    }
    for (fixture.configs.map.keys()) |name| try testing.expect(used.contains(name));
    for (std.enums.values(Group)) |group| try testing.expect(per_group.get(group) > 0);
}

test "protocol matrix gateway: a request body's fields tell its protocol" {
    const a = testing.allocator;
    try testing.expectEqual(@as(?gateway.Wire, .messages), gateway.bodyWire(a, "{\"model\":\"m\",\"max_tokens\":8,\"messages\":[],\"stream\":true}"));
    try testing.expectEqual(@as(?gateway.Wire, .chat), gateway.bodyWire(a, "{\"model\":\"m\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[]}"));
    try testing.expectEqual(@as(?gateway.Wire, .responses), gateway.bodyWire(a, "{\"model\":\"m\",\"input\":[],\"stream\":true,\"store\":false}"));
    try testing.expectEqual(@as(?gateway.Wire, null), gateway.bodyWire(a, "{\"model\":\"m\"}"));
    try testing.expectEqual(@as(?gateway.Wire, null), gateway.bodyWire(a, "not json"));
    try testing.expectEqual(@as(?gateway.Wire, .messages), gateway.pathWire("/anthropic/v1/messages"));
    try testing.expectEqual(@as(?gateway.Wire, .chat), gateway.pathWire("/v1/chat/completions/"));
    try testing.expectEqual(@as(?gateway.Wire, .responses), gateway.pathWire("/coding/v1/responses"));
    try testing.expectEqual(@as(?gateway.Wire, .models), gateway.pathWire("/v1/models?limit=1000"));
    try testing.expectEqual(@as(?gateway.Wire, null), gateway.pathWire("/relay/v1/completions"));
}

test "protocol matrix gateway: each protocol's path is answered in that protocol, a scripted Task call comes first, an unknown path gets 404, and every request is recorded" {
    const a = testing.allocator;
    const gw = try gateway.ProtocolGateway.start(.{ .models_body = "{\"data\":[]}", .script = .{ .chat = &.{.task} } });
    defer gw.stop();
    const cases = [_]struct { path: []const u8, wanted: []const u8 }{
        .{ .path = "/v1/messages", .wanted = gateway.MESSAGES_REPLY_TEXT },
        .{ .path = "/v1/chat/completions", .wanted = "\"name\":\"Task\"" },
        .{ .path = "/v1/chat/completions", .wanted = gateway.CHAT_REPLY_TEXT },
        .{ .path = "/relay/v1/completions", .wanted = gateway.CHAT_REPLY_TEXT },
        .{ .path = "/v1/responses", .wanted = gateway.RESPONSES_REPLY_TEXT },
        .{ .path = "/v1/models", .wanted = "{\"data\":[]}" },
        .{ .path = "/v1/other", .wanted = "404 Not Found" },
    };
    for (cases) |case| {
        const raw = try std.fmt.allocPrint(a, "POST {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Probe: yes\r\nContent-Length: 2\r\n\r\n{{}}", .{case.path});
        defer a.free(raw);
        const answer = try harness.clientRoundtrip(a, gw.port, raw, null);
        defer a.free(answer);
        if (std.mem.indexOf(u8, answer, case.wanted) == null) {
            std.debug.print("{s}: expected `{s}` in:\n{s}\n", .{ case.path, case.wanted, answer });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(cases.len, gw.requestCount());
    const first = gw.requestAt(0).?;
    try testing.expectEqualStrings("POST /v1/messages HTTP/1.1", first.line());
    try testing.expectEqualStrings("POST", first.method());
    try testing.expectEqualStrings("/v1/messages", first.path());
    try testing.expectEqualStrings("yes", first.header("x-probe").?);
    try testing.expectEqualStrings("{}", first.body());
}

test "protocol matrix -p: --base-url with and without --provider, ending at the origin, at /v1 or at the full endpoint, reaches each protocol's path" {
    try runGroup(.base_url);
}

test "protocol matrix -p: --openai-protocol and METACODES_OPENAI_PROTOCOL send a body of the protocol they name to that protocol's path" {
    try runGroup(.protocol);
}

test "protocol matrix -p: a config.json provider and a preset reach their channel's path with the header their auth names" {
    try runGroup(.custom);
}

test "protocol matrix -p: a Metask sign-in lists the gateway and sends each model to the endpoint the list serves it on" {
    try runGroup(.metask_session);
}

test "protocol matrix -p: a Task sub-agent sends its turns to the parent's path with the parent's header" {
    try runGroup(.subagent);
}

test "protocol matrix -p: a request field the route's protocol cannot carry is left out of the body and said once" {
    try runGroup(.request_fields);
}
