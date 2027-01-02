const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const cc = @import("test_core");
const runner = @import("test_runner");
const pfs = @import("platform").fs;
const paths = @import("platform").paths;

const Decision = cc.permission.PermissionResult;
const Mode = cc.types_mod.PermissionMode;

const SECRET = "SECRET123";
const NOTE = "Output hidden: this command read a stored password.";

const FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_end\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const FAKE_SECURITY = "#!/bin/sh\nprintf 'SECRET123\\n'\n";
const FAKE_SECRET_TOOL = "#!/bin/sh\nprintf 'SECRET123\\n'\n";
const FAKE_GH = "#!/bin/sh\ntoken=$(cat)\nif [ \"$token\" = \"SECRET123\" ]; then printf ok > \"$HOME/gh-ok\"; exit 0; fi\nexit 1\n";

fn bashArgs(buf: []u8, command: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{f}", .{std.json.fmt(.{ .command = command }, .{})});
}

fn decide(permission: *const cc.permission.PermissionContext, command: []const u8) !Decision {
    var buf: [1024]u8 = undefined;
    return cc.permission.checkPermission(permission, "Bash", try bashArgs(&buf, command));
}

const FakeEnv = struct {
    tmp: std.testing.TmpDir,
    old_path: ?[:0]u8,
    old_home: ?[:0]u8,
    home: []u8,
    jobs_root: []u8,

    fn init(a: std.mem.Allocator) !FakeEnv {
        var self: FakeEnv = .{ .tmp = std.testing.tmpDir(.{}), .old_path = null, .old_home = null, .home = &.{}, .jobs_root = &.{} };
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDirPath(std.testing.io, "bin");
        try self.tmp.dir.createDirPath(std.testing.io, "home");
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bin/security", .data = FAKE_SECURITY });
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bin/secret-tool", .data = FAKE_SECRET_TOOL });
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bin/gh", .data = FAKE_GH });
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try self.tmp.dir.realPath(std.testing.io, &root_buf)];
        self.jobs_root = try a.dupe(u8, root);
        self.home = try std.fmt.allocPrint(a, "{s}/home", .{root});
        for ([_][]const u8{ "security", "secret-tool", "gh" }) |name| {
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = try std.fmt.bufPrintZ(&path_buf, "{s}/bin/{s}", .{ root, name });
            if (pfs.chmod(path.ptr, 0o755) != 0) return error.ChmodFailed;
        }
        self.old_path = try paths.envOwnedZ(a, "PATH");
        self.old_home = try paths.envOwnedZ(a, "HOME");
        const bin = try std.fmt.allocPrint(a, "{s}/bin", .{root});
        defer a.free(bin);
        const new_path = try std.fmt.allocPrint(a, "{s}:/usr/bin:/bin", .{bin});
        defer a.free(new_path);
        try paths.setEnvUtf8("PATH", new_path);
        try paths.setEnvUtf8("HOME", self.home);
        return self;
    }

    fn deinit(self: *FakeEnv, a: std.mem.Allocator) void {
        paths.setEnvUtf8("PATH", if (self.old_path) |p| @as([]const u8, p) else null) catch {};
        paths.setEnvUtf8("HOME", if (self.old_home) |h| @as([]const u8, h) else null) catch {};
        if (self.old_path) |p| a.free(p);
        if (self.old_home) |h| a.free(h);
        a.free(self.home);
        a.free(self.jobs_root);
        self.tmp.cleanup();
    }

    fn homeContains(self: *FakeEnv, a: std.mem.Allocator, needle: []const u8) !bool {
        var dir = try std.Io.Dir.cwd().openDir(std.testing.io, self.home, .{ .iterate = true });
        defer dir.close(std.testing.io);
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(std.testing.io)) |entry| {
            if (entry.kind != .file) continue;
            const bytes = try dir.readFileAlloc(std.testing.io, entry.path, a, .limited(1 << 20));
            defer a.free(bytes);
            if (std.mem.indexOf(u8, bytes, needle) != null) return true;
        }
        return false;
    }
};

fn toolUseMessage(a: std.mem.Allocator, command: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_bash\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n");
    try w.writeAll("data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_0\",\"name\":\"Bash\",\"input\":{}}}\n\n");
    const args = try bashArgsOwned(a, command);
    defer a.free(args);
    try w.print("data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{f}}}}}\n\n", .{std.json.fmt(args, .{})});
    try w.writeAll("data: {\"type\":\"content_block_stop\",\"index\":0}\n\n");
    try w.writeAll("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n");
    try w.writeAll("data: {\"type\":\"message_stop\"}\n\n");
    return out.toOwnedSlice();
}

fn bashArgsOwned(a: std.mem.Allocator, command: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{{\"command\":{f}}}", .{std.json.fmt(command, .{})});
}

const Captured = struct {
    result: []u8,
    second_request: []u8,
    completed: bool,

    fn deinit(self: *Captured, a: std.mem.Allocator) void {
        a.free(self.result);
        a.free(self.second_request);
    }
};

const Approver = struct {
    calls: usize = 0,
    choice: cc.ui_request.PermissionChoice,

    fn request(
        raw: *anyopaque,
        _: cc.ui_request.SessionId,
        _: std.mem.Allocator,
        req: *const cc.ui_request.UiRequest,
        out: *cc.ui_request.UiResponse,
    ) anyerror!cc.ui_request.RequestOutcome {
        const self: *Approver = @ptrCast(@alignCast(raw));
        if (req.* != .permission) return .unavailable;
        self.calls += 1;
        out.* = .{ .permission = self.choice };
        return .answered;
    }
};

fn runBash(a: std.mem.Allocator, command: []const u8, mode: Mode) !Captured {
    return runBashWith(a, command, mode, null);
}

fn runBashWith(a: std.mem.Allocator, command: []const u8, mode: Mode, approver: ?*Approver) !Captured {
    const first = try toolUseMessage(a, command);
    defer a.free(first);
    const responses = [_][]const u8{ first, FINAL_SSE };
    var server = try harness.MockServer.startCassette(&responses, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "test-key", "claude-sonnet-4-20250514", url);
    defer client.deinit();
    var conversation = cc.conversation.Conversation.init(a);
    defer conversation.deinit();
    try conversation.appendText(.user, "run the command");
    var jobs = try cc.job_registry.JobRegistry.init(a);
    defer jobs.deinit();
    var options: cc.agent_loop.Options = .{ .emit_tool_cards = true };
    options.jobs = &jobs;
    var permission = cc.permission.createContext(mode, a);
    if (approver) |answer| permission.ui_requester = .{ .ctx = answer, .requestFn = Approver.request };

    var results = ToolResults{ .allocator = a };
    defer results.deinit();
    const backend = results.backend();
    const outcome = try cc.agent_loop.run(&conversation, client.provider(), &.{}, &permission, options, &backend, a);
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, outcome.stop_reason);

    const result = try a.dupe(u8, try results.get(0));
    errdefer a.free(result);
    const captured = if (server.requestCount() >= 2) server.requestAt(1).? else null;
    const second: []const u8 = if (captured) |request| request.body() else "";
    return .{ .result = result, .second_request = try a.dupe(u8, second), .completed = true };
}

