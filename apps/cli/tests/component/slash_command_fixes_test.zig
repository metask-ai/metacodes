const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const App = @import("metacodes-runner").app_root.App;
const core = @import("test_core");
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;

const testing = std.testing;

const REPLY_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const EnvGuard = struct {
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(name: [*:0]const u8, value: ?[*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try testing.allocator.dupeZ(u8, std.mem.span(raw)) else null;
        if (value) |v| ppaths.setEnv(name, v) else ppaths.unsetEnv(name);
        return .{ .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            testing.allocator.free(previous);
        } else ppaths.unsetEnv(self.name);
    }
};

fn toolCall(a: std.mem.Allocator, name: []const u8, input: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_tool\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n");
    try w.print("data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n", .{name});
    try w.print("data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{f}}}}}\n\n", .{std.json.fmt(input, .{})});
    try w.writeAll("data: {\"type\":\"content_block_stop\",\"index\":0}\n\n");
    try w.writeAll("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n");
    try w.writeAll("data: {\"type\":\"message_stop\"}\n\n");
    return out.toOwnedSlice();
}

fn chdirTo(path: []const u8) !void {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const z = try std.fmt.bufPrintZ(&buf, "{s}", .{path});
    if (pfs.chdir(z.ptr) != 0) return error.ChdirFailed;
}

const File = struct { path: []const u8, data: []const u8 };

const Options = struct {
    permission: [:0]const u8 = "bypassPermissions",
    test_hooks: bool = false,
    editor: ?[*:0]const u8 = null,
    files: []const File = &.{},
};

fn resetKernelProcess() void {
    @import("agentcore-abi").runtime_settings.resetForTest();
    @import("metacodes-base").util.state_root.resetForTest();
    @import("metacodes-base").util.toolchain.resetLayoutForTest();
    @import("metacodes-internal").core.context_caps.configureStateRoot("");
}

fn stopKernel() void {
    cc.kernel_runtime.stop();
    @import("platform").process.stopSharingSpawnLockForTest();
    resetKernelProcess();
}

const Repl = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    repo: []const u8,
    guards: [7]EnvGuard,
    previous_cwd: []u8,
    server: *harness.MockServer,
    io_rt: std.Io.Threaded,
    app: *App,

    fn init(self: *Repl, options: Options, responses: []const []const u8) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try a.dupe(u8, root_buffer[0..try self.tmp.dir.realPath(testing.io, &root_buffer)]);
        const home = try std.fs.path.joinZ(a, &.{ self.root, "home" });
        self.repo = try std.fs.path.join(a, &.{ self.root, "repo" });
        try self.tmp.dir.createDirPath(testing.io, "home");
        try self.tmp.dir.createDirPath(testing.io, "repo/.git");
        for (options.files) |file| {
            if (std.fs.path.dirname(file.path)) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
            try self.tmp.dir.writeFile(testing.io, .{ .sub_path = file.path, .data = file.data });
        }

        self.guards = .{
            try EnvGuard.set("HOME", home.ptr),
            try EnvGuard.set("CODEX_HOME", (try std.fs.path.joinZ(a, &.{ home, ".codex" })).ptr),
            try EnvGuard.set("METACODES_NO_PROBE", "1"),
            try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
            try EnvGuard.set("METACODES_TEST_HOOKS", if (options.test_hooks) "1" else null),
            try EnvGuard.set("VISUAL", null),
            try EnvGuard.set("EDITOR", options.editor),
        };
        errdefer self.restoreEnv();

        self.server = try harness.MockServer.startCassette(responses, 0);
        errdefer self.server.stop();
        const url = try a.dupeZ(u8, try self.server.urlOwned(a));
        const argv = [_][*:0]const u8{ "metacodes", "--base-url", url.ptr, "--model", "test-model", "--permission", options.permission.ptr };
        var config = cli_args.parse(&argv, a);
        try testing.expect(config.parse_error == null);
        config.state_root = try std.fs.path.join(a, &.{ home, ".metacodes" });

        self.previous_cwd = try core.util_fs.getCwd(a);
        try chdirTo(self.repo);
        errdefer chdirTo(self.previous_cwd) catch {};

        self.io_rt = @import("platform").signal.threadedIo(a, .{});
        errdefer self.io_rt.deinit();
        resetKernelProcess();
        try cc.kernel_runtime.start(.{ .state_dir = config.state_root, .release_layout = false, .quiet_stderr = true, .builtin_tools = &cc.host_tools.live });
        errdefer stopKernel();
        self.app = try App.init(a, self.io_rt.io(), config, "test-key");
    }

    fn restoreEnv(self: *Repl) void {
        var i = self.guards.len;
        while (i > 0) {
            i -= 1;
            self.guards[i].restore();
        }
    }

    fn deinit(self: *Repl) void {
        self.app.deinit();
        stopKernel();
        self.io_rt.deinit();
        chdirTo(self.previous_cwd) catch {};
        self.server.stop();
        self.restoreEnv();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn path(self: *Repl, sub_path: []const u8) ![:0]u8 {
        return std.fs.path.joinZ(self.arena.allocator(), &.{ self.root, sub_path });
    }

    fn feed(self: *Repl, text: []const u8) !void {
        const a = self.arena.allocator();
        const input_path = try self.path("repl-input");
        {
            const fd = pfs.open(input_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
            if (fd < 0) return error.InputFile;
            defer _ = pfs.close(fd);
            if (pfs.write(fd, text) != @as(isize, @intCast(text.len))) return error.InputFile;
        }
        const fd = pfs.open(input_path.ptr, .{ .ACCMODE = .RDONLY }, 0);
        if (fd < 0) return error.InputFile;
        defer _ = pfs.close(fd);
        try cc.repl_loop.run(self.app.terminalSession(), a, .{ .input_fd = fd });
    }

    fn request(self: *Repl, index: usize) ![]const u8 {
        const captured = self.server.requestAt(index) orelse return error.NoRequestCaptured;
        return captured.body();
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("expected to find\n  {s}\nin\n  {s}\n", .{ needle, haystack });
        return error.TestExpectedSubstring;
    }
}

fn expectAbsent(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("expected NOT to find\n  {s}\nin\n  {s}\n", .{ needle, haystack });
        return error.TestUnexpectedSubstring;
    }
}

