const std = @import("std");
const harness = @import("harness");
const cc = @import("test_core");
const tinykg_binary = @import("tinykg_binary.zig");

const END_TURN =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"done\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const Step = struct {
    tool: []const u8,
    input: []const u8,
};

fn stepSse(arena: std.mem.Allocator, index: usize, step: Step) ![]const u8 {
    const encoded = try std.json.Stringify.valueAlloc(arena, step.input, .{});
    return std.fmt.allocPrint(
        arena,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"m{d}\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"t{d}\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{ index, index, step.tool, encoded },
    );
}

const Session = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8 = "",
    bash: bool = true,
    preview: cc.types_mod.PreviewFeatures = .{ .task_verification = true },
    store: cc.task_store.TaskStore,

    fn init(self: *Session) !void {
        self.* = .{
            .arena = .init(std.testing.allocator),
            .tmp = std.testing.tmpDir(.{}),
            .store = cc.task_store.TaskStore.init(std.testing.allocator),
        };
        const buf = try self.arena.allocator().alloc(u8, std.fs.max_path_bytes);
        self.root = harness.normalizeSlashes(buf[0..try self.tmp.dir.realPath(std.testing.io, buf)]);
    }

    fn deinit(self: *Session) void {
        self.store.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn lastResultAfter(self: *Session, kg: ?*cc.kg_client.KgClient, steps: []const Step) ![]const u8 {
        const a = std.testing.allocator;
        const arena = self.arena.allocator();
        const responses = try arena.alloc([]const u8, steps.len + 1);
        for (steps, 0..) |step, index| responses[index] = try stepSse(arena, index, step);
        responses[steps.len] = END_TURN;

        var server = try harness.MockServer.startCassette(responses, 0);
        defer server.stop();
        const url = try server.urlOwned(a);
        defer a.free(url);
        var io_runtime = @import("platform").signal.threadedIo(a, .{});
        defer io_runtime.deinit();
        var client = cc.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "key", "model", url);
        defer client.deinit();
        var conversation = cc.conversation.Conversation.init(a);
        defer conversation.deinit();
        try conversation.appendText(.user, "do the work");
        var permission = cc.permission.createContext(.bypass_permissions, a);
        permission.no_interactive_prompt = true;
        const defs = try cc.tools.toToolDefinitions(a);
        defer a.free(defs);
        const without_bash = try arena.alloc(@TypeOf(defs[0]), defs.len);
        var kept: usize = 0;
        for (defs) |def| {
            if (std.mem.eql(u8, def.name, "Bash")) continue;
            without_bash[kept] = def;
            kept += 1;
        }
        const offered = if (self.bash) defs else without_bash[0..kept];
        var writer = cc.writer_backend.WriterBackend.initNull();
        const backend = writer.backend();
        const result = try cc.agent_loop.run(&conversation, client.provider(), offered, &permission, .{
            .max_turns = 20,
            .preview = self.preview,
            .system_prompt = "STABLE-PREFIX",
            .tasks = &self.store,
            .kg = kg,
            .kg_projects_dir = if (kg != null) self.root else "",
            .cwd_abs = self.root,
            .home_dir = self.root,
            .auto_compact_threshold = std.math.maxInt(usize),
        }, &backend, a);
        try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, result.stop_reason);
        return lastToolResult(arena, server.requestAt(steps.len).?.body());
    }

    fn write(self: *Session, name: []const u8, content: []const u8) !Step {
        return .{ .tool = "Write", .input = try std.fmt.allocPrint(
            self.arena.allocator(),
            "{{\"file_path\":\"{s}/{s}\",\"content\":\"{s}\"}}",
            .{ self.root, name, content },
        ) };
    }
};

fn lastToolResult(arena: std.mem.Allocator, body: []const u8) ![]const u8 {
    const request = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const messages = request.object.get("messages").?.array.items;
    var index = messages.len;
    while (index > 0) {
        index -= 1;
        const content = messages[index].object.get("content").?;
        if (content != .array) continue;
        for (content.array.items) |block| {
            const result = block.object.get("content") orelse continue;
            return if (result == .string) result.string else try std.json.Stringify.valueAlloc(arena, result, .{});
        }
    }
    return error.NoToolResult;
}

fn expectContains(text: []const u8, expected: []const u8) !void {
    if (std.mem.indexOf(u8, text, expected) != null) return;
    std.debug.print("missing: {s}\nin: {s}\n", .{ expected, text });
    return error.TextNotFound;
}

