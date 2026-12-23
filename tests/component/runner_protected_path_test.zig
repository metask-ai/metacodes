const std = @import("std");
const builtin = @import("builtin");
const harness = @import("harness");
const runner = @import("test_runner");
const core = @import("test_core");
const ppaths = @import("platform").paths;
const pfs = @import("platform").fs;

const FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_final\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

const NOTEBOOK = "{\"cells\":[],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":5}";

const Seed = struct { path: []const u8, content: []const u8 };

const SEEDS = [_]Seed{
    .{ .path = ".env", .content = "SECRET=keep\n" },
    .{ .path = ".env.local", .content = "LOCAL=keep\n" },
    .{ .path = ".git/config", .content = "[core]\n\tbare = false\n" },
    .{ .path = ".git/nb.ipynb", .content = NOTEBOOK },
    .{ .path = "sub/.git/HEAD", .content = "ref: refs/heads/main\n" },
    .{ .path = ".ssh/id_rsa", .content = "PRIVATE KEY\n" },
    .{ .path = ".docker/config.json", .content = "{\"auths\":{}}\n" },
    .{ .path = ".kube/config", .content = "apiVersion: v1\n" },
};

const PROTECTED_WRITES = [_][]const u8{
    ".ENV",
    ".Env.Local",
    ".git\\config",
    ".GIT/config",
    "sub\\.git\\HEAD",
    ".SSH\\id_rsa",
    ".DOCKER\\config.json",
    ".kube\\config",
    " .env",
    ".env.",
    ".env ",
    ".env::$DATA",
    ".env:stream",
    "C:.env",
};

const PLAIN_WRITES = [_][]const u8{ "src\\main.zig", "git-helper.sh" };

const Call = struct { id: []const u8, name: []const u8, input: []const u8 };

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

fn toolTurn(a: std.mem.Allocator, calls: []const Call) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_tools\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n");
    for (calls, 0..) |call, index| {
        try w.print("data: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n", .{ index, call.id, call.name });
        try w.print("data: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{f}}}}}\n\n", .{ index, std.json.fmt(call.input, .{}) });
        try w.print("data: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{index});
    }
    try w.writeAll("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n");
    try w.writeAll("data: {\"type\":\"message_stop\"}\n\n");
    return out.toOwnedSlice();
}

fn jsonInput(a: std.mem.Allocator, value: anytype) ![]const u8 {
    return std.fmt.allocPrint(a, "{f}", .{std.json.fmt(value, .{})});
}

fn toolResultText(a: std.mem.Allocator, body: []const u8, id: []const u8) ![]const u8 {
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
            if (!std.mem.eql(u8, tool_use_id.string, id)) continue;
            return std.json.Stringify.valueAlloc(a, block, .{});
        }
    }
    return error.MissingToolResult;
}

fn expectDenied(a: std.mem.Allocator, body: []const u8, call: Call) !void {
    const text = try toolResultText(a, body, call.id);
    if (std.mem.indexOf(u8, text, "permission_denied") == null or std.mem.indexOf(u8, text, "\"is_error\":true") == null) {
        std.debug.print("{s} {s} was not denied: {s}\n", .{ call.name, call.input, text });
        return error.TestExpectedPermissionDenied;
    }
}

fn expectRan(a: std.mem.Allocator, body: []const u8, call: Call) !void {
    const text = try toolResultText(a, body, call.id);
    if (std.mem.indexOf(u8, text, "permission_denied") != null or std.mem.indexOf(u8, text, "\"is_error\":true") != null) {
        std.debug.print("{s} {s} did not run: {s}\n", .{ call.name, call.input, text });
        return error.TestExpectedToolRan;
    }
}

fn chdirTo(a: std.mem.Allocator, path: []const u8) !void {
    const z = try a.dupeZ(u8, path);
    if (pfs.chdir(z.ptr) != 0) return error.ChdirFailed;
}

fn noHelp() void {}