test "L2 /btw and /recap send one request without tools: a Bash call in the answer runs nothing and the conversation keeps its two messages (#1073)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = testing.tmpDir(.{});
    defer scratch.cleanup();
    var scratch_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const scratch_root = scratch_buffer[0..try scratch.dir.realPath(testing.io, &scratch_buffer)];
    const marker = try std.fs.path.joinZ(a, &.{ scratch_root, "BTW_MARKER" });
    defer a.free(marker);
    const command = try std.fmt.allocPrint(a, "touch '{s}'", .{marker});
    defer a.free(command);
    const input = try std.fmt.allocPrint(a, "{{\"command\":{f},\"description\":\"side effect\"}}", .{std.json.fmt(command, .{})});
    defer a.free(input);
    const bash = try toolCall(a, "Bash", input);
    defer a.free(bash);

    var fx: Repl = undefined;
    try fx.init(.{}, &.{ REPLY_SSE, bash, bash });
    defer fx.deinit();
    try fx.feed("hello\n/btw please run a command\n/recap\n");

    try testing.expectEqual(@as(usize, 3), fx.server.requestCount());
    try expectContains(try fx.request(0), "\"tools\":[");
    for ([_]usize{ 1, 2 }) |index| {
        const body = try fx.request(index);
        try expectAbsent(body, "\"tools\":");
        try expectAbsent(body, "\"tool_choice\":");
        try expectContains(body, "No tools are available in this request");
    }
    try testing.expect(!pfs.exists(marker.ptr));
    try expectAbsent(try fx.request(2), "please run a command");
}

test "L2 without METACODES_TEST_HOOKS the test commands are unknown: nothing reaches the conversation, the task list or the model (#1073)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Repl = undefined;
    try fx.init(.{}, &.{REPLY_SSE});
    defer fx.deinit();
    try fx.feed("/md-test\n/task-test:x\n/task-test-done:y\n");

    try testing.expectEqual(@as(usize, 0), fx.app.conversation.len());
    try testing.expectEqual(@as(usize, 0), fx.app.tasks.tasks.items.len);
    try testing.expectEqual(@as(usize, 0), fx.server.requestCount());
}