fn closingEvidence(arena: std.mem.Allocator, kg: *cc.kg_client.KgClient, node: u64) ![]const u8 {
    const payload = try kg.neighborsJson(node, 20);
    defer kg.allocator.free(payload);
    const Neighbors = struct { edges: []const struct { dst: u64 } };
    const neighbors = try std.json.parseFromSliceLeaky(Neighbors, arena, payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    for (neighbors.edges) |edge| {
        const text = kg.fetchNodeText(edge.dst) catch continue;
        defer kg.allocator.free(text);
        if (std.mem.indexOf(u8, text, "completion evidence") != null) return arena.dupe(u8, text);
    }
    return error.NoClosingEvidence;
}

const CREATE = Step{ .tool = "TaskCreate", .input = "{\"subject\":\"limit memory\",\"description\":\"stay below the limit\",\"verification\":{\"criteria\":\"ready file present\",\"command\":\"test -f ready.txt\"}}" };
const CHECK = Step{ .tool = "Bash", .input = "{\"command\":\"test -f ready.txt\"}" };
const COMPLETE = Step{ .tool = "TaskUpdate", .input = "{\"taskId\":\"1\",\"status\":\"completed\",\"conclusion\":\"not directly comparable\"}" };

fn expectOpen(session: *Session) !void {
    try std.testing.expectEqual(.pending, session.store.get("1").?.status);
}

test "L2 a task without a verification cannot be completed by TaskUpdate or TaskStop" {
    const create = Step{ .tool = "TaskCreate", .input = "{\"subject\":\"s\",\"description\":\"d\"}" };
    const stop = Step{ .tool = "TaskStop", .input = "{\"taskId\":\"1\"}" };
    for ([_]Step{ COMPLETE, stop }) |closing| {
        var session: Session = undefined;
        try session.init();
        defer session.deinit();
        try expectContains(try session.lastResultAfter(null, &.{ create, closing }), "has no verification");
        try expectOpen(&session);
    }
}

test "L2 task_verification alone decides whether a completion is checked" {
    const Features = cc.types_mod.PreviewFeatures;
    for ([_]Features{ .none, Features.all.with(.task_verification, false).with(.task_evidence, false) }) |preview| {
        var session: Session = undefined;
        try session.init();
        defer session.deinit();
        session.preview = preview;
        try expectContains(try session.lastResultAfter(null, &.{ CREATE, COMPLETE }), "\"ok\":true");
        try std.testing.expectEqual(.completed, session.store.get("1").?.status);
    }
}

test "L2 a conclusion does not replace running the verification command" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const refused = try session.lastResultAfter(null, &.{ CREATE, COMPLETE });
    try expectContains(refused, "stays open");
    try expectContains(refused, "test -f ready.txt");
    try expectOpen(&session);
}

test "L2 a failed verification keeps the task open and a passed one completes it" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    try expectContains(try session.lastResultAfter(null, &.{ CREATE, CHECK, COMPLETE }), "exited with code 1");
    try expectOpen(&session);
    try expectContains(try session.lastResultAfter(null, &.{ try session.write("ready.txt", "x"), CHECK, COMPLETE }), "\"ok\":true");
    try std.testing.expectEqual(.completed, session.store.get("1").?.status);
}

test "L2 a file change after the verification requires running it again" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const refused = try session.lastResultAfter(null, &.{ try session.write("ready.txt", "x"), CREATE, CHECK, try session.write("other.txt", "y"), COMPLETE });
    try expectContains(refused, "since the last file change");
    try expectOpen(&session);
}

test "L2 files written by one task's check do not void another task's passed check" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const create_build = Step{ .tool = "TaskCreate", .input = "{\"subject\":\"build\",\"description\":\"d\",\"verification\":{\"criteria\":\"builds\",\"command\":\"date > built.txt && test -s built.txt\"}}" };
    const build = Step{ .tool = "Bash", .input = "{\"command\":\"date > built.txt && test -s built.txt\"}" };
    const complete_build = Step{ .tool = "TaskUpdate", .input = "{\"taskId\":\"2\",\"status\":\"completed\"}" };
    const other_change = Step{ .tool = "Bash", .input = "{\"command\":\"date > notes.txt\"}" };
    _ = try session.lastResultAfter(null, &.{ try session.write("ready.txt", "x"), CREATE, create_build });
    try expectContains(try session.lastResultAfter(null, &.{ CHECK, other_change, COMPLETE }), "since the last file change");
    try expectContains(try session.lastResultAfter(null, &.{ CHECK, build, COMPLETE }), "\"ok\":true");
    try expectContains(try session.lastResultAfter(null, &.{complete_build}), "\"ok\":true");
}

test "L2 the model can replace the verification, and only the new command counts" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const replace = Step{ .tool = "TaskUpdate", .input = "{\"taskId\":\"1\",\"verification\":{\"criteria\":\"no draft left\",\"command\":\"test ! -f draft.txt\"}}" };
    const new_check = Step{ .tool = "Bash", .input = "{\"command\":\"test ! -f draft.txt\"}" };
    const refused = try session.lastResultAfter(null, &.{ try session.write("ready.txt", "x"), CREATE, CHECK, replace, COMPLETE });
    try expectContains(refused, "test ! -f draft.txt");
    try expectOpen(&session);
    try expectContains(session.store.get("1").?.description, "stay below the limit");
    try expectContains(try session.lastResultAfter(null, &.{ new_check, COMPLETE }), "\"ok\":true");
}