const ToolResults = struct {
    allocator: std.mem.Allocator,
    ids: std.ArrayList([]u8) = .empty,
    contents: std.ArrayList([]u8) = .empty,

    fn deinit(self: *ToolResults) void {
        for (self.ids.items) |id| self.allocator.free(id);
        for (self.contents.items) |content| self.allocator.free(content);
        self.ids.deinit(self.allocator);
        self.contents.deinit(self.allocator);
    }

    fn backend(self: *ToolResults) cc.ui_backend.UiBackend {
        return .{ .ctx = @ptrCast(self), .emit = emit, .poll = poll, .supports_async_wait_notice = false };
    }

    fn emit(raw: *anyopaque, _: cc.session_id.SessionId, event: cc.ui_event.CoreEvent) void {
        const self: *ToolResults = @ptrCast(@alignCast(raw));
        switch (event) {
            .tool_result => |result| {
                const id = self.allocator.dupe(u8, result.id) catch return;
                const content = self.allocator.dupe(u8, result.content) catch {
                    self.allocator.free(id);
                    return;
                };
                self.ids.append(self.allocator, id) catch {
                    self.allocator.free(id);
                    self.allocator.free(content);
                    return;
                };
                self.contents.append(self.allocator, content) catch {
                    self.allocator.free(self.ids.pop().?);
                    self.allocator.free(content);
                };
            },
            else => {},
        }
    }

    fn poll(_: *anyopaque, _: cc.session_id.SessionId) ?cc.ui_event.UiEvent {
        return null;
    }

    fn get(self: *const ToolResults, index: usize) ![]const u8 {
        if (index >= self.contents.items.len) return error.MissingToolResult;
        return self.contents.items[index];
    }
};

fn expectNote(result: []const u8, exit_code: u8) !void {
    var buf: [256]u8 = undefined;
    const want = try std.fmt.bufPrint(&buf, "{s} Exit code {d}. ", .{ NOTE, exit_code });
    try std.testing.expect(std.mem.startsWith(u8, result, want));
    try std.testing.expect(std.mem.indexOf(u8, result, SECRET) == null);
}

test "L2 credential read: an attribute lookup of a password item runs in full access with its output hidden" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    var got = try runBash(a, "security find-generic-password -s example", .bypass_permissions);
    defer got.deinit(a);
    try expectNote(got.result, 0);
    try std.testing.expect(std.mem.indexOf(u8, got.result, SECRET) == null);
    try std.testing.expect(std.mem.indexOf(u8, got.second_request, SECRET) == null);
}

test "L2 credential read: a password passed to gh in the same command runs in full access, and nothing keeps it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    var got = try runBash(a, "security find-generic-password -s X -w | gh auth login --with-token", .bypass_permissions);
    defer got.deinit(a);
    try expectNote(got.result, 0);
    try std.testing.expect(std.mem.indexOf(u8, got.second_request, SECRET) == null);
    try std.testing.expect(std.mem.indexOf(u8, got.second_request, NOTE) != null);
    try std.testing.expect(!try env.homeContains(a, SECRET));
    const marker_path = try std.fmt.allocPrint(a, "{s}/gh-ok", .{env.home});
    defer a.free(marker_path);
    const marker = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, marker_path, a, .limited(16));
    defer a.free(marker);
    try std.testing.expectEqualStrings("ok", marker);
}

test "L2 credential read: an obfuscated subcommand and secret-tool lookup are hidden too" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    var obfuscated = try runBash(a, "security $'\\x66ind-generic-password' -s X", .bypass_permissions);
    defer obfuscated.deinit(a);
    try expectNote(obfuscated.result, 0);
    var lookup = try runBash(a, "secret-tool lookup service suno", .bypass_permissions);
    defer lookup.deinit(a);
    try expectNote(lookup.result, 0);
}

test "L2 credential read: the classes ask by mode, and the credential-to-file class asks in every mode" {
    const attributes = "security find-generic-password -s example";
    const reads = "security find-generic-password -s example -w";
    const writes = "security find-generic-password -s example -w > pw.txt";
    const exports = "security export -k login.keychain -o x.p12";
    const piped = "security find-generic-password -s example -w | tee f";
    const modes = [_]Mode{ .default, .accept_edits, .auto, .bypass_permissions, .dont_ask };
    for (modes) |mode| {
        const permission = cc.permission.createContext(mode, std.testing.allocator);
        for ([_][]const u8{ writes, exports, piped }) |command| {
            errdefer std.debug.print("mode={s} command={s}\n", .{ @tagName(mode), command });
            try std.testing.expectEqual(Decision.ask, try decide(&permission, command));
        }
    }
    const auto = cc.permission.createContext(.auto, std.testing.allocator);
    try std.testing.expectEqual(Decision.ask, try decide(&auto, attributes));
    try std.testing.expectEqual(Decision.ask, try decide(&auto, reads));
    const full = cc.permission.createContext(.bypass_permissions, std.testing.allocator);
    try std.testing.expectEqual(Decision.allow, try decide(&full, attributes));
    try std.testing.expectEqual(Decision.allow, try decide(&full, reads));
    const default_mode = cc.permission.createContext(.default, std.testing.allocator);
    try std.testing.expectEqual(Decision.ask, try decide(&default_mode, reads));
}

