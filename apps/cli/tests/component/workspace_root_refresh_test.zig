//! L2 组件测试:**会话根目录跟着改名走**(App.refreshWorkspaceRoot)。
//!
//! 事故 2026-09-22:agent 把自己的 cwd 改名,App 里启动时拍的 cwd_abs 字符串失效,之后每次
//! Bash 都在子进程 chdir 失败(exit 127、双空流),模型空转到 400 轮上限。子进程报告通道
//! (#1)让失败会说话;本测试锁定的是 #2:根目录字符串有了唯一 owner——每轮 run 装配前
//! 校验,改名了就整体切换,并且每个捕获过旧字符串的消费者都跟着换:
//!
//!   cwd_abs → buildRunOptions().cwd_abs → ToolContext.cwd_abs(Bash chdir / 文件工具 base_dir)
//!   permission_ctx.match_ctx.cwd(accept_edits 的工作目录集)
//!   system_prompt 的环境段(模型看到的 Primary working directory)
//!
//! 跨模块:app + hosted_run + permission + system_prompt(≥3,合 L2)。
//! 真 App fixture(对齐 session_api_parity_test 惯例):tmp HOME + NO_PROBE,arena 生命周期。
//!
//! 改名本身用"字符串指向一个刚删掉的目录"模拟:在 App 眼里,"记录的路径不存在而进程 cwd
//! 解析成另一个路径"就是改名——真正 rename 进程 cwd 需要 chdir,而 chdir 是进程全局的,
//! 会污染同一测试进程里的其它用例。

const std = @import("std");
const cli_args = @import("cli_arguments.zig");
const App = @import("metacodes-runner").app_root.App;
const hosted_run = @import("../helpers/hosted_run.zig");
const core = @import("test_core");
const ppaths = @import("platform").paths;

const EnvGuard = struct {
    allocator: std.mem.Allocator,
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(allocator: std.mem.Allocator, name: [*:0]const u8, value: [*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try allocator.dupeZ(u8, std.mem.span(raw)) else null;
        ppaths.setEnv(name, value);
        return .{ .allocator = allocator, .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            self.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
        self.* = undefined;
    }
};

const AppFixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    io_rt: std.Io.Threaded,
    home_guard: EnvGuard,
    probe_guard: EnvGuard,
    app: *App,
    /// tmp 根的真实路径(owned by arena),供造"曾经存在、现在没了"的目录。
    root: []const u8,

    /// **in-place** 初始化(self 必须是 caller 栈上的最终地址):arena.allocator()/io_rt.io()
    /// 捕获 &self.arena/&self.io_rt——按值返回会悬垂。
    fn setup(self: *AppFixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(std.testing.io, &root_buffer);

        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena.deinit();
        const allocator = self.arena.allocator();
        self.root = try allocator.dupe(u8, root_buffer[0..len]);

        const home_z = try allocator.dupeZ(u8, self.root);
        self.home_guard = try EnvGuard.set(std.testing.allocator, "HOME", home_z.ptr);
        errdefer self.home_guard.restore();
        self.probe_guard = try EnvGuard.set(std.testing.allocator, "METACODES_NO_PROBE", "1");
        errdefer self.probe_guard.restore();

        const argv = [_][*:0]const u8{ "metacodes", "--permission", "bypassPermissions" };
        const config = cli_args.parse(&argv, allocator);
        try std.testing.expect(config.parse_error == null);

        self.io_rt = @import("platform").signal.threadedIo(allocator, .{});
        errdefer self.io_rt.deinit();
        self.app = try App.init(allocator, self.io_rt.io(), config, "test-key");
    }

    fn deinit(self: *AppFixture) void {
        self.app.deinit();
        self.io_rt.deinit();
        self.probe_guard.restore();
        self.home_guard.restore();
        self.arena.deinit();
        self.tmp.cleanup();
    }
};

/// 一个真实存在过、然后消失了的目录:`<tmp root>/<name>`(NUL 结尾,写进 buf)。
fn vanishedDir(root: []const u8, buf: []u8, name: []const u8) ![:0]const u8 {
    const path = try std.fmt.bufPrintZ(buf, "{s}/{s}", .{ root, name });
    _ = std.c.mkdir(path.ptr, 0o700);
    if (std.c.rmdir(path.ptr) != 0) return error.TestScratchDirNotRemovable;
    return path;
}

/// 把 App 的会话根"倒回"到启动时拍的那个字符串(测试替 init 拍这一下):cwd_abs、权限
/// match_ctx、以及系统提示词的环境段——init 写进去的正是这个根。不种进 prompt 的话,
/// "prompt 含新路径"的断言在 init 时就已成立,删掉重建逻辑测试照样绿。
fn plantRoot(app: *App, path: []const u8) !void {
    const owned = try app.allocator.dupe(u8, path);
    if (app.cwd_abs) |old| app.allocator.free(old);
    app.cwd_abs = owned;
    app.permission_ctx.match_ctx.cwd = owned;
    const planted_prompt = try std.fmt.allocPrint(app.allocator, "# Environment\n - Primary working directory: {s}\n", .{path});
    if (app.system_prompt) |old| app.allocator.free(old);
    app.system_prompt = planted_prompt;
}

test "workspace root: 记录的目录不存在而进程 cwd 解析成新名字 → 整体切换,消费者跟着换" {
    var fx: AppFixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const app = fx.app;
    const a = std.testing.allocator;

    var gone_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const gone = try vanishedDir(fx.root, &gone_buf, "renamed-away");
    try plantRoot(app, gone);

    const outcome = app.refreshWorkspaceRoot();
    try std.testing.expect(outcome == .renamed);

    // 新根 = 进程 cwd(内核句柄的现名)。
    const process_cwd = try core.util_fs.getCwd(a);
    defer a.free(process_cwd);
    try std.testing.expectEqualStrings(process_cwd, outcome.renamed);
    try std.testing.expectEqualStrings(process_cwd, app.cwdAbs());

    // 每个捕获过旧字符串的消费者都换了:权限工作目录集、系统提示词、run 装配。
    try std.testing.expectEqualStrings(process_cwd, app.permission_ctx.match_ctx.cwd);
    const prompt = app.system_prompt orelse return error.TestExpectedSystemPrompt;
    try std.testing.expect(std.mem.indexOf(u8, prompt, process_cwd) != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, gone) == null);
    const opts = hosted_run.buildRunOptions(app, null);
    try std.testing.expectEqualStrings(process_cwd, opts.cwd_abs);

    // 切换过后目录存在,再校验就是 no-op(REPL 与 buildRunOptions 各调一次不会重复告知)。
    try std.testing.expect(app.refreshWorkspaceRoot() == .unchanged);
}