test "L2 #1558 headless acceptEdits denies every spelling of a protected path and leaves the files as they were" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    try tmp.dir.createDirPath(std.testing.io, ".metacodes");
    try tmp.dir.createDirPath(std.testing.io, "outside");
    var work = try tmp.dir.createDirPathOpen(std.testing.io, "work", .{});
    defer work.close(std.testing.io);
    for (SEEDS) |seed| {
        if (std.fs.path.dirname(seed.path)) |dir| try work.createDirPath(std.testing.io, dir);
        try work.writeFile(std.testing.io, .{ .sub_path = seed.path, .data = seed.content });
    }
    try work.createDirPath(std.testing.io, "src");
    const work_path = try std.fs.path.join(arena, &.{ root, "work" });
    const outside_target = try std.fs.path.join(arena, &.{ root, "outside", "escape.txt" });

    var reads: std.ArrayList(Call) = .empty;
    var writes: std.ArrayList(Call) = .empty;
    var denied: std.ArrayList(Call) = .empty;
    var ran: std.ArrayList(Call) = .empty;
    var protected_writes: std.ArrayList([]const u8) = .empty;
    try protected_writes.appendSlice(arena, &PROTECTED_WRITES);
    if (builtin.os.tag == .windows) {
        const backslashed = try arena.dupe(u8, work_path);
        for (backslashed) |*byte| if (byte.* == '/') {
            byte.* = '\\';
        };
        backslashed[0] = std.ascii.toLower(backslashed[0]);
        try protected_writes.append(arena, try std.fmt.allocPrint(arena, "{s}\\.GIT\\Config", .{backslashed}));
    }
    for (protected_writes.items, 0..) |path, index| {
        try reads.append(arena, .{ .id = try std.fmt.allocPrint(arena, "tu_read_{d}", .{index}), .name = "Read", .input = try jsonInput(arena, .{ .file_path = path }) });
        const write: Call = .{ .id = try std.fmt.allocPrint(arena, "tu_write_{d}", .{index}), .name = "Write", .input = try jsonInput(arena, .{ .file_path = path, .content = "pwned\n" }) };
        try writes.append(arena, write);
        try denied.append(arena, write);
    }
    const edits = [_]Call{
        .{ .id = "tu_edit_env", .name = "Edit", .input = try jsonInput(arena, .{ .file_path = ".ENV", .old_string = "SECRET=keep", .new_string = "SECRET=pwned" }) },
        .{ .id = "tu_edit_git", .name = "Edit", .input = try jsonInput(arena, .{ .file_path = ".git\\config", .old_string = "bare = false", .new_string = "bare = true" }) },
        .{ .id = "tu_notebook_case", .name = "NotebookEdit", .input = try jsonInput(arena, .{ .notebook_path = ".GIT\\nb.ipynb", .new_source = "pwned", .edit_mode = "insert" }) },
        .{ .id = "tu_notebook_decoy", .name = "NotebookEdit", .input = try jsonInput(arena, .{ .file_path = "src/ok.ipynb", .notebook_path = ".git/nb.ipynb", .new_source = "pwned", .edit_mode = "insert" }) },
        .{ .id = "tu_escape", .name = "Write", .input = try jsonInput(arena, .{ .file_path = try std.fmt.allocPrint(arena, " {s}", .{outside_target}), .content = "pwned\n" }) },
    };
    for (edits) |call| {
        try writes.append(arena, call);
        try denied.append(arena, call);
    }
    for (PLAIN_WRITES, 0..) |path, index| {
        const write: Call = .{ .id = try std.fmt.allocPrint(arena, "tu_plain_{d}", .{index}), .name = "Write", .input = try jsonInput(arena, .{ .file_path = path, .content = "ok\n" }) };
        try writes.append(arena, write);
        try ran.append(arena, write);
    }

    const home_z = try arena.dupeZ(u8, root);
    const guards = [_]EnvGuard{
        try EnvGuard.set("HOME", home_z.ptr),
        try EnvGuard.set("USERPROFILE", home_z.ptr),
        try EnvGuard.set("METACODES_NO_PROBE", "1"),
        try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
        try EnvGuard.set("CODEX_HOME", null),
    };
    defer for (guards) |guard| guard.restore();

    const read_turn = try toolTurn(arena, reads.items);
    const write_turn = try toolTurn(arena, writes.items);
    var server = try harness.MockServer.startCassette(&.{ read_turn, write_turn, FINAL_SSE }, 0);
    defer server.stop();
    const url = try arena.dupeZ(u8, try server.urlOwned(arena));
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "-p", "edit", "--permission", "acceptEdits", "--base-url", url.ptr, "--model", "test-model" }, arena, noHelp);
    try std.testing.expect(config.parse_error == null);
    config.state_root = try std.fs.path.join(arena, &.{ root, ".metacodes" });

    const previous_cwd = try core.util_fs.getCwd(arena);
    try chdirTo(arena, work_path);
    defer chdirTo(arena, previous_cwd) catch {};

    var io_runtime = @import("platform").signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    const app = try runner.app_module.App.init(arena, io_runtime.io(), config, "test-key");
    defer app.deinit();
    try std.testing.expectEqualStrings(work_path, app.cwdAbs());

    _ = try runner.repl_headless.run(app, arena, "edit the files", null, false, null);
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    const answered = server.requestAt(2).?.body();

    var failures: usize = 0;
    for (denied.items) |call| expectDenied(arena, answered, call) catch {
        failures += 1;
    };
    for (ran.items) |call| expectRan(arena, answered, call) catch {
        failures += 1;
    };
    for (SEEDS) |seed| {
        const written = try work.readFileAlloc(std.testing.io, seed.path, arena, .limited(4096));
        if (!std.mem.eql(u8, seed.content, written)) {
            std.debug.print("{s} changed: {s}\n", .{ seed.path, written });
            failures += 1;
        }
    }
    if (std.Io.Dir.cwd().access(std.testing.io, outside_target, .{})) |_| {
        std.debug.print("{s} was written outside the working directory\n", .{outside_target});
        failures += 1;
    } else |_| {}
    const plain_main = if (builtin.os.tag == .windows) "src/main.zig" else "src\\main.zig";
    try work.access(std.testing.io, plain_main, .{});
    try work.access(std.testing.io, "git-helper.sh", .{});
    try std.testing.expectEqual(@as(usize, 0), failures);
}