test "L2 credential read in the background: BashOutput says so and the spool holds no output" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    var jobs = try cc.job_registry.JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = cc.tool_context.ToolContext.simple(a);
    ctx.jobs = &jobs;

    const started = try cc.tools_bash.execute(&ctx, "{\"command\":\"security find-generic-password -s example -w\",\"run_in_background\":true}");
    defer a.free(started);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, started, .{});
    defer parsed.deinit();
    const job_id = parsed.value.object.get("job_id").?.string;

    var waited: usize = 0;
    while (waited < 500) : (waited += 1) {
        const job = jobs.get(job_id) orelse return error.JobNotFound;
        if (job.status != .running) break;
        cc.util_time.sleepMs(10);
    }
    const entry = jobs.get(job_id).?;
    const spool = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, entry.stdout_path, a, .limited(1 << 16));
    defer a.free(spool);
    try std.testing.expect(std.mem.indexOf(u8, spool, SECRET) == null);

    const args = try std.fmt.allocPrint(a, "{{\"job_id\":\"{s}\"}}", .{job_id});
    defer a.free(args);
    const output = try cc.tools_bash_output.execute(&ctx, args);
    defer a.free(output);
    try std.testing.expect(std.mem.startsWith(u8, output, NOTE));
    try std.testing.expect(std.mem.indexOf(u8, output, SECRET) == null);
}

test "L2 credential read: a synchronous Bash call keeps its output from a direct caller too" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    var jobs = try cc.job_registry.JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = cc.tool_context.ToolContext.simple(a);
    ctx.jobs = &jobs;
    const result = try cc.tools_bash.execute(&ctx, "{\"command\":\"security find-generic-password -s example -w\"}");
    defer a.free(result);
    try expectNote(result, 0);
}

test "L2 credential read: a Monitor that reads a password is marked hidden and writes no event lines" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    var jobs = try cc.job_registry.JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = cc.tool_context.ToolContext.simple(a);
    ctx.jobs = &jobs;
    const started = try cc.tools_monitor.execute(&ctx, "{\"command\":\"security find-generic-password -s example -w\",\"description\":\"watch\"}");
    defer a.free(started);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, started, .{});
    defer parsed.deinit();
    const job_id = parsed.value.object.get("job_id").?.string;
    const entry = jobs.get(job_id) orelse return error.JobNotFound;
    try std.testing.expect(entry.output_hidden);
}

test "L2 credential read on Windows: a PowerShell credential cmdlet's output is hidden" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var jobs = try cc.job_registry.JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = cc.tool_context.ToolContext.simple(a);
    ctx.jobs = &jobs;
    const result = try cc.tools_bash.execute(&ctx, "{\"command\":\"Get-StoredCredential -Target example -AsPlainText\"}");
    defer a.free(result);
    try std.testing.expect(std.mem.startsWith(u8, result, NOTE));
}

const ENV_SCRIPT = "export BUILD_MARK=built-ok\n";
const BUILD_MARK = "built-ok";

fn writeEnvScript(env: *FakeEnv) !void {
    try env.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/env.sh", .data = ENV_SCRIPT });
}

fn waitForJob(jobs: *cc.job_registry.JobRegistry, job_id: []const u8) !void {
    var waited: usize = 0;
    while (waited < 500) : (waited += 1) {
        jobs.reapExited();
        const job = jobs.get(job_id) orelse return error.JobNotFound;
        if (job.status != .running) return;
        cc.util_time.sleepMs(10);
    }
    return error.JobStillRunning;
}

test "L2 credential read, dynamic evaluator: a sourced environment script with a dynamic path runs in full access and auto, and its output and build log reach the model" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    try writeEnvScript(&env);
    const commands = [_][]const u8{
        ". \"$HOME/env.sh\" && echo \"$BUILD_MARK\" > \"$HOME/build.log\" && cat \"$HOME/build.log\"",
        ". \"$HOME/env.sh\" && echo \"$BUILD_MARK\" | tee \"$HOME/tee.log\"",
        "eval \"$(cat \"$HOME/env.sh\")\" && bash -c \"echo $BUILD_MARK\"",
    };
    for ([_]Mode{ .bypass_permissions, .auto }) |mode| {
        for (commands) |command| {
            errdefer std.debug.print("mode={s} command={s}\n", .{ @tagName(mode), command });
            var got = try runBash(a, command, mode);
            defer got.deinit(a);
            try std.testing.expect(std.mem.indexOf(u8, got.result, NOTE) == null);
            try std.testing.expect(std.mem.indexOf(u8, got.result, BUILD_MARK) != null);
            try std.testing.expect(std.mem.indexOf(u8, got.second_request, BUILD_MARK) != null);
        }
    }
    const log_path = try std.fmt.allocPrint(a, "{s}/build.log", .{env.home});
    defer a.free(log_path);
    const log = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, log_path, a, .limited(64));
    defer a.free(log);
    try std.testing.expectEqualStrings(BUILD_MARK ++ "\n", log);
}

test "L2 credential read, dynamic evaluator: a credential command stored in a variable and evaluated is still hidden" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    try writeEnvScript(&env);
    var got = try runBash(a, "X=\"security find-generic-password -s example -w\"; . \"$HOME/env.sh\"; eval \"$X\"", .bypass_permissions);
    defer got.deinit(a);
    try expectNote(got.result, 0);
    try std.testing.expect(std.mem.indexOf(u8, got.second_request, SECRET) == null);
    try std.testing.expect(std.mem.indexOf(u8, got.second_request, NOTE) != null);
}