test "L2 with METACODES_TEST_HOOKS set the test commands still drive the session (#1073)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Repl = undefined;
    try fx.init(.{ .test_hooks = true }, &.{REPLY_SSE});
    defer fx.deinit();
    try fx.feed("/md-test\n/task-test:x\n");

    try testing.expectEqual(@as(usize, 0), fx.app.conversation.len());
    try testing.expectEqual(@as(usize, 0), fx.app.tasks.tasks.items.len);
    try testing.expectEqual(@as(usize, 0), fx.server.requestCount());
}

test "L2 a Skill turned off in skillOverrides is not offered to the model" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Repl = undefined;
    try fx.init(.{ .files = &.{
        .{ .path = "home/.claude/skills/md-test/SKILL.md", .data = "---\nname: md-test\ndescription: A Skill the user turned off\n---\nOff steps.\n" },
        .{ .path = "home/.claude/skills/kept-skill/SKILL.md", .data = "---\nname: kept-skill\ndescription: A Skill left on\n---\nKept steps.\n" },
        .{ .path = "home/.claude/settings.json", .data = "{\"skillOverrides\":{\"md-test\":\"off\"}}\n" },
    } }, &.{REPLY_SSE});
    defer fx.deinit();
    try fx.feed("hello\n");
    const body = try fx.request(0);
    try expectContains(body, "kept-skill");
    try expectAbsent(body, "md-test");
}

test "L2 a user Skill named like a test command runs when the test hooks are off (#1073)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Repl = undefined;
    try fx.init(.{ .files = &.{.{
        .path = "home/.claude/skills/md-test/SKILL.md",
        .data = "---\nname: md-test\ndescription: A Skill named like a test command\n---\nRun the md-test skill steps.\n",
    }} }, &.{REPLY_SSE});
    defer fx.deinit();
    try fx.feed("/md-test\n");

    try testing.expectEqual(@as(usize, 1), fx.server.requestCount());
    try expectContains(try fx.request(0), "Run the md-test skill steps.");
}

const Piped = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8,
    work: []const u8,
    cli: []const u8,
    server: *harness.MockServer,

    fn init(self: *Piped) !void {
        const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
        self.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer self.arena_state.deinit();
        const a = self.arena_state.allocator();
        const system_managed: ?[]const u8 = switch (builtin.os.tag) {
            .macos => "/Library/Application Support/ClaudeCode/managed-settings.json",
            .linux => "/etc/claude-code/managed-settings.json",
            else => null,
        };
        if (system_managed) |managed| {
            const managed_z = try a.dupeZ(u8, managed);
            if (pfs.exists(managed_z.ptr)) {
                std.debug.print("skipped: {s} exists on this machine; the real-binary tests read the system managed layer and cannot be isolated from it\n", .{managed});
                return error.SkipZigTest;
            }
        }
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try a.dupe(u8, root_buffer[0..try self.tmp.dir.realPath(testing.io, &root_buffer)]);
        for ([_][]const u8{ "home", "state", "work/.git" }) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        self.work = try std.fs.path.join(a, &.{ self.root, "work" });
        self.cli = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, std.mem.span(raw_cli), a);
        self.server = try harness.MockServer.startCassette(&.{REPLY_SSE}, 0);
    }

    fn deinit(self: *Piped) void {
        self.server.stop();
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn run(self: *Piped, input: []const u8) ![]const u8 {
        return self.runWith(input, true);
    }

    fn runAtStartup(self: *Piped, input: []const u8) ![]const u8 {
        return self.runWith(input, false);
    }

    fn runWith(self: *Piped, input: []const u8, pin_default: bool) ![]const u8 {
        const a = self.arena_state.allocator();
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "input", .data = input });
        const args = [_][]const u8{
            "/bin/sh",
            "-c",
            "exec \"$@\" < \"$0\"",
            try std.fs.path.join(a, &.{ self.root, "input" }),
            "/usr/bin/env",
            "-i",
            try std.fmt.allocPrint(a, "HOME={s}/home", .{self.root}),
            "PATH=/usr/bin:/bin",
            "METACODES_KG_AUTOSTART=0",
            "METACODES_JEV_URL=off",
            "METACODES_NO_PROBE=1",
            "METASK_API_KEY=sk-placeholder-never-sent",
            try std.fmt.allocPrint(a, "METACODES_BASE_URL={s}", .{try self.server.urlOwned(a)}),
            self.cli,
            "--state-dir",
            try std.fs.path.join(a, &.{ self.root, "state" }),
        };
        var argv: std.ArrayList(?[*:0]const u8) = .empty;
        for (args) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        if (pin_default) for ([_][]const u8{ "--permission", "default" }) |arg| try argv.append(a, (try a.dupeZ(u8, arg)).ptr);
        try argv.append(a, null);
        const out = try core.tools_common.spawnCaptureWithStderrTimed(argv.items, a, null, 60_000, null, core.tools_common.MAX_SPAWN_CAPTURE_BYTES, self.work);
        errdefer std.debug.print("exit {d}; stderr:\n{s}\n", .{ out.exit_code, out.stderr });
        try testing.expectEqual(@as(i32, 0), out.exit_code);
        return out.stderr;
    }
};