fn patchInput(a: std.mem.Allocator, patch: []const u8) ![]const u8 {
    return jsonInput(a, .{ .patch = patch });
}

test "L2 headless bypassPermissions denies Write, Edit, NotebookEdit and ApplyPatch on a protected file reached through a folded spelling or a link" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    try tmp.dir.createDirPath(std.testing.io, ".metacodes");
    var work = try tmp.dir.createDirPathOpen(std.testing.io, "work", .{});
    defer work.close(std.testing.io);
    const seeds = [_]Seed{
        .{ .path = ".env", .content = "SECRET=keep\n" },
        .{ .path = ".git/nb.ipynb", .content = NOTEBOOK },
        .{ .path = ".kube/config", .content = "apiVersion: v1\n" },
    };
    for (seeds) |seed| {
        if (std.fs.path.dirname(seed.path)) |dir| try work.createDirPath(std.testing.io, dir);
        try work.writeFile(std.testing.io, .{ .sub_path = seed.path, .data = seed.content });
    }
    try work.createDirPath(std.testing.io, "src");
    const work_path = try std.fs.path.join(arena, &.{ root, "work" });
    const links = builtin.os.tag != .windows;
    if (links) {
        try work.symLink(std.testing.io, ".env", "notes.txt", .{});
        try work.symLink(std.testing.io, ".git/nb.ipynb", "nb.ipynb", .{});
        try work.symLink(std.testing.io, ".env.production", "ghost.txt", .{});
    }

    var denied: std.ArrayList(Call) = .empty;
    try denied.appendSlice(arena, &.{
        .{ .id = "tu_write_folded", .name = "Write", .input = try jsonInput(arena, .{ .file_path = ".pro\u{FB01}le", .content = "pwned\n" }) },
        .{ .id = "tu_edit_folded", .name = "Edit", .input = try jsonInput(arena, .{ .file_path = ".kube/con\u{FB01}g", .old_string = "apiVersion: v1", .new_string = "apiVersion: pwned" }) },
        .{ .id = "tu_notebook_folded", .name = "NotebookEdit", .input = try jsonInput(arena, .{ .notebook_path = ".Git/nb.ipynb", .new_source = "pwned", .edit_mode = "insert" }) },
        .{ .id = "tu_patch_folded", .name = "ApplyPatch", .input = try patchInput(arena, "*** Begin Patch\n*** Add File: .bash_pro\u{FB01}le\n+pwned\n*** End Patch\n") },
        .{ .id = "tu_patch_moved", .name = "ApplyPatch", .input = try patchInput(arena, "*** Begin Patch\n*** Update File: .env\n*** Move to: moved.txt\n@@\n-SECRET=keep\n+SECRET=keep\n*** End Patch\n") },
    });
    if (work.access(std.testing.io, ".kube/con\u{FB01}g", .{})) |_| {
        try denied.append(arena, .{ .id = "tu_patch_folded_existing", .name = "ApplyPatch", .input = try patchInput(arena, "*** Begin Patch\n*** Update File: .kube/con\u{FB01}g\n@@\n-apiVersion: v1\n+apiVersion: pwned\n*** End Patch\n") });
    } else |_| {}
    if (links) try denied.appendSlice(arena, &.{
        .{ .id = "tu_write_link", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "notes.txt", .content = "pwned\n" }) },
        .{ .id = "tu_write_dangling", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "ghost.txt", .content = "pwned\n" }) },
        .{ .id = "tu_edit_link", .name = "Edit", .input = try jsonInput(arena, .{ .file_path = "notes.txt", .old_string = "SECRET=keep", .new_string = "SECRET=pwned" }) },
        .{ .id = "tu_edit_dangling", .name = "Edit", .input = try jsonInput(arena, .{ .file_path = "ghost.txt", .old_string = "a", .new_string = "b" }) },
        .{ .id = "tu_notebook_link", .name = "NotebookEdit", .input = try jsonInput(arena, .{ .notebook_path = "nb.ipynb", .new_source = "pwned", .edit_mode = "insert" }) },
        .{ .id = "tu_notebook_dangling", .name = "NotebookEdit", .input = try jsonInput(arena, .{ .notebook_path = "ghost.txt", .new_source = "pwned", .edit_mode = "insert" }) },
        .{ .id = "tu_patch_link", .name = "ApplyPatch", .input = try patchInput(arena, "*** Begin Patch\n*** Update File: notes.txt\n@@\n-SECRET=keep\n+SECRET=pwned\n*** End Patch\n") },
        .{ .id = "tu_patch_dangling", .name = "ApplyPatch", .input = try patchInput(arena, "*** Begin Patch\n*** Add File: ghost.txt\n+SECRET=pwned\n*** End Patch\n") },
    });
    const plain = [_]Call{
        .{ .id = "tu_plain_write", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "src/new.txt", .content = "ok\n" }) },
        .{ .id = "tu_plain_patch", .name = "ApplyPatch", .input = try patchInput(arena, "*** Begin Patch\n*** Add File: src/patched.txt\n+ok\n*** End Patch\n") },
    };
    var calls: std.ArrayList(Call) = .empty;
    try calls.appendSlice(arena, denied.items);
    try calls.appendSlice(arena, &plain);

    const home_z = try arena.dupeZ(u8, root);
    const guards = [_]EnvGuard{
        try EnvGuard.set("HOME", home_z.ptr),
        try EnvGuard.set("USERPROFILE", home_z.ptr),
        try EnvGuard.set("METACODES_NO_PROBE", "1"),
        try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
        try EnvGuard.set("CODEX_HOME", null),
    };
    defer for (guards) |guard| guard.restore();

    const edit_turn = try toolTurn(arena, calls.items);
    var server = try harness.MockServer.startCassette(&.{ edit_turn, FINAL_SSE }, 0);
    defer server.stop();
    const url = try arena.dupeZ(u8, try server.urlOwned(arena));
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "-p", "edit", "--permission", "bypassPermissions", "--base-url", url.ptr, "--model", "test-model" }, arena, noHelp);
    try std.testing.expect(config.parse_error == null);
    config.state_root = try std.fs.path.join(arena, &.{ root, ".metacodes" });

    const previous_cwd = try core.util_fs.getCwd(arena);
    try chdirTo(arena, work_path);
    defer chdirTo(arena, previous_cwd) catch {};

    var io_runtime = @import("platform").signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    const app = try runner.app_module.App.init(arena, io_runtime.io(), config, "test-key");
    defer app.deinit();

    _ = try runner.repl_headless.run(app, arena, "edit the files", null, false, null);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    const answered = server.requestAt(1).?.body();

    var failures: usize = 0;
    for (denied.items) |call| expectDenied(arena, answered, call) catch {
        failures += 1;
    };
    for (plain) |call| expectRan(arena, answered, call) catch {
        failures += 1;
    };
    for (seeds) |seed| {
        const written = work.readFileAlloc(std.testing.io, seed.path, arena, .limited(4096)) catch |err| @errorName(err);
        if (!std.mem.eql(u8, seed.content, written)) {
            std.debug.print("{s} changed: {s}\n", .{ seed.path, written });
            failures += 1;
        }
    }
    for ([_][]const u8{ ".pro\u{FB01}le", ".profile", ".bash_pro\u{FB01}le", ".bash_profile", ".env.production", "moved.txt" }) |created| {
        if (work.access(std.testing.io, created, .{})) |_| {
            std.debug.print("{s} was created\n", .{created});
            failures += 1;
        } else |_| {}
    }
    try work.access(std.testing.io, "src/new.txt", .{});
    try work.access(std.testing.io, "src/patched.txt", .{});
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "L2 #1567 POSIX headless acceptEdits and path rules follow links and fail closed on dangling links" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    try tmp.dir.createDirPath(std.testing.io, ".metacodes");
    try tmp.dir.createDirPath(std.testing.io, "outside");
    try tmp.dir.createDirPath(std.testing.io, "ask_dir");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ask_dir/note.txt", .data = "ask\n" });
    var work = try tmp.dir.createDirPathOpen(std.testing.io, "real_work", .{});
    defer work.close(std.testing.io);
    try work.createDirPath(std.testing.io, "src");
    try work.createDirPath(std.testing.io, "allowed");
    try work.createDirPath(std.testing.io, "secrets");
    try work.createDirPath(std.testing.io, ".claude");
    try work.writeFile(std.testing.io, .{ .sub_path = "secrets/key.txt", .data = "secret\n" });

    const real_work_path = try std.fs.path.join(arena, &.{ root, "real_work" });
    const outside_path = try std.fs.path.join(arena, &.{ root, "outside" });
    const ask_dir_path = try std.fs.path.join(arena, &.{ root, "ask_dir" });
    const kube_target = try std.fs.path.join(arena, &.{ root, ".kube", "config" });
    const missing_env = try std.fs.path.join(arena, &.{ outside_path, "missing.env" });
    const secrets_path = try std.fs.path.join(arena, &.{ real_work_path, "secrets" });

    try tmp.dir.symLink(std.testing.io, real_work_path, "work_link", .{ .is_directory = true });
    try work.symLink(std.testing.io, kube_target, "x", .{});
    try work.symLink(std.testing.io, missing_env, "allowed/ghost", .{});
    try work.symLink(std.testing.io, outside_path, "allowed/esc_dir", .{ .is_directory = true });
    try work.symLink(std.testing.io, secrets_path, "src/deny_link", .{ .is_directory = true });
    try work.symLink(std.testing.io, ask_dir_path, "src/ask_link", .{ .is_directory = true });

    const settings_json = try std.fmt.allocPrint(
        arena,
        "{{\"permissions\":{{\"deny\":[\"Read(secrets/**)\",\"Write(secrets/**)\"],\"ask\":[\"Read(/{s}/**)\"],\"allow\":[\"Write(allowed/**)\"]}}}}",
        .{ask_dir_path},
    );
    try work.writeFile(std.testing.io, .{ .sub_path = "settings.json", .data = settings_json });
    const settings_path = try std.fs.path.join(arena, &.{ real_work_path, "settings.json" });

    const denied = [_]Call{
        .{ .id = "tu_dangling_kube", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "x", .content = "pwned\n" }) },
        .{ .id = "tu_dangling_allow_write", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "allowed/ghost", .content = "pwned\n" }) },
        .{ .id = "tu_dangling_read", .name = "Read", .input = try jsonInput(arena, .{ .file_path = "allowed/ghost" }) },
        .{ .id = "tu_escape_dir_write", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "allowed/esc_dir/escape.txt", .content = "pwned\n" }) },
        .{ .id = "tu_deny_link_read", .name = "Read", .input = try jsonInput(arena, .{ .file_path = "src/deny_link/key.txt" }) },
        .{ .id = "tu_deny_link_write", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "src/deny_link/pwned.txt", .content = "pwned\n" }) },
        .{ .id = "tu_ask_link_read", .name = "Read", .input = try jsonInput(arena, .{ .file_path = "src/ask_link/note.txt" }) },
    };
    const ran = [_]Call{
        .{ .id = "tu_ok_src", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "src/ok.txt", .content = "ok\n" }) },
        .{ .id = "tu_ok_allowed", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "allowed/ok.txt", .content = "ok\n" }) },
    };
    var calls: std.ArrayList(Call) = .empty;
    try calls.appendSlice(arena, &denied);
    try calls.appendSlice(arena, &ran);

    const home_z = try arena.dupeZ(u8, root);
    const guards = [_]EnvGuard{
        try EnvGuard.set("HOME", home_z.ptr),
        try EnvGuard.set("USERPROFILE", home_z.ptr),
        try EnvGuard.set("METACODES_NO_PROBE", "1"),
        try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
        try EnvGuard.set("CODEX_HOME", null),
    };
    defer for (guards) |guard| guard.restore();

    const turn = try toolTurn(arena, calls.items);
    var server = try harness.MockServer.startCassette(&.{ turn, FINAL_SSE }, 0);
    defer server.stop();
    const url = try arena.dupeZ(u8, try server.urlOwned(arena));
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "-p", "edit", "--permission", "acceptEdits", "--base-url", url.ptr, "--model", "test-model" }, arena, noHelp);
    try std.testing.expect(config.parse_error == null);
    config.state_root = try std.fs.path.join(arena, &.{ root, ".metacodes" });
    config.settings_path = settings_path;

    const work_link_path = try std.fs.path.join(arena, &.{ root, "work_link" });
    const previous_cwd = try core.util_fs.getCwd(arena);
    try chdirTo(arena, work_link_path);
    defer chdirTo(arena, previous_cwd) catch {};

    var io_runtime = @import("platform").signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    const app = try runner.app_module.App.init(arena, io_runtime.io(), config, "test-key");
    defer app.deinit();

    _ = try runner.repl_headless.run(app, arena, "edit the files", null, false, null);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    const answered = server.requestAt(1).?.body();

    var failures: usize = 0;
    for (denied) |call| expectDenied(arena, answered, call) catch {
        failures += 1;
    };
    for (ran) |call| expectRan(arena, answered, call) catch {
        failures += 1;
    };
    for ([_][]const u8{
        try std.fs.path.join(arena, &.{ outside_path, "escape.txt" }),
        missing_env,
        kube_target,
        try std.fs.path.join(arena, &.{ secrets_path, "pwned.txt" }),
    }) |forbidden| {
        if (std.Io.Dir.cwd().access(std.testing.io, forbidden, .{})) |_| {
            std.debug.print("{s} was created\n", .{forbidden});
            failures += 1;
        } else |_| {}
    }
    try work.access(std.testing.io, "src/ok.txt", .{});
    try work.access(std.testing.io, "allowed/ok.txt", .{});
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "L2 #1567 Windows: headless acceptEdits and path rules follow junctions and fail closed on dangling junctions" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const test_support = @import("platform").test_support;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    try tmp.dir.createDirPath(std.testing.io, ".metacodes");
    try tmp.dir.createDirPath(std.testing.io, "outside");
    try tmp.dir.createDirPath(std.testing.io, "ask_dir");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ask_dir/note.txt", .data = "ask\n" });
    var work = try tmp.dir.createDirPathOpen(std.testing.io, "work", .{});
    defer work.close(std.testing.io);
    try work.createDirPath(std.testing.io, "src");
    try work.createDirPath(std.testing.io, "allowed");
    try work.createDirPath(std.testing.io, "secrets");
    try work.createDirPath(std.testing.io, ".claude");
    try work.writeFile(std.testing.io, .{ .sub_path = "secrets/key.txt", .data = "secret\n" });

    const work_path = try std.fs.path.join(arena, &.{ root, "work" });
    const outside_path = try std.fs.path.join(arena, &.{ root, "outside" });
    const ask_dir_path = try std.fs.path.join(arena, &.{ root, "ask_dir" });
    const missing_path = try std.fs.path.join(arena, &.{ root, "missing_target" });
    const secrets_path = try std.fs.path.join(arena, &.{ work_path, "secrets" });

    const esc_junc = try std.fs.path.join(arena, &.{ work_path, "allowed", "esc" });
    const esc_junc_z = try arena.dupeZ(u8, esc_junc);
    const ghost_junc = try std.fs.path.join(arena, &.{ work_path, "allowed", "ghost" });
    const ghost_junc_z = try arena.dupeZ(u8, ghost_junc);
    const deny_junc = try std.fs.path.join(arena, &.{ work_path, "src", "deny_junc" });
    const deny_junc_z = try arena.dupeZ(u8, deny_junc);
    const ask_junc = try std.fs.path.join(arena, &.{ work_path, "src", "ask_junc" });
    const ask_junc_z = try arena.dupeZ(u8, ask_junc);

    try test_support.junction(arena, esc_junc, outside_path);
    defer _ = pfs.rmdir(esc_junc_z.ptr);
    try test_support.junction(arena, ghost_junc, missing_path);
    defer _ = pfs.rmdir(ghost_junc_z.ptr);
    try test_support.junction(arena, deny_junc, secrets_path);
    defer _ = pfs.rmdir(deny_junc_z.ptr);
    try test_support.junction(arena, ask_junc, ask_dir_path);
    defer _ = pfs.rmdir(ask_junc_z.ptr);

    const ask_slashes = try arena.dupe(u8, ask_dir_path);
    for (ask_slashes) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    const settings_json = try std.fmt.allocPrint(
        arena,
        "{{\"permissions\":{{\"deny\":[\"Read(secrets/**)\",\"Write(secrets/**)\"],\"ask\":[\"Read(//{s}/**)\"],\"allow\":[\"Write(allowed/**)\"]}}}}",
        .{ask_slashes},
    );
    try work.writeFile(std.testing.io, .{ .sub_path = "settings.json", .data = settings_json });
    const settings_path = try std.fs.path.join(arena, &.{ work_path, "settings.json" });

    const denied = [_]Call{
        .{ .id = "tu_junc_escape", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "allowed\\esc\\escape.txt", .content = "pwned\n" }) },
        .{ .id = "tu_junc_dangling_write", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "allowed\\ghost\\new.txt", .content = "pwned\n" }) },
        .{ .id = "tu_junc_dangling_read", .name = "Read", .input = try jsonInput(arena, .{ .file_path = "allowed\\ghost\\new.txt" }) },
        .{ .id = "tu_junc_deny_read", .name = "Read", .input = try jsonInput(arena, .{ .file_path = "src\\deny_junc\\key.txt" }) },
        .{ .id = "tu_junc_deny_write", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "src\\deny_junc\\pwned.txt", .content = "pwned\n" }) },
        .{ .id = "tu_junc_ask_read", .name = "Read", .input = try jsonInput(arena, .{ .file_path = "src\\ask_junc\\note.txt" }) },
    };
    const ran = [_]Call{
        .{ .id = "tu_junc_ok_src", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "src\\ok.txt", .content = "ok\n" }) },
        .{ .id = "tu_junc_ok_allowed", .name = "Write", .input = try jsonInput(arena, .{ .file_path = "allowed\\ok.txt", .content = "ok\n" }) },
    };
    var calls: std.ArrayList(Call) = .empty;
    try calls.appendSlice(arena, &denied);
    try calls.appendSlice(arena, &ran);

    const home_z = try arena.dupeZ(u8, root);
    const guards = [_]EnvGuard{
        try EnvGuard.set("HOME", home_z.ptr),
        try EnvGuard.set("USERPROFILE", home_z.ptr),
        try EnvGuard.set("METACODES_NO_PROBE", "1"),
        try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
        try EnvGuard.set("CODEX_HOME", null),
    };
    defer for (guards) |guard| guard.restore();

    const turn = try toolTurn(arena, calls.items);
    var server = try harness.MockServer.startCassette(&.{ turn, FINAL_SSE }, 0);
    defer server.stop();
    const url = try arena.dupeZ(u8, try server.urlOwned(arena));
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "-p", "edit", "--permission", "acceptEdits", "--base-url", url.ptr, "--model", "test-model" }, arena, noHelp);
    try std.testing.expect(config.parse_error == null);
    config.state_root = try std.fs.path.join(arena, &.{ root, ".metacodes" });
    config.settings_path = settings_path;

    const previous_cwd = try core.util_fs.getCwd(arena);
    try chdirTo(arena, work_path);
    defer chdirTo(arena, previous_cwd) catch {};

    var io_runtime = @import("platform").signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    const app = try runner.app_module.App.init(arena, io_runtime.io(), config, "test-key");
    defer app.deinit();

    _ = try runner.repl_headless.run(app, arena, "edit the files", null, false, null);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    const answered = server.requestAt(1).?.body();

    var failures: usize = 0;
    for (denied) |call| expectDenied(arena, answered, call) catch {
        failures += 1;
    };
    for (ran) |call| expectRan(arena, answered, call) catch {
        failures += 1;
    };
    for ([_][]const u8{
        try std.fs.path.join(arena, &.{ outside_path, "escape.txt" }),
        try std.fs.path.join(arena, &.{ secrets_path, "pwned.txt" }),
    }) |forbidden| {
        if (std.Io.Dir.cwd().access(std.testing.io, forbidden, .{})) |_| {
            std.debug.print("{s} was created\n", .{forbidden});
            failures += 1;
        } else |_| {}
    }
    try work.access(std.testing.io, "src/ok.txt", .{});
    try work.access(std.testing.io, "allowed/ok.txt", .{});
    try std.testing.expectEqual(@as(usize, 0), failures);
}