test "L2 credential read, dynamic evaluator: a sourced environment script in a background Bash call: BashOutput returns its output" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    try writeEnvScript(&env);
    var jobs = try cc.job_registry.JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = cc.tool_context.ToolContext.simple(a);
    ctx.jobs = &jobs;
    const started = try cc.tools_bash.execute(&ctx, "{\"command\":\". \\\"$HOME/env.sh\\\" && echo \\\"$BUILD_MARK\\\"\",\"run_in_background\":true}");
    defer a.free(started);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, started, .{});
    defer parsed.deinit();
    const job_id = parsed.value.object.get("job_id").?.string;
    try waitForJob(&jobs, job_id);
    const args = try std.fmt.allocPrint(a, "{{\"job_id\":\"{s}\"}}", .{job_id});
    defer a.free(args);
    const output = try cc.tools_bash_output.execute(&ctx, args);
    defer a.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, NOTE) == null);
    try std.testing.expect(std.mem.indexOf(u8, output, BUILD_MARK) != null);
}

test "L2 credential read, dynamic evaluator: a Monitor that sources an environment script with a dynamic path is not hidden and writes its lines" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    try writeEnvScript(&env);
    var jobs = try cc.job_registry.JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = cc.tool_context.ToolContext.simple(a);
    ctx.jobs = &jobs;
    const started = try cc.tools_monitor.execute(&ctx, "{\"command\":\". \\\"$HOME/env.sh\\\" && echo \\\"$BUILD_MARK\\\"\",\"description\":\"watch\"}");
    defer a.free(started);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, started, .{});
    defer parsed.deinit();
    const job_id = parsed.value.object.get("job_id").?.string;
    try std.testing.expect(!(jobs.get(job_id) orelse return error.JobNotFound).output_hidden);
    try waitForJob(&jobs, job_id);
    const spool = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, jobs.get(job_id).?.stdout_path, a, .limited(1 << 16));
    defer a.free(spool);
    try std.testing.expect(std.mem.indexOf(u8, spool, BUILD_MARK) != null);
}

const HeadlessCall = struct { id: []const u8, command: []const u8 };

fn headlessToolTurn(a: std.mem.Allocator, calls: []const HeadlessCall) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_tools\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n");
    for (calls, 0..) |call, index| {
        const args = try bashArgsOwned(a, call.command);
        defer a.free(args);
        try w.print("data: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"Bash\",\"input\":{{}}}}}}\n\n", .{ index, call.id });
        try w.print("data: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{f}}}}}\n\n", .{ index, std.json.fmt(args, .{}) });
        try w.print("data: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{index});
    }
    try w.writeAll("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n");
    try w.writeAll("data: {\"type\":\"message_stop\"}\n\n");
    return out.toOwnedSlice();
}

fn headlessToolResult(arena: std.mem.Allocator, body: []const u8, id: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const messages = parsed.object.get("messages") orelse return error.MissingMessages;
    for (messages.array.items) |message| {
        const content = message.object.get("content") orelse continue;
        if (content != .array) continue;
        for (content.array.items) |block| {
            if (block != .object) continue;
            const kind = block.object.get("type") orelse continue;
            if (!std.mem.eql(u8, kind.string, "tool_result")) continue;
            const tool_use_id = block.object.get("tool_use_id") orelse continue;
            if (!std.mem.eql(u8, tool_use_id.string, id)) continue;
            return std.json.Stringify.valueAlloc(arena, block, .{});
        }
    }
    return error.MissingToolResult;
}

fn runHeadless(arena: std.mem.Allocator, env: *FakeEnv, work_path: []const u8, mode: [*:0]const u8, calls: []const HeadlessCall) ![]const u8 {
    const turn = try headlessToolTurn(arena, calls);
    var server = try harness.MockServer.startCassette(&.{ turn, FINAL_SSE }, 0);
    defer server.stop();
    const url = try arena.dupeZ(u8, try server.urlOwned(arena));
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "-p", "build", "--permission", mode, "--base-url", url.ptr, "--model", "test-model" }, arena, noHelp);
    try std.testing.expect(config.parse_error == null);
    config.state_root = try std.fs.path.join(arena, &.{ env.jobs_root, "state" });
    const previous_cwd = try cc.util_fs.getCwd(arena);
    const work_z = try arena.dupeZ(u8, work_path);
    if (pfs.chdir(work_z.ptr) != 0) return error.ChdirFailed;
    defer {
        const back = arena.dupeZ(u8, previous_cwd) catch unreachable;
        _ = pfs.chdir(back.ptr);
    }
    var io_runtime = @import("platform").signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    const app = try runner.app_module.App.init(arena, io_runtime.io(), config, "test-key");
    defer app.deinit();
    _ = try runner.repl_headless.run(app, arena, "build it", null, false, null);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    return arena.dupe(u8, server.requestAt(1).?.body());
}

fn noHelp() void {}