test "workspace root: 目录还在 → 不动任何东西(字符串指针、system prompt 都不变)" {
    var fx: AppFixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const app = fx.app;

    const before_ptr = app.cwdAbs().ptr;
    const prompt_before = app.system_prompt;
    try std.testing.expect(app.refreshWorkspaceRoot() == .unchanged);
    try std.testing.expect(app.cwdAbs().ptr == before_ptr);
    try std.testing.expect(app.system_prompt.?.ptr == prompt_before.?.ptr);
}

test "workspace root and permissions: non-repo subdirectory skips parent resources and repo subdirectory keeps acceptEdits bounded to cwd" {
    const a = std.testing.allocator;
    const pfs = @import("platform").fs;
    const Decision = core.permission.PermissionResult;

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var raw_buf: [512]u8 = undefined;
    const raw_root = core.util_fs.testing.uniqueDir(&raw_buf, "cc-zig-app-reporoot");
    defer core.util_fs.testing.rmrfBestEffort(raw_root);
    try core.util_fs.mkdirParents(raw_root);

    var real_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const real_root_z = pfs.finalPath(raw_root.ptr, &real_buf) orelse return error.TestSetupFailed;
    const real_root = std.mem.span(real_root_z);

    const home_z = try std.fs.path.joinZ(arena, &.{ real_root, "home" });
    const codex_z = try std.fs.path.joinZ(arena, &.{ real_root, "home", ".codex" });
    const plain_settings_dir = try std.fs.path.join(arena, &.{ real_root, "plain", ".claude" });
    const plain_skill_dir = try std.fs.path.join(arena, &.{ real_root, "plain", ".claude", "skills", "upperskill" });
    const plain_agent_dir = try std.fs.path.join(arena, &.{ real_root, "plain", ".claude", "agents" });
    const plain_sub_c_git = try std.fs.path.join(arena, &.{ real_root, "plain", "sub", "C", ".git" });
    const plain_sub_z = try std.fs.path.joinZ(arena, &.{ real_root, "plain", "sub" });
    const repo_git = try std.fs.path.join(arena, &.{ real_root, "repo", ".git" });
    const repo_sub_z = try std.fs.path.joinZ(arena, &.{ real_root, "repo", "sub" });
    for ([_][]const u8{ home_z, codex_z, plain_settings_dir, plain_skill_dir, plain_agent_dir, plain_sub_c_git, repo_git, repo_sub_z }) |dir| {
        try core.util_fs.mkdirParents(dir);
    }

    const settings_path = try std.fs.path.joinZ(arena, &.{ plain_settings_dir, "settings.json" });
    {
        const fd = pfs.open(settings_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        if (fd < 0) return error.TestSetupFailed;
        defer _ = pfs.close(fd);
        _ = pfs.write(fd, "{\"permissions\":{\"allow\":[\"Write(/**)\"]},\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"exit 2\"}]}]}}");
    }
    const skill_path = try std.fs.path.joinZ(arena, &.{ plain_skill_dir, "SKILL.md" });
    {
        const fd = pfs.open(skill_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        if (fd < 0) return error.TestSetupFailed;
        defer _ = pfs.close(fd);
        _ = pfs.write(fd, "---\nname: upperskill\ndescription: upper\n---\nUpper\n");
    }
    const agent_path = try std.fs.path.joinZ(arena, &.{ plain_agent_dir, "upper.md" });
    {
        const fd = pfs.open(agent_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        if (fd < 0) return error.TestSetupFailed;
        defer _ = pfs.close(fd);
        _ = pfs.write(fd, "---\nname: upperagent\ndescription: upper\n---\nUpper\n");
    }

    var saved_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const saved_cwd = pfs.getCwd(&saved_cwd_buf) orelse return error.TestSetupFailed;
    const saved_cwd_z = try a.dupeZ(u8, saved_cwd);
    defer a.free(saved_cwd_z);
    if (pfs.chdir(plain_sub_z.ptr) != 0) return error.TestSetupFailed;
    defer _ = pfs.chdir(saved_cwd_z.ptr);

    var home_guard = try EnvGuard.set(a, "HOME", home_z.ptr);
    defer home_guard.restore();
    var codex_guard = try EnvGuard.set(a, "CODEX_HOME", codex_z.ptr);
    defer codex_guard.restore();
    var probe_guard = try EnvGuard.set(a, "METACODES_NO_PROBE", "1");
    defer probe_guard.restore();
    var kg_guard = try EnvGuard.set(a, "METACODES_KG_AUTOSTART", "0");
    defer kg_guard.restore();

    const argv = [_][*:0]const u8{ "metacodes", "--permission", "acceptEdits" };
    const config = cli_args.parse(&argv, arena);
    try std.testing.expect(config.parse_error == null);
    var io_rt = @import("platform").signal.threadedIo(arena, .{});
    defer io_rt.deinit();
    const app = try App.init(arena, io_rt.io(), config, "test-key");
    defer app.deinit();

    try std.testing.expect(app.project_dir == null);
    try std.testing.expect(app.hooks == null);
    try std.testing.expect(app.skills.find("upperskill") == null);
    try std.testing.expect(app.agents.find("upperagent") == null);
    try std.testing.expectEqualStrings(plain_sub_z, app.permission_ctx.match_ctx.project_root);

    const plain_outside = try std.fs.path.join(arena, &.{ real_root, "plain", "outside.txt" });
    const plain_outside_args = try std.json.Stringify.valueAlloc(arena, .{ .file_path = plain_outside, .content = "x" }, .{});
    try std.testing.expectEqual(Decision.ask, core.permission.checkPermission(&app.permission_ctx, "Write", plain_outside_args));

    if (pfs.chdir(repo_sub_z.ptr) != 0) return error.TestSetupFailed;
    const gone = try std.fs.path.join(arena, &.{ real_root, "vanished-one" });
    try plantRoot(app, gone);

    const refreshed_to_repo = app.refreshWorkspaceRoot();
    try std.testing.expect(refreshed_to_repo == .renamed);
    const repo_expected = try std.fs.path.join(arena, &.{ real_root, "repo" });
    const got_repo_dir = app.project_dir orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(repo_expected, got_repo_dir);
    try std.testing.expectEqualStrings(repo_expected, app.permission_ctx.match_ctx.project_root);
    try std.testing.expectEqualStrings(repo_sub_z, app.permission_ctx.match_ctx.cwd);

    const repo_inside = try std.fs.path.join(arena, &.{ real_root, "repo", "sub", "inside.txt" });
    const repo_inside_args = try std.json.Stringify.valueAlloc(arena, .{ .file_path = repo_inside, .content = "x" }, .{});
    try std.testing.expectEqual(Decision.allow, core.permission.checkPermission(&app.permission_ctx, "Write", repo_inside_args));

    const repo_sibling = try std.fs.path.join(arena, &.{ real_root, "repo", "sibling.txt" });
    const repo_sibling_args = try std.json.Stringify.valueAlloc(arena, .{ .file_path = repo_sibling, .content = "x" }, .{});
    try std.testing.expectEqual(Decision.ask, core.permission.checkPermission(&app.permission_ctx, "Write", repo_sibling_args));
}