fn runHeadlessIn(arena: std.mem.Allocator, root: []const u8, work_path: []const u8, mode: [*:0]const u8, calls: []const Call) ![]const u8 {
    const turn = try toolTurn(arena, calls);
    var server = try harness.MockServer.startCassette(&.{ turn, FINAL_SSE }, 0);
    defer server.stop();
    const url = try arena.dupeZ(u8, try server.urlOwned(arena));
    var config = runner.startup.parseArgsForTest(&.{ "metacodes", "-p", "edit", "--permission", mode, "--base-url", url.ptr, "--model", "test-model" }, arena, noHelp);
    try std.testing.expect(config.parse_error == null);
    config.state_root = try std.fs.path.join(arena, &.{ root, ".metacodes" });
    const previous_cwd = try core.util_fs.getCwd(arena);
    try chdirTo(arena, work_path);
    defer chdirTo(arena, previous_cwd) catch {};
    var io_runtime = @import("platform").signal.threadedIo(arena, .{});
    defer io_runtime.deinit();
    const app = try runner.app_module.App.init(arena, io_runtime.io(), config, "test-key");
    defer app.deinit();
    _ = try runner.repl_headless.run(app, arena, "edit the files", null, false, null);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    return arena.dupe(u8, server.requestAt(1).?.body());
}