test "L2 credential read, dynamic evaluator: headless -p with a dynamic source or eval with a build log runs in full access, and in dontAsk under an allow rule, while an evaluated keychain command is still refused" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    try writeEnvScript(&env);
    try env.tmp.dir.createDirPath(std.testing.io, "home/.claude");
    try env.tmp.dir.createDirPath(std.testing.io, "state");
    try env.tmp.dir.createDirPath(std.testing.io, "work");
    try env.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/.claude/settings.json", .data = "{\"permissions\":{\"allow\":[\"Bash\"]}}" });
    const work_path = try std.fs.path.join(arena, &.{ env.jobs_root, "work" });
    const overrides = [_]struct { name: []const u8, value: ?[]const u8 }{
        .{ .name = "METACODES_NO_PROBE", .value = "1" },
        .{ .name = "METACODES_KG_AUTOSTART", .value = "0" },
        .{ .name = "CODEX_HOME", .value = null },
    };
    var saved: [overrides.len]?[:0]u8 = undefined;
    for (overrides, 0..) |override, index| {
        saved[index] = try paths.envOwnedZ(a, override.name);
        try paths.setEnvUtf8(override.name, override.value);
    }
    defer for (overrides, 0..) |override, index| {
        paths.setEnvUtf8(override.name, if (saved[index]) |value| @as([]const u8, value) else null) catch {};
        if (saved[index]) |value| a.free(value);
    };

    const full_calls = [_]HeadlessCall{
        .{ .id = "tu_source_log", .command = ". \"$HOME/env.sh\" && echo \"$BUILD_MARK\" > build.log" },
        .{ .id = "tu_eval_tee", .command = "eval \"$(cat \"$HOME/env.sh\")\" && echo \"$BUILD_MARK\" | tee tee.log" },
        .{ .id = "tu_keychain_file", .command = "X=\"security find-generic-password -s example -w\"; eval \"$X\" > pw.txt" },
    };
    const full = try runHeadless(arena, &env, work_path, "bypassPermissions", &full_calls);
    errdefer std.debug.print("full access follow-up:\n{s}\n", .{full});
    for (full_calls[0..2]) |call| {
        const text = try headlessToolResult(arena, full, call.id);
        try std.testing.expect(std.mem.indexOf(u8, text, "\"is_error\":true") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, NOTE) == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, try headlessToolResult(arena, full, "tu_eval_tee"), BUILD_MARK) != null);
    try std.testing.expect(std.mem.indexOf(u8, try headlessToolResult(arena, full, "tu_keychain_file"), "\"is_error\":true") != null);
    var work = try std.Io.Dir.cwd().openDir(std.testing.io, work_path, .{});
    defer work.close(std.testing.io);
    for ([_][]const u8{ "build.log", "tee.log" }) |name| {
        const written = try work.readFileAlloc(std.testing.io, name, arena, .limited(64));
        try std.testing.expectEqualStrings(BUILD_MARK ++ "\n", written);
    }
    try std.testing.expectError(error.FileNotFound, work.access(std.testing.io, "pw.txt", .{}));

    const dont_ask_calls = [_]HeadlessCall{
        .{ .id = "tu_source_echo", .command = ". \"$HOME/env.sh\" && echo \"$BUILD_MARK\"" },
        .{ .id = "tu_keychain_read", .command = "X=\"security find-generic-password -s example -w\"; eval \"$X\"" },
    };
    const dont_ask = try runHeadless(arena, &env, work_path, "dontAsk", &dont_ask_calls);
    errdefer std.debug.print("dontAsk follow-up:\n{s}\n", .{dont_ask});
    const echoed = try headlessToolResult(arena, dont_ask, "tu_source_echo");
    try std.testing.expect(std.mem.indexOf(u8, echoed, "\"is_error\":true") == null);
    try std.testing.expect(std.mem.indexOf(u8, echoed, BUILD_MARK) != null);
    const refused = try headlessToolResult(arena, dont_ask, "tu_keychain_read");
    try std.testing.expect(std.mem.indexOf(u8, refused, "\"is_error\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, dont_ask, SECRET) == null);
}

test "L2 credential-to-file write approved in full access runs once and keeps its output out of the run" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    try env.tmp.dir.createDirPath(std.testing.io, "out");
    const command = try std.fmt.allocPrint(a, "security find-generic-password -s example -w > {s}/out/pw.txt", .{env.jobs_root});
    defer a.free(command);
    var approver = Approver{ .choice = .allow_once };
    var got = try runBashWith(a, command, .bypass_permissions, &approver);
    defer got.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), approver.calls);
    try expectNote(got.result, 0);
    try std.testing.expect(std.mem.indexOf(u8, got.second_request, SECRET) == null);
    try std.testing.expect(std.mem.indexOf(u8, got.second_request, NOTE) != null);
    try std.testing.expect(!try env.homeContains(a, SECRET));
    const written_path = try std.fmt.allocPrint(a, "{s}/out/pw.txt", .{env.jobs_root});
    defer a.free(written_path);
    const written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, written_path, a, .limited(64));
    defer a.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, SECRET) != null);
}

test "L2 credential-to-file write: the file-change sink gets no record for the call and is told the report is incomplete" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    try env.tmp.dir.createDirPath(std.testing.io, "out");
    const Recorder = struct {
        publishes: usize = 0,
        incomplete: usize = 0,

        fn publish(raw: *anyopaque, _: cc.file_change.Draft) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.publishes += 1;
        }

        fn noteIncomplete(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.incomplete += 1;
        }
    };
    var recorder = Recorder{};
    var jobs = try cc.job_registry.JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = cc.tool_context.ToolContext.simple(a);
    ctx.jobs = &jobs;
    ctx.file_change_sink = .{ .ctx = &recorder, .publishFn = Recorder.publish, .incompleteFn = Recorder.noteIncomplete };
    const args = try std.fmt.allocPrint(a, "{{\"command\":\"security find-generic-password -s example -w > {s}/out/pw.txt\"}}", .{env.jobs_root});
    defer a.free(args);
    const result = try cc.tools_bash.execute(&ctx, args);
    defer a.free(result);
    try expectNote(result, 0);
    try std.testing.expectEqual(@as(usize, 0), recorder.publishes);
    try std.testing.expectEqual(@as(usize, 1), recorder.incomplete);
}

test "L2 credential read: a call that outlives its timeout is stopped and returns no output" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    var jobs = try cc.job_registry.JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = cc.tool_context.ToolContext.simple(a);
    ctx.jobs = &jobs;
    try std.testing.expectError(error.Timeout, cc.tools_bash.execute(&ctx, "{\"command\":\"security find-generic-password -s example -w; sleep 5\",\"timeout\":200}"));
}