test "L2 a task another process added to the shared list is checked by its current verification" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const mirror = try std.fmt.allocPrint(session.arena.allocator(), "{s}/tasks.json", .{session.root});
    try session.store.setMirror(mirror);
    try session.store.loadFromMirror();
    var teammate = cc.task_store.TaskStore.init(std.testing.allocator);
    defer teammate.deinit();
    try teammate.setMirror(mirror);
    _ = try teammate.create("shared", "shared work\n[verification] {\"criteria\":\"ready\",\"command\":\"test -f ready.txt\"}", null);
    try expectContains(try session.lastResultAfter(null, &.{COMPLETE}), "test -f ready.txt");
    try expectContains(try session.lastResultAfter(null, &.{ try session.write("ready.txt", "x"), CHECK, COMPLETE }), "\"ok\":true");
}

test "L2 without Bash plain tasks complete, but a task that has a verification stays open" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    _ = try session.lastResultAfter(null, &.{CREATE});
    session.bash = false;
    try expectContains(try session.lastResultAfter(null, &.{COMPLETE}), "not available here");
    try expectOpen(&session);
    try expectContains(try session.lastResultAfter(null, &.{CREATE}), "Leave verification out");
    const plain = Step{ .tool = "TaskCreate", .input = "{\"subject\":\"s\",\"description\":\"d\"}" };
    const complete_plain = Step{ .tool = "TaskUpdate", .input = "{\"taskId\":\"2\",\"status\":\"completed\"}" };
    try expectContains(try session.lastResultAfter(null, &.{ plain, complete_plain }), "\"ok\":true");
}

test "L2 a TinyKG task keeps its verification and stores the run as closing evidence" {
    const a = std.testing.allocator;
    const bin = tinykg_binary.find(a) orelse return error.SkipZigTest;
    defer a.free(bin);
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const arena = session.arena.allocator();
    var kg = try cc.kg_client.KgClient.init(a, .{
        .state_root = session.root,
        .domain = "verification",
        .config_bin = bin,
        .config_store = try std.fmt.allocPrint(arena, "{s}/tasks.kg", .{session.root}),
        .env_bin = "",
        .env_store = "",
    });
    defer kg.deinit();
    kg.ensureReady();
    if (!kg.ready) return error.SkipZigTest;

    const created = try session.lastResultAfter(&kg, &.{CREATE});
    const id_start = std.mem.indexOf(u8, created, "kg-").? + "kg-".len;
    const id = created[id_start..std.mem.indexOfScalarPos(u8, created, id_start, '"').?];
    const complete = Step{ .tool = "TaskUpdate", .input = try std.fmt.allocPrint(arena, "{{\"taskId\":\"kg-{s}\",\"status\":\"completed\",\"conclusion\":\"checked\"}}", .{id}) };
    const stop = Step{ .tool = "TaskStop", .input = try std.fmt.allocPrint(arena, "{{\"taskId\":\"kg-{s}\"}}", .{id}) };
    const replace = Step{ .tool = "TaskUpdate", .input = try std.fmt.allocPrint(arena, "{{\"taskId\":\"kg-{s}\",\"verification\":{{\"criteria\":\"peak, in MB\",\"command\":\"test 1 -eq 1 && echo \\\"4.2 MB\\\"\"}}}}", .{id}) };
    const reword = Step{ .tool = "TaskUpdate", .input = try std.fmt.allocPrint(arena, "{{\"taskId\":\"kg-{s}\",\"description\":\"stay below 4 MB\"}}", .{id}) };
    const new_check = Step{ .tool = "Bash", .input = "{\"command\":\"test 1 -eq 1 && echo \\\"4.2 MB\\\"\"}" };

    try expectContains(try session.lastResultAfter(&kg, &.{complete}), "test -f ready.txt");
    try expectContains(try session.lastResultAfter(&kg, &.{stop}), "stays open");
    try expectContains(try session.lastResultAfter(&kg, &.{ replace, reword }), "\"updated\":true");
    const node = try std.fmt.parseInt(u64, id, 10);
    const text = try kg.fetchNodeText(node);
    defer kg.allocator.free(text);
    try expectContains(text, "limit memory\nstay below 4 MB\n[verification] {\"criteria\":\"peak, in MB\"");
    try expectContains(try session.lastResultAfter(&kg, &.{ new_check, complete }), "\"closed\":true");
    try std.testing.expectEqual(.completed, try kg.taskStatus(node));
    const evidence = try closingEvidence(arena, &kg, node);
    try expectContains(evidence, "criteria: peak, in MB");
    try expectContains(evidence, "output: 4.2 MB");
    try expectContains(try session.lastResultAfter(&kg, &.{replace}), "is already completed");
}