fn writeUserSettings(piped: *Piped, body: []const u8) !void {
    try piped.tmp.dir.createDirPath(testing.io, "home/.claude");
    try piped.tmp.dir.writeFile(testing.io, .{ .sub_path = "home/.claude/settings.json", .data = body });
}

test "L2 with no --permission the real CLI starts in bypassPermissions" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var piped: Piped = undefined;
    try piped.init();
    defer piped.deinit();
    const stderr = try piped.runAtStartup("/mode\n");
    errdefer std.debug.print("stderr:\n{s}\n", .{stderr});
    try expectContains(stderr, "permission mode: bypassPermissions\n");
}

test "L2 a user settings defaultMode is where the real CLI starts, with no --permission" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var piped: Piped = undefined;
    try piped.init();
    defer piped.deinit();
    try writeUserSettings(&piped, "{\"permissions\":{\"defaultMode\":\"acceptEdits\"}}");
    const stderr = try piped.runAtStartup("/mode\n");
    errdefer std.debug.print("stderr:\n{s}\n", .{stderr});
    try expectContains(stderr, "permission mode: acceptEdits\n");
}

test "L2 an unparsable user settings file starts in default, names the file, and refuses bypassPermissions" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var piped: Piped = undefined;
    try piped.init();
    defer piped.deinit();
    try writeUserSettings(&piped, "{\"permissions\":{\"defaultMode\":\"bypassPermissions\",");
    const stderr = try piped.runAtStartup("/mode\n/mode bypassPermissions\n/mode\n");
    errdefer std.debug.print("stderr:\n{s}\n", .{stderr});
    try expectContains(stderr, "permission mode: default\n");
    try expectContains(stderr, "bypassPermissions is disabled by settings");
    try expectContains(stderr, "settings.json");
    try expectAbsent(stderr, "permission mode → bypassPermissions");
    try expectAbsent(stderr, "\"defaultMode\":\"bypassPermissions\"");
}

test "L2 /btw without a question prints its usage, not an unknown command (#1073)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var piped: Piped = undefined;
    try piped.init();
    defer piped.deinit();
    const stderr = try piped.run("/btw\n/btw   \n");
    errdefer std.debug.print("stderr:\n{s}\n", .{stderr});

    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, stderr, "usage: /btw <question>"));
    try expectAbsent(stderr, "Unknown command");
    try testing.expectEqual(@as(usize, 0), piped.server.requestCount());
}

test "L2 a built-in given an argument it does not take says so and suggests nothing (#1073)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var piped: Piped = undefined;
    try piped.init();
    defer piped.deinit();
    const stderr = try piped.run("/status now\n/cost please\n/tools all\n");
    errdefer std.debug.print("stderr:\n{s}\n", .{stderr});

    try expectContains(stderr, "/status takes no arguments");
    try expectContains(stderr, "/cost takes no arguments");
    try expectContains(stderr, "/tools takes no arguments");
    try expectAbsent(stderr, "Unknown command");
    try expectAbsent(stderr, "Did you mean");
    try testing.expectEqual(@as(usize, 0), piped.server.requestCount());
}

test "L2 /themes, /configx, /resumex and /add-directory are unknown commands, not prefixes of /theme, /config, /resume and /add-dir (#1073)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var piped: Piped = undefined;
    try piped.init();
    defer piped.deinit();
    const stderr = try piped.run("/themes\n/configx\n/resumex\n/add-directory\n");
    errdefer std.debug.print("stderr:\n{s}\n", .{stderr});

    try expectContains(stderr, "Unknown command: /themes. Did you mean /theme?");
    try expectContains(stderr, "Unknown command: /configx");
    try expectContains(stderr, "Unknown command: /resumex. Did you mean /resume?");
    try expectContains(stderr, "Unknown command: /add-directory");
    try expectAbsent(stderr, "Unknown theme");
    try expectAbsent(stderr, "Usage: /config");
    try expectAbsent(stderr, "No session matching");
    try expectAbsent(stderr, "Added working directory");
    try testing.expectEqual(@as(usize, 0), piped.server.requestCount());
}