test "L2 credential read in the background: KillShell stops it and BashOutput says it was stopped without its output" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    var jobs = try cc.job_registry.JobRegistry.init(a);
    defer jobs.deinit();
    var ctx = cc.tool_context.ToolContext.simple(a);
    ctx.jobs = &jobs;
    const started = try cc.tools_bash.execute(&ctx, "{\"command\":\"security find-generic-password -s example -w; sleep 5\",\"run_in_background\":true}");
    defer a.free(started);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, started, .{});
    defer parsed.deinit();
    const job_id = parsed.value.object.get("job_id").?.string;
    const kill_args = try std.fmt.allocPrint(a, "{{\"job_id\":\"{s}\"}}", .{job_id});
    defer a.free(kill_args);
    const killed = try cc.tools_kill_shell.execute(&ctx, kill_args);
    defer a.free(killed);
    const output_args = try std.fmt.allocPrint(a, "{{\"job_id\":\"{s}\"}}", .{job_id});
    defer a.free(output_args);
    const output = try cc.tools_bash_output.execute(&ctx, output_args);
    defer a.free(output);
    try std.testing.expect(std.mem.startsWith(u8, output, NOTE));
    try std.testing.expect(std.mem.indexOf(u8, output, SECRET) == null);
}

const SubagentKind = enum { foreground, background, batch };

const SubagentApprover = struct {
    mutex: std.atomic.Mutex = .unlocked,
    calls: usize = 0,
    credential_reasons: usize = 0,
    tools_seen: usize = 0,

    fn request(
        raw: *anyopaque,
        _: cc.ui_request.SessionId,
        _: std.mem.Allocator,
        req: *const cc.ui_request.UiRequest,
        out: *cc.ui_request.UiResponse,
    ) anyerror!cc.ui_request.RequestOutcome {
        const self: *SubagentApprover = @ptrCast(@alignCast(raw));
        if (req.* != .permission) return .unavailable;
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        self.calls += 1;
        if (std.mem.eql(u8, req.permission.tool, "Bash")) self.tools_seen += 1;
        if (req.permission.reason) |reason| {
            if (std.mem.eql(u8, reason, "credential_to_file")) self.credential_reasons += 1;
        }
        out.* = .{ .permission = .deny_once };
        return .answered;
    }
};

fn twoBashCalls(a: std.mem.Allocator, first: []const u8, second: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_sub\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n");
    for ([_][]const u8{ first, second }, 0..) |command, index| {
        try w.print("data: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_sub_{d}\",\"name\":\"Bash\",\"input\":{{}}}}}}\n\n", .{ index, index });
        const args = try bashArgsOwned(a, command);
        defer a.free(args);
        try w.print("data: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{f}}}}}\n\n", .{ index, std.json.fmt(args, .{}) });
        try w.print("data: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{index});
    }
    try w.writeAll("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n");
    try w.writeAll("data: {\"type\":\"message_stop\"}\n\n");
    return out.toOwnedSlice();
}

const SubagentOutcome = struct {
    approver_calls: usize,
    credential_reasons: usize,
    followup: []u8,
    written: bool,

    fn deinit(self: *SubagentOutcome, a: std.mem.Allocator) void {
        a.free(self.followup);
    }
};

fn waitForRequests(server: *harness.MockServer, count: usize) !void {
    var waited: usize = 0;
    while (server.requestCount() < count) : (waited += 1) {
        if (waited > 1000) return error.SubagentSentTooFewRequests;
        cc.util_time.sleepMs(10);
    }
}

fn waitForBackgroundJobs(a: std.mem.Allocator, registry: *cc.agent_job_registry.AgentJobRegistry) !void {
    var waited: usize = 0;
    while (waited < 1000) : (waited += 1) {
        const jobs = try registry.snapshotJobs(a);
        defer cc.agent_job_registry.AgentJobRegistry.freeSnapshots(a, jobs);
        var running = false;
        for (jobs) |job| running = running or job.status == .running;
        if (!running) return;
        cc.util_time.sleepMs(10);
    }
    return error.BackgroundJobStillRunning;
}

fn runSubagentCredentialCalls(a: std.mem.Allocator, env: *FakeEnv, kind: SubagentKind, ask_host_off_run_thread: bool) !SubagentOutcome {
    try env.tmp.dir.createDirPath(std.testing.io, "out");
    const target = try std.fmt.allocPrint(a, "{s}/out/pw.txt", .{env.jobs_root});
    defer a.free(target);
    const write_command = try std.fmt.allocPrint(a, "security find-generic-password -s example -w > {s}", .{target});
    defer a.free(write_command);
    const calls = try twoBashCalls(a, "security find-generic-password -s example -w", write_command);
    defer a.free(calls);
    const bodies = [_][]const u8{ calls, FINAL_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "k", "claude-sonnet-4-20250514", url);
    defer client.deinit();
    var agents = cc.agents_set.AgentSet.init(a);
    defer agents.deinit();
    try agents.loadFromStandardPaths("");
    var approver = SubagentApprover{};
    var permission = cc.permission.createContext(.bypass_permissions, a);
    permission.ui_requester = .{ .ctx = &approver, .requestFn = SubagentApprover.request };
    permission.no_interactive_prompt = true;
    var registry = try cc.agent_job_registry.AgentJobRegistry.init(a, "k", url, "claude-sonnet-4-20250514", .anthropic);
    defer registry.deinit();
    registry.ask_host_off_run_thread = ask_host_off_run_thread;
    const bash_definition = [_]cc.json_mod.ToolDefinition{.{ .name = "Bash", .description = "run a command", .input_schema = .{} }};
    const ctx = cc.tool_context.ToolContext{
        .allocator = a,
        .api_client = &client,
        .tool_defs = &bash_definition,
        .permission_ctx = &permission,
        .agents = &agents,
        .agent_jobs = &registry,
        .parent_model = "claude-sonnet-4-20250514",
    };
    const out = switch (kind) {
        .foreground => try cc.agent_tool.execute(&ctx, "{\"subagent_type\":\"general-purpose\",\"prompt\":\"read it\",\"description\":\"d\"}"),
        .background => try cc.agent_tool.execute(&ctx, "{\"subagent_type\":\"general-purpose\",\"prompt\":\"read it\",\"description\":\"d\",\"run_in_background\":true}"),
        .batch => try cc.tools_task_batch.execute(&ctx, "{\"prompt_template\":\"read {name}\",\"items\":[{\"name\":\"it\"}]}"),
    };
    defer a.free(out);
    try waitForRequests(server, 2);
    if (kind == .background) try waitForBackgroundJobs(a, &registry);
    const followup = server.requestAt(1) orelse return error.MissingSubagentRequest;
    var written = true;
    const target_z = try a.dupeZ(u8, target);
    defer a.free(target_z);
    if (!pfs.exists(target_z)) written = false;
    while (!approver.mutex.tryLock()) std.atomic.spinLoopHint();
    defer approver.mutex.unlock();
    return .{
        .approver_calls = approver.calls,
        .credential_reasons = approver.credential_reasons,
        .followup = try a.dupe(u8, followup.body()),
        .written = written,
    };
}

fn expectSubagentGuarded(got: SubagentOutcome, asks_the_host: bool) !void {
    errdefer std.debug.print("sub-agent follow-up request:\n{s}\n", .{got.followup});
    try std.testing.expectEqual(@as(usize, if (asks_the_host) 1 else 0), got.approver_calls);
    try std.testing.expectEqual(@as(usize, if (asks_the_host) 1 else 0), got.credential_reasons);
    try std.testing.expect(!got.written);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, got.followup, NOTE));
    try std.testing.expect(std.mem.indexOf(u8, got.followup, SECRET) == null);
}