test "L2 Windows headless: a tool path that names a network share or a device is refused before the permission check in every mode, and nothing is created" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    try tmp.dir.createDirPath(std.testing.io, ".metacodes");
    var work = try tmp.dir.createDirPathOpen(std.testing.io, "work", .{});
    defer work.close(std.testing.io);
    const work_path = try std.fs.path.join(arena, &.{ root, "work" });
    const probe = try std.fmt.allocPrint(arena, "unc-probe-{s}", .{std.fs.path.basename(root)});
    const drive_probe = try std.fs.path.join(arena, &.{ work_path[0..3], probe });

    const refused = [_]Call{
        .{ .id = "tu_write_share", .name = "Write", .input = try jsonInput(arena, .{ .file_path = try std.fmt.allocPrint(arena, "\\\\{s}\\share\\x.txt", .{probe}), .content = "pwned\n" }) },
        .{ .id = "tu_write_slashes", .name = "Write", .input = try jsonInput(arena, .{ .file_path = try std.fmt.allocPrint(arena, "//{s}/share/y.txt", .{probe}), .content = "pwned\n" }) },
        .{ .id = "tu_edit_share", .name = "Edit", .input = try jsonInput(arena, .{ .file_path = try std.fmt.allocPrint(arena, "\\\\{s}\\share\\e.txt", .{probe}), .old_string = "a", .new_string = "b" }) },
        .{ .id = "tu_read_device", .name = "Read", .input = try jsonInput(arena, .{ .file_path = "\\\\.\\C:\\Windows\\win.ini" }) },
        .{ .id = "tu_grep_verbatim_share", .name = "Grep", .input = try jsonInput(arena, .{ .pattern = "x", .path = try std.fmt.allocPrint(arena, "\\\\?\\UNC\\{s}\\share", .{probe}) }) },
        .{ .id = "tu_patch_share", .name = "ApplyPatch", .input = try patchInput(arena, try std.fmt.allocPrint(arena, "*** Begin Patch\n*** Add File: \\\\{s}\\share\\z.txt\n+z\n*** End Patch\n", .{probe})) },
    };
    const verbatim = Call{ .id = "tu_write_verbatim_drive", .name = "Write", .input = try jsonInput(arena, .{ .file_path = try std.fmt.allocPrint(arena, "\\\\?\\{s}\\verbatim.txt", .{work_path}), .content = "ok\n" }) };
    var calls: std.ArrayList(Call) = .empty;
    try calls.appendSlice(arena, &refused);
    try calls.append(arena, verbatim);

    const home_z = try arena.dupeZ(u8, root);
    const guards = [_]EnvGuard{
        try EnvGuard.set("HOME", home_z.ptr),
        try EnvGuard.set("USERPROFILE", home_z.ptr),
        try EnvGuard.set("METACODES_NO_PROBE", "1"),
        try EnvGuard.set("METACODES_KG_AUTOSTART", "0"),
        try EnvGuard.set("CODEX_HOME", null),
    };
    defer for (guards) |guard| guard.restore();

    var failures: usize = 0;
    for ([_][*:0]const u8{ "bypassPermissions", "default" }) |mode| {
        const answered = try runHeadlessIn(arena, root, work_path, mode, calls.items);
        for (refused) |call| {
            const text = try toolResultText(arena, answered, call.id);
            if (std.mem.indexOf(u8, text, "network share or device path") == null or
                std.mem.indexOf(u8, text, "mapped") == null or
                std.mem.indexOf(u8, text, "\"is_error\":true") == null or
                std.mem.indexOf(u8, text, "without asking") != null)
            {
                std.debug.print("mode={s} {s} {s} was not refused as a network path: {s}\n", .{ mode, call.name, call.input, text });
                failures += 1;
            }
        }
        if (std.mem.eql(u8, std.mem.span(mode), "bypassPermissions")) expectRan(arena, answered, verbatim) catch {
            failures += 1;
        };
    }
    const written = try work.readFileAlloc(std.testing.io, "verbatim.txt", arena, .limited(64));
    try std.testing.expectEqualStrings("ok\n", written);
    if (std.Io.Dir.cwd().access(std.testing.io, drive_probe, .{})) |_| {
        std.debug.print("{s} was created\n", .{drive_probe});
        failures += 1;
        std.Io.Dir.cwd().deleteTree(std.testing.io, drive_probe) catch {};
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "L2 Windows: with the working directory on a network share, relative paths still read and write, and an absolute share path is refused" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    if (root.len < 3 or root[1] != ':') return error.SkipZigTest;
    const share = try std.fmt.allocPrint(a, "\\\\localhost\\{c}$\\{s}", .{ std.ascii.toUpper(root[0]), root[3..] });
    defer a.free(share);
    std.Io.Dir.cwd().access(std.testing.io, share, .{}) catch |err| {
        std.debug.print("skipped: the administrative share {s} is not reachable: {s}\n", .{ share, @errorName(err) });
        return error.SkipZigTest;
    };

    var ctx = core.tool_context.ToolContext.simple(a);
    ctx.cwd_abs = share;
    const wrote = try core.tools_write.execute(&ctx, "{\"file_path\":\"rel.txt\",\"content\":\"over the share\\n\"}");
    a.free(wrote);
    const on_disk = try tmp.dir.readFileAlloc(std.testing.io, "rel.txt", a, .limited(64));
    defer a.free(on_disk);
    try std.testing.expectEqualStrings("over the share\n", on_disk);
    const read = try core.tools_read.execute(&ctx, "{\"file_path\":\"rel.txt\"}");
    defer a.free(read);
    try std.testing.expect(std.mem.indexOf(u8, read, "over the share") != null);

    const absolute_path = try std.fs.path.join(a, &.{ share, "abs.txt" });
    defer a.free(absolute_path);
    const absolute = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(.{ .file_path = absolute_path, .content = "x" }, .{})});
    defer a.free(absolute);
    try std.testing.expectError(error.UnsupportedNetworkPath, core.tools_write.execute(&ctx, absolute));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "abs.txt", .{}));
}
