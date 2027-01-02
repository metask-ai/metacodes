const std = @import("std");
const core = @import("test_core");
const runner = @import("test_runner");
const file_lock = core.util_file_lock;
const transcript = core.transcript;
const SessionHost = core.session_host.SessionHost;

const Killed = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    cwd: []const u8,
    sessions_root: []const u8,
    id: core.session_id.SessionId,
    dir: []const u8,
    fake: file_lock.for_tests.FakeClock,

    fn init(self: *Killed) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena_state = .init(std.testing.allocator);
        errdefer self.arena_state.deinit();
        const arena = self.arena_state.allocator();
        try self.tmp.dir.createDirPath(std.testing.io, "state");
        self.cwd = try core.util_fs.getCwd(arena);
        self.sessions_root = try self.tmp.dir.realPathFileAlloc(std.testing.io, "state", arena);
        self.id = transcript.genSessionId();
        self.dir = try transcript.sessionDir(arena, .{ .path = self.sessions_root }, self.cwd, self.id);
        try core.util_fs.mkdirParents(self.dir);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{
            .sub_path = try std.fs.path.join(arena, &.{ self.dir, "transcript.jsonl" }),
            .data = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"plant a tree\"}]}\n{\"role\":\"assistant\",\"blo",
        });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{
            .sub_path = try std.fs.path.join(arena, &.{ self.dir, "meta.json" }),
            .data = "{\"format_version\":1,\"writer_product\":\"metacodes\",\"model\":\"test-model\",\"last_modified_ns\":10,\"message_count\":1,\"title_guess\":\"plant a tree\",\"compact_boundary\":0,\"compact_summary\":null}\n",
        });
        const left_ms = std.Io.Timestamp.now(std.testing.io, .real).toMilliseconds();
        try file_lock.for_tests.leaveLock(try std.fs.path.join(arena, &.{ self.dir, "transcript.jsonl" }), left_ms, .pid_and_time);
        self.fake = .{ .wall_ms = left_ms + 100 };
        file_lock.for_tests.clock = self.fake.interface();
    }

    fn deinit(self: *Killed) void {
        file_lock.for_tests.clock = null;
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn expectWaited(self: *const Killed) !void {
        errdefer std.debug.print("waited {d} ms\n", .{self.fake.waited_ms});
        try std.testing.expect(self.fake.waited_ms > 9_900 and self.fake.waited_ms <= 10_100);
    }
};

fn noHelpFn() void {}

test "L2 a session whose process was killed in the middle of a save 0.1 s before resumes the first time in an App" {
    var killed: Killed = undefined;
    try killed.init();
    defer killed.deinit();
    const arena = killed.arena_state.allocator();
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "--base-url", "http://127.0.0.1:9/v1/messages", "--model", "test-model", "--no-lsp" }, arena, noHelpFn);
    config.state_root = killed.sessions_root;
    config.sessions_root = killed.sessions_root;
    config.session_id = killed.id.asSlice();
    config.resume_session = .{ .query = killed.id.asSlice() };
    const app = try runner.app_module.App.init(arena, std.testing.io, config, "test-key");
    defer app.deinit();
    const resumed = try app.resumePersistedConversation();
    try killed.expectWaited();
    try std.testing.expectEqual(@as(usize, 1), resumed.messages);
}

test "L2 a session whose process was killed in the middle of a save 0.1 s before opens the first time in a SessionHost, saved there or not" {
    for ([_]bool{ true, false }) |saved| {
        errdefer std.debug.print("transcripts: {}\n", .{saved});
        var killed: Killed = undefined;
        try killed.init();
        defer killed.deinit();
        const arena = killed.arena_state.allocator();
        const runtime = try core.agent_session.AgentRuntime.create(std.testing.allocator, .{ .builtin_tools = &.{} });
        defer runtime.destroy() catch unreachable;
        var host = SessionHost.init(std.testing.allocator, runtime, .{ .transcripts = saved });
        defer host.deinit();
        const hosted = try host.open(.{
            .config = .{
                .provider_kind = .anthropic,
                .api_key = "test-key",
                .model = "test-model",
                .base_url = "http://127.0.0.1:9",
                .permission_mode = .default,
                .workspace = .{ .root = killed.cwd, .home = try killed.tmp.dir.realPathFileAlloc(std.testing.io, ".", arena), .state_root = killed.sessions_root },
                .allowed_tools = &.{},
            },
            .id = killed.id,
            .mode = .@"resume",
        });
        defer host.release(hosted);
        try killed.expectWaited();
        var snapshot = try hosted.snapshot(std.testing.allocator);
        defer snapshot.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), snapshot.messages);
    }
}