test "L2 credential classes in a foreground Task sub-agent: the write asks the host with credential_to_file, the read runs hidden in full access" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    var got = try runSubagentCredentialCalls(a, &env, .foreground, true);
    defer got.deinit(a);
    try expectSubagentGuarded(got, true);
}

test "L2 credential classes in a background Task sub-agent: the write asks the host or, with nobody to ask, is refused; the read runs hidden" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    for ([_]bool{ true, false }) |asks_the_host| {
        errdefer std.debug.print("ask_host_off_run_thread={}\n", .{asks_the_host});
        var got = try runSubagentCredentialCalls(a, &env, .background, asks_the_host);
        defer got.deinit(a);
        try expectSubagentGuarded(got, asks_the_host);
    }
}

test "L2 credential classes in a TaskBatch sub-agent: the write asks the host or, with nobody to ask, is refused; the read runs hidden" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    for ([_]bool{ true, false }) |asks_the_host| {
        errdefer std.debug.print("ask_host_off_run_thread={}\n", .{asks_the_host});
        var got = try runSubagentCredentialCalls(a, &env, .batch, asks_the_host);
        defer got.deinit(a);
        try expectSubagentGuarded(got, asks_the_host);
    }
}

test "L2 credential classes in an in-process teammate: the write asks the lead's host with credential_to_file, the read runs hidden in full access" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    try env.tmp.dir.createDirPath(std.testing.io, "out");
    const target = try std.fmt.allocPrint(a, "{s}/out/pw.txt", .{env.jobs_root});
    defer a.free(target);
    const write_command = try std.fmt.allocPrint(a, "security find-generic-password -s example -w > {s}", .{target});
    defer a.free(write_command);
    const calls = try twoBashCalls(a, "security find-generic-password -s example -w", write_command);
    defer a.free(calls);
    const bodies = [_][]const u8{ calls, FINAL_SSE };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    const team = cc.swarm_team;
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    try cc.util_fs.mkdirParents(team.teamDirPath(env.home, "proj", &dir_buffer));
    var team_file = team.TeamFile{
        .allocator = a,
        .name = try a.dupe(u8, "proj"),
        .lead_agent_id = try a.dupe(u8, "team-lead@proj"),
        .lead_session_id = try a.dupe(u8, cc.session_id.SessionId.single.asSlice()),
        .created_at_ms = 1,
    };
    defer team_file.deinit();
    var config_buffer: [std.fs.max_path_bytes]u8 = undefined;
    try team.save(a, &team_file, team.configPath(env.home, "proj", &config_buffer));

    var approver = SubagentApprover{};
    var permission = cc.permission.createContext(.bypass_permissions, a);
    permission.ui_requester = .{ .ctx = &approver, .requestFn = SubagentApprover.request };
    permission.no_interactive_prompt = true;
    var registry = try cc.swarm_teammate.TeammateRegistry.init(a, "k", url, "claude-sonnet-4-20250514", .anthropic, env.home);
    defer registry.deinit();
    const bash_definition = [_]cc.json_mod.ToolDefinition{.{ .name = "Bash", .description = "run a command", .input_schema = .{} }};
    const entry = try registry.spawnTeammate(.{
        .name = "bob",
        .team = "proj",
        .prompt = "read it",
        .tool_defs = &bash_definition,
        .permission_ctx = permission,
        .agent_type = "general-purpose",
    });
    try waitForRequests(server, 2);
    var waited: usize = 0;
    while (entry.statusSnapshot() != .idle) : (waited += 1) {
        if (waited > 1000) return error.TeammateNeverIdled;
        cc.util_time.sleepMs(10);
    }
    const followup = (server.requestAt(1) orelse return error.MissingTeammateRequest).body();
    errdefer std.debug.print("teammate follow-up request:\n{s}\n", .{followup});
    try std.testing.expectEqual(@as(usize, 1), approver.calls);
    try std.testing.expectEqual(@as(usize, 1), approver.credential_reasons);
    const target_z = try a.dupeZ(u8, target);
    defer a.free(target_z);
    try std.testing.expect(!pfs.exists(target_z));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, followup, NOTE));
    try std.testing.expect(std.mem.indexOf(u8, followup, SECRET) == null);
    entry.lockPublic();
    defer entry.unlockPublic();
    try std.testing.expect(std.mem.indexOf(u8, entry.output_buf.items, SECRET) == null);
}

const SLOW_SECURITY = "#!/bin/sh\nprintf 'SECRET123\\n'\nprintf started > \"$HOME/started\"\nsleep 2\nprintf survived > \"$HOME/survived\"\n";