test "L2 /add-directory adds no working directory, even when one named like its tail exists (#1073)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Repl = undefined;
    try fx.init(.{ .files = &.{.{ .path = "repo/ectory/.keep", .data = "" }} }, &.{REPLY_SSE});
    defer fx.deinit();
    try fx.feed("/add-directory\n");

    try testing.expect(fx.app.config.add_dirs == null);
    try testing.expectEqual(@as(usize, 0), fx.server.requestCount());
}

test "L2 /add-dir resolves a relative directory against the working directory and refuses a missing one (#1073)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fx: Repl = undefined;
    try fx.init(.{ .files = &.{.{ .path = "repo/sub/.keep", .data = "" }} }, &.{REPLY_SSE});
    defer fx.deinit();
    try fx.feed("/add-dir sub\n/add-dir missing\n");

    const sub = try std.fs.path.join(testing.allocator, &.{ fx.repo, "sub" });
    defer testing.allocator.free(sub);
    try testing.expectEqualStrings(sub, fx.app.config.add_dirs.?);
}

test "L2 /memory edit without $VISUAL or $EDITOR creates no file; with an editor it still creates the file it opens (#1073)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    {
        var fx: Repl = undefined;
        try fx.init(.{}, &.{REPLY_SSE});
        defer fx.deinit();
        try fx.feed("/memory edit project\n/memory edit local\n/memory edit user\n");

        for ([_][]const u8{ "repo/CLAUDE.md", "repo/CLAUDE.local.md", "home/.claude/CLAUDE.md" }) |sub_path| {
            const path = try fx.path(sub_path);
            errdefer std.debug.print("created without an editor: {s}\n", .{path});
            try testing.expect(!pfs.exists(path.ptr));
        }
    }
    {
        var fx: Repl = undefined;
        try fx.init(.{ .editor = "true" }, &.{REPLY_SSE});
        defer fx.deinit();
        try fx.feed("/memory edit project\n");

        try testing.expect(pfs.exists((try fx.path("repo/CLAUDE.md")).ptr));
    }
}

test "L2 a bare /mode in the TUI leaves the permission mode as it is (#1073)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Case = struct { permission: [:0]const u8, mode: core.types_mod.PermissionMode };
    for ([_]Case{
        .{ .permission = "bypassPermissions", .mode = .bypass_permissions },
        .{ .permission = "default", .mode = .default },
        .{ .permission = "acceptEdits", .mode = .accept_edits },
    }) |case| {
        var fx: Repl = undefined;
        try fx.init(.{ .permission = case.permission }, &.{REPLY_SSE});
        defer fx.deinit();
        try fx.feed("/mode\n/mode\n/mode\n");

        try testing.expectEqual(case.mode, fx.app.permMode());
        try testing.expectEqual(@as(usize, 0), fx.server.requestCount());
    }
}

test "L2 /mode in the TUI answers with the official mode names, worded apart for a query and a change (#1073)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var piped: Piped = undefined;
    try piped.init();
    defer piped.deinit();
    const stderr = try piped.run("/mode\n/mode accept-edits\n/mode\n/mode dont_ask\n/mode bypass\n/mode plan\n/mode\n");
    errdefer std.debug.print("stderr:\n{s}\n", .{stderr});

    try expectContains(stderr, "permission mode: default\n");
    try expectContains(stderr, "permission mode → acceptEdits\n");
    try expectContains(stderr, "permission mode: acceptEdits\n");
    try expectContains(stderr, "permission mode → dontAsk\n");
    try expectContains(stderr, "permission mode → bypassPermissions\n");
    try expectContains(stderr, "unknown mode (try: default, acceptEdits, auto, dontAsk, bypassPermissions)\n");
    try expectContains(stderr, "permission mode: bypassPermissions\n");
    for ([_][]const u8{ "accept_edits", "dont_ask", "bypass_permissions", "try: default, accept-edits" }) |old_spelling| {
        try expectAbsent(stderr, old_spelling);
    }
    try testing.expectEqual(@as(usize, 0), piped.server.requestCount());
}
