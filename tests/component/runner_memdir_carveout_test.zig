const std = @import("std");
const harness = @import("harness");
const runner = @import("test_runner");
const core = @import("test_core");
const ppaths = @import("platform").paths;

const FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_final\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const MEMORY_TEXT = "the project mascot is a purple otter named Zibble";
const OUTSIDE_TEXT = "this file must not be written";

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

fn writeCalls(a: std.mem.Allocator, memory_path: []const u8, outside_path: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_tools\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n");
    const calls = [_]struct { path: []const u8, text: []const u8 }{
        .{ .path = memory_path, .text = MEMORY_TEXT },
        .{ .path = outside_path, .text = OUTSIDE_TEXT },
    };
    for (calls, 0..) |call, i| {
        var input: std.Io.Writer.Allocating = .init(a);
        defer input.deinit();
        try input.writer.print("{f}", .{std.json.fmt(.{ .file_path = call.path, .content = call.text }, .{})});
        try w.print("data: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_write_{d}\",\"name\":\"Write\",\"input\":{{}}}}}}\n\n", .{ i, i });
        try w.print("data: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{f}}}}}\n\n", .{ i, std.json.fmt(input.written(), .{}) });
        try w.print("data: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{i});
    }
    try w.writeAll("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n");
    try w.writeAll("data: {\"type\":\"message_stop\"}\n\n");
    return out.toOwnedSlice();
}

fn toolResultFor(a: std.mem.Allocator, body: []const u8, id: []const u8) !std.json.ObjectMap {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const messages = parsed.object.get("messages") orelse return error.MissingMessages;
    for (messages.array.items) |message| {
        const content = message.object.get("content") orelse continue;
        if (content != .array) continue;
        for (content.array.items) |block| {
            if (block != .object) continue;
            const kind = block.object.get("type") orelse continue;
            if (!std.mem.eql(u8, kind.string, "tool_result")) continue;
            const tool_use_id = block.object.get("tool_use_id") orelse continue;
            if (std.mem.eql(u8, tool_use_id.string, id)) return block.object;
        }
    }
    return error.MissingToolResult;
}

fn isError(result: std.json.ObjectMap) bool {
    const flag = result.get("is_error") orelse return false;
    return flag == .bool and flag.bool;
}

test "L2 a headless session in default permission mode writes into its memory directory without asking and still refuses a write outside it" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    try tmp.dir.createDirPath(std.testing.io, ".metacodes");
    const state_root = try std.fs.path.join(arena, &.{ root, ".metacodes" });
    const cwd = try core.util_fs.getCwd(arena);
    var memdir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const memdir = core.memdir.memdirPath(state_root, cwd, &memdir_buffer);
    try std.testing.expect(memdir.len > 0);
    const memory_path = try std.fs.path.join(arena, &.{ memdir, "mascot.md" });
    const outside_path = try std.fs.path.join(arena, &.{ root, "outside.md" });

    const home_z = try arena.dupeZ(u8, root);
    const guards = [_]EnvGuard{
        try EnvGuard.set("HOME", home_z.ptr),
        try EnvGuard.set("METACODES_NO_PROBE", "1"),
        try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
        try EnvGuard.set("CLAUDE_CODE_DISABLE_AUTO_MEMORY", null),
        try EnvGuard.set("CODEX_HOME", null),
    };
    defer for (guards) |guard| guard.restore();

    const calls = try writeCalls(arena, memory_path, outside_path);
    var server = try harness.MockServer.startCassette(&.{ calls, FINAL_SSE }, 0);
    defer server.stop();
    const url = try arena.dupeZ(u8, try server.urlOwned(arena));
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "--permission", "default", "--base-url", url.ptr, "--model", "test-model" }, arena, noHelp);
    try std.testing.expect(config.parse_error == null);
    config.state_root = state_root;

    var io_runtime = @import("platform").signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    const app = try runner.app_module.App.init(arena, io_runtime.io(), config, "test-key");
    defer app.deinit();
    try std.testing.expectEqualStrings(memdir, app.memdir_abs);

    _ = try runner.repl_headless.run(app, arena, "remember the mascot", null, false, null);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    const answered = server.requestAt(1).?.body();
    const memory_result = try toolResultFor(arena, answered, "tu_write_0");
    const outside_result = try toolResultFor(arena, answered, "tu_write_1");
    try std.testing.expect(!isError(memory_result));
    try std.testing.expect(isError(outside_result));

    var read_buffer: [256]u8 = undefined;
    const written = try std.Io.Dir.cwd().readFile(std.testing.io, memory_path, &read_buffer);
    try std.testing.expectEqualStrings(MEMORY_TEXT, written);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, outside_path, .{}));
}

fn noHelp() void {}