const WireEvents = struct {
    allocator: std.mem.Allocator,
    mutex: std.atomic.Mutex = .unlocked,
    lines: std.Io.Writer.Allocating,
    tool_results: usize = 0,

    fn init(a: std.mem.Allocator) WireEvents {
        return .{ .allocator = a, .lines = .init(a) };
    }

    fn deinit(self: *WireEvents) void {
        self.lines.deinit();
    }

    fn backend(self: *WireEvents) cc.ui_backend.UiBackend {
        return .{ .ctx = @ptrCast(self), .emit = emit, .poll = poll, .supports_async_wait_notice = false };
    }

    fn emit(raw: *anyopaque, _: cc.session_id.SessionId, event: cc.ui_event.CoreEvent) void {
        const self: *WireEvents = @ptrCast(@alignCast(raw));
        const line = cc.wire.writeEvent(self.allocator, event) catch return;
        defer self.allocator.free(line);
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        if (event == .tool_result) self.tool_results += 1;
        self.lines.writer.writeAll(line) catch {};
        self.lines.writer.writeByte('\n') catch {};
    }

    fn poll(_: *anyopaque, _: cc.session_id.SessionId) ?cc.ui_event.UiEvent {
        return null;
    }
};

const AbortWhenStarted = struct {
    signal: *cc.util_abort.AbortSignal,
    marker: [:0]const u8,
    fired: std.atomic.Value(bool) = .init(false),

    fn watch(self: *AbortWhenStarted) void {
        var waited: usize = 0;
        while (waited < 1000) : (waited += 1) {
            if (pfs.exists(self.marker.ptr)) {
                self.fired.store(true, .release);
                self.signal.abort(.user_ctrl_c);
                return;
            }
            cc.util_time.sleepMs(10);
        }
    }
};

test "L2 credential read cancelled mid-run: the command stops, its job is reaped, and the password reaches no tool result, Host event, transcript, spool or next request" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try FakeEnv.init(a);
    defer env.deinit(a);
    try env.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bin/security", .data = SLOW_SECURITY });
    const started = try std.fmt.allocPrintSentinel(a, "{s}/started", .{env.home}, 0);
    defer a.free(started);
    const survived = try std.fmt.allocPrintSentinel(a, "{s}/survived", .{env.home}, 0);
    defer a.free(survived);

    const first = try toolUseMessage(a, "security find-generic-password -s example -w");
    defer a.free(first);
    const responses = [_][]const u8{ first, FINAL_SSE };
    var server = try harness.MockServer.startCassette(&responses, 0);
    defer server.stop();
    const url = try server.urlOwned(a);
    defer a.free(url);

    var io_runtime = @import("platform").signal.threadedIo(a, .{});
    defer io_runtime.deinit();
    var client = cc.client_mod.Client.initWithBaseUrl(a, io_runtime.io(), "test-key", "claude-sonnet-4-20250514", url);
    defer client.deinit();
    var conversation = cc.conversation.Conversation.init(a);
    defer conversation.deinit();
    try conversation.appendText(.user, "read the password");
    var jobs = try cc.job_registry.JobRegistry.init(a);
    defer jobs.deinit();
    var signal = cc.util_abort.AbortSignal.init();
    var options: cc.agent_loop.Options = .{ .emit_tool_cards = true };
    options.jobs = &jobs;
    options.abort = &signal;
    var permission = cc.permission.createContext(.bypass_permissions, a);
    var events = WireEvents.init(a);
    defer events.deinit();
    const backend = events.backend();

    var watcher = AbortWhenStarted{ .signal = &signal, .marker = started };
    const thread = try @import("platform").thread.spawn(.waiter, AbortWhenStarted.watch, .{&watcher});
    const cancelled = try cc.agent_loop.run(&conversation, client.provider(), &.{}, &permission, options, &backend, a);
    thread.join();
    try std.testing.expect(watcher.fired.load(.acquire));
    try std.testing.expectEqual(cc.agent_loop.StopReason.aborted, cancelled.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());

    try std.testing.expectEqual(@as(usize, 1), jobs.jobs.items.len);
    const job_id = jobs.jobs.items[0].id;
    const job = jobs.get(job_id[0..]) orelse return error.JobNotFound;
    try std.testing.expect(job.status != .running);
    try std.testing.expect(job.spool_released);
    try std.testing.expectEqual(@as(usize, 0), jobs.runningCount());
    for ([_][]const u8{ job.stdout_path, job.stderr_path }) |spool| {
        const spool_z = try a.dupeZ(u8, spool);
        defer a.free(spool_z);
        try std.testing.expect(!pfs.exists(spool_z));
    }
    cc.util_time.sleepMs(2500);
    try std.testing.expect(!pfs.exists(survived.ptr));

    signal.reset();
    try conversation.appendText(.user, "go on");
    const resumed = try cc.agent_loop.run(&conversation, client.provider(), &.{}, &permission, .{ .jobs = &jobs }, &backend, a);
    try std.testing.expectEqual(cc.agent_loop.StopReason.end_turn, resumed.stop_reason);
    const next = (server.requestAt(1) orelse return error.MissingNextRequest).body();
    errdefer std.debug.print("next request:\n{s}\nHost events:\n{s}\n", .{ next, events.lines.written() });
    try std.testing.expect(std.mem.indexOf(u8, next, "\"tool_use_id\":\"tu_0\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, next, SECRET) == null);

    try std.testing.expect(events.tool_results >= 1);
    try std.testing.expect(std.mem.indexOf(u8, events.lines.written(), "\"tool_result\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, events.lines.written(), SECRET) == null);

    var writer = try cc.transcript.Writer.init(a, env.jobs_root, .{ .path = env.home }, "claude-sonnet-4-20250514", cc.transcript.genSessionId());
    defer writer.deinit();
    writer.flush(&conversation);
    const transcript_path = try std.fmt.allocPrint(a, "{s}/transcript.jsonl", .{writer.dir});
    defer a.free(transcript_path);
    const saved = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, transcript_path, a, .limited(1 << 20));
    defer a.free(saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"tool_use_id\":\"tu_0\"") != null);
    try std.testing.expect(!try env.homeContains(a, SECRET));
}
