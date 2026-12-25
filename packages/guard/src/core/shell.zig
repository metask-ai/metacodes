//! 可移植 shell 抽象 —— shell 选择 + exec 参数。
//!
//! - POSIX:`/bin/sh -c <cmd>`;没有 `/bin/sh` 时用附带的 BusyBox(`busybox env -u BB_OVERRIDE_APPLETS sh -c <cmd>`)
//! - Windows:装了 Git Bash 就用 `bash.exe -c <cmd>`;否则用附带的 BusyBox;再否则 `pwsh`/`powershell -NoProfile -NonInteractive -Command <cmd>`,兜底 `cmd /c <cmd>`
//!
//! 平台化工具描述在 tools/descriptions.zig。
//! 危险命令防护(PowerShell/cmd 等价)在 tools/shell_lex.zig validateWindows。

const std = @import("std");
const platform = @import("platform");
const pfs = platform.fs;
const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;
const toolchain = @import("metacodes-base").util.toolchain;
const win = std.os.windows;

pub const ShellType = enum { sh, bash, busybox, powershell, cmd };

pub const Shell = struct {
    kind: ShellType,
    /// shell 可执行路径(静态 well-known 字符串,进程生命周期有效)。
    path: [*:0]const u8,

    pub fn name(self: Shell) []const u8 {
        return switch (self.kind) {
            .sh => "sh",
            .bash => "bash",
            .busybox => "busybox",
            .powershell => "powershell",
            .cmd => "cmd",
        };
    }
};

// Windows 系统自带 shell 固定路径。powershell.exe(Windows PowerShell 5.1)Win10+ 必有;
// pwsh.exe(PowerShell 7)需单独装,有则优先(体验更好);cmd.exe 永远存在,终极兜底。
pub const PWSH7 = "C:\\Program Files\\PowerShell\\7\\pwsh.exe";
pub const WINPS = "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe";
const WINCMD = "C:\\Windows\\System32\\cmd.exe";
const GIT_BASH_INSTALLS = [_][:0]const u8{
    "C:\\Program Files\\Git\\bin\\bash.exe",
    "C:\\Program Files (x86)\\Git\\bin\\bash.exe",
};

// 检测结果缓存:一个进程内 shell 不变,避免每条命令重复探测。并发工具线程会并发读:快路径读
// atomic 标志(release/acquire),首次检测在锁内只做一次,git_bash_path_buf 写完后不再改动。
var cache_done = std.atomic.Value(bool).init(false);
var cache_mutex: platform.sync.Mutex = .{};
var cached: Detected = undefined;
var git_bash_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var pwsh_path_buf: [platform.exe_lookup.max_exe_path_bytes:0]u8 = undefined;

pub const Detected = struct {
    system: Shell,
    bash_tool: Shell,
    hooks: HookShells,
};

pub const HookShells = struct {
    sh: ?Shell,
    powershell: ?Shell,
};

pub fn detectHookShells() HookShells {
    return detected().hooks;
}

pub fn detectDefault() Shell {
    return detected().system;
}

pub var test_bash_tool_override: if (builtin.is_test) ?Shell else void =
    if (builtin.is_test) null else {};

pub fn detectBashTool() Shell {
    if (comptime builtin.is_test) {
        if (test_bash_tool_override) |forced| return forced;
    }
    return detected().bash_tool;
}

fn detected() Detected {
    if (cache_done.load(.acquire)) return cached;
    cache_mutex.lock();
    defer cache_mutex.unlock();
    if (!cache_done.load(.monotonic)) {
        cached = detectUncached();
        cache_done.store(true, .release);
    }
    return cached;
}

fn detectUncached() Detected {
    if (is_windows) {
        var git_exe_buf: [platform.exe_lookup.max_exe_path_bytes]u8 = undefined;
        return selectWindows(.{
            .git_bash_env = platform.paths.gitBashEnv(),
            .git_exe = platform.exe_lookup.lookup("git", &git_exe_buf),
            .exists = fileExists,
            .busybox = busyboxPtr(),
        }, &git_bash_path_buf);
    }
    return selectPosix(.{ .exists = fileExists, .busybox = busyboxPtr(), .pwsh = pwshOnPath() });
}

fn pwshOnPath() ?[*:0]const u8 {
    const found = platform.exe_lookup.lookup("pwsh", pwsh_path_buf[0..pwsh_path_buf.len]) orelse return null;
    pwsh_path_buf[found.len] = 0;
    return pwsh_path_buf[0..found.len :0].ptr;
}

fn busyboxPtr() ?[*:0]const u8 {
    return if (toolchain.busyboxPath()) |path| path.ptr else null;
}

pub const PosixInstall = struct {
    exists: *const fn ([:0]const u8) bool,
    busybox: ?[*:0]const u8,
    pwsh: ?[*:0]const u8 = null,
};

pub fn selectPosix(install: PosixInstall) Detected {
    const sh: Shell = .{ .kind = .sh, .path = "/bin/sh" };
    const shell: Shell = if (install.exists("/bin/sh"))
        sh
    else if (install.busybox) |path|
        .{ .kind = .busybox, .path = path }
    else
        sh;
    const powershell: ?Shell = if (install.pwsh) |path| .{ .kind = .powershell, .path = path } else null;
    return .{ .system = shell, .bash_tool = shell, .hooks = .{ .sh = shell, .powershell = powershell } };
}

pub const WindowsInstall = struct {
    git_bash_env: ?[]const u8,
    git_exe: ?[]const u8,
    exists: *const fn ([:0]const u8) bool,
    busybox: ?[*:0]const u8 = null,
};

pub fn selectWindows(install: WindowsInstall, path_buf: []u8) Detected {
    const powershell: ?Shell = if (install.exists(PWSH7))
        .{ .kind = .powershell, .path = PWSH7 }
    else if (install.exists(WINPS))
        .{ .kind = .powershell, .path = WINPS }
    else
        null;
    const system: Shell = powershell orelse .{ .kind = .cmd, .path = WINCMD };
    const hook_sh: ?Shell = if (gitBashPath(install, path_buf)) |path|
        .{ .kind = .bash, .path = path.ptr }
    else if (install.busybox) |path|
        .{ .kind = .busybox, .path = path }
    else
        null;
    return .{ .system = system, .bash_tool = hook_sh orelse system, .hooks = .{ .sh = hook_sh, .powershell = powershell } };
}

fn gitBashPath(install: WindowsInstall, path_buf: []u8) ?[:0]const u8 {
    if (install.git_bash_env) |configured| {
        if (std.fs.path.isAbsoluteWindows(configured)) {
            if (std.fmt.bufPrintZ(path_buf, "{s}", .{configured})) |path| {
                if (install.exists(path)) return path;
            } else |_| {}
        }
    }
    for (GIT_BASH_INSTALLS) |path| {
        if (install.exists(path)) return path;
    }
    const git = install.git_exe orelse return null;
    const path = bashBesideGit(git, path_buf) orelse return null;
    return if (install.exists(path)) path else null;
}

fn bashBesideGit(git_exe: []const u8, path_buf: []u8) ?[:0]const u8 {
    if (!std.fs.path.isAbsoluteWindows(git_exe)) return null;
    const bin_dir = std.fs.path.dirnameWindows(git_exe) orelse return null;
    const install_dir = std.fs.path.dirnameWindows(bin_dir) orelse return null;
    return std.fmt.bufPrintZ(path_buf, "{s}\\bin\\bash.exe", .{install_dir}) catch null;
}

const git_tools_path = "export PATH=\"/mingw64/bin:/usr/bin:$PATH\"; ";

pub const ExecArgs = [8]?[*:0]const u8;

/// 把命令拼成 exec argv(复刻 codex derive_exec_args)。写进 out(尾部 null 填充);
/// 调用方把整个 out[0..] 传给 spawn(spawn 遇 null 即停,多余槽位无害)。
/// - Sh/Bash:`[sh, "-c", cmd, null, ...]`
/// - BusyBox:`[busybox, "env", "-u", "BB_OVERRIDE_APPLETS", "sh", "-c", cmd, null]`
/// - PowerShell:`[ps, "-NoProfile", "-NonInteractive", "-Command", cmd, null]`
///   -NoProfile:不加载用户配置(快+纯净);-NonInteractive:cmdlet 遇确认提示直接失败而非
///   挂到超时(子进程无可用 stdin,交互提示会死等)。
/// - Cmd:`[cmd, "/c", cmd, null, ...]`
pub fn deriveExecArgs(shell: Shell, command_z: [*:0]const u8, out: *ExecArgs) void {
    out.* = switch (shell.kind) {
        .sh, .bash => .{ shell.path, "-c", command_z, null, null, null, null, null },
        .busybox => .{ shell.path, "env", "-u", "BB_OVERRIDE_APPLETS", "sh", "-c", command_z, null },
        .powershell => .{ shell.path, "-NoProfile", "-NonInteractive", "-Command", command_z, null, null, null },
        .cmd => .{ shell.path, "/c", command_z, null, null, null, null, null },
    };
}

/// 为 shell 准备最终要跑的命令串(caller free)。PowerShell:前置强制 UTF-8 输出编码——
/// Windows PowerShell 5.1 默认按控制台 OEM 代码页/UTF-16 输出,原样喂给 JSON(按 UTF-8 编码)
/// 会对非 ASCII(CJK/带音符文件名/框线字符)产生乱码或 stringify 失败(Linus finding 2)。
/// cmd:chcp 65001 切 UTF-8 代码页。sh:原样(已 UTF-8)。bash(只在 Windows 检测到 Git Bash 时出现):
/// 前置 Git 的 /mingw64/bin 和 /usr/bin,不论选中哪个 bash.exe,命令名都先解析到 GNU 工具,
/// 与 bash_readonly 的只读判定一致,不会落到 Windows 自带的 sort/find。
pub fn wrapCommand(allocator: std.mem.Allocator, shell: Shell, command: []const u8) ![:0]u8 {
    return switch (shell.kind) {
        .powershell => std.fmt.allocPrintSentinel(allocator, "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; $OutputEncoding=[System.Text.Encoding]::UTF8; {s}", .{command}, 0),
        .cmd => std.fmt.allocPrintSentinel(allocator, "chcp 65001>nul & {s}", .{command}, 0),
        .sh, .busybox => allocator.dupeZ(u8, command),
        .bash => std.fmt.allocPrintSentinel(allocator, git_tools_path ++ "{s}", .{command}, 0),
    };
}

pub fn bashToolEnvironment(arena: std.mem.Allocator) error{OutOfMemory}!?[]const [:0]const u8 {
    const tools_dir = toolchain.bundledToolsDir() orelse return null;
    return try withPathAppended(arena, try platform.paths.environment(arena), tools_dir, if (is_windows) .windows else .posix);
}

pub const PathConvention = enum {
    posix,
    windows,

    fn separator(self: PathConvention) u8 {
        return switch (self) {
            .posix => ':',
            .windows => ';',
        };
    }

    fn namesPath(self: PathConvention, name: []const u8) bool {
        return switch (self) {
            .posix => std.mem.eql(u8, name, "PATH"),
            .windows => std.ascii.eqlIgnoreCase(name, "PATH"),
        };
    }
};

pub fn withPathAppended(
    arena: std.mem.Allocator,
    environment: []const [:0]const u8,
    dir: []const u8,
    convention: PathConvention,
) error{OutOfMemory}![]const [:0]const u8 {
    var out: std.ArrayList([:0]const u8) = try .initCapacity(arena, environment.len + 1);
    var appended = false;
    for (environment) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse {
            out.appendAssumeCapacity(entry);
            continue;
        };
        if (appended or eq == 0 or !convention.namesPath(entry[0..eq])) {
            out.appendAssumeCapacity(entry);
            continue;
        }
        const value = entry[eq + 1 ..];
        out.appendAssumeCapacity(if (value.len == 0)
            try std.fmt.allocPrintSentinel(arena, "{s}{s}", .{ entry, dir }, 0)
        else
            try std.fmt.allocPrintSentinel(arena, "{s}{c}{s}", .{ entry, convention.separator(), dir }, 0));
        appended = true;
    }
    if (!appended) out.appendAssumeCapacity(try std.fmt.allocPrintSentinel(arena, "PATH={s}", .{dir}, 0));
    return out.items;
}

// 存在性检测走 pfs.exists:Windows GetFileAttributesW(≠ INVALID),不打开文件——open-RDONLY 遇 ACL
// 读禁但可执行的系统二进制会误报"不存在"→ 错退 cmd(Linus finding 3);POSIX access(F_OK)。
fn fileExists(path: [:0]const u8) bool {
    return pfs.exists(path.ptr);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "detectDefault: POSIX 返回 /bin/sh" {
    if (is_windows) return;
    const s = detectDefault();
    try testing.expectEqual(ShellType.sh, s.kind);
    try testing.expectEqualStrings("/bin/sh", std.mem.span(s.path));
}

fn expectSelected(kind: ShellType, path: []const u8, install: WindowsInstall) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const s = selectWindows(install, &buf).bash_tool;
    try testing.expectEqual(kind, s.kind);
    try testing.expectEqualStrings(path, std.mem.span(s.path));
}

fn installedOnly(comptime installed: []const []const u8) *const fn ([:0]const u8) bool {
    return struct {
        fn exists(path: [:0]const u8) bool {
            for (installed) |p| {
                if (std.mem.eql(u8, p, path)) return true;
            }
            return false;
        }
    }.exists;
}

test "selectWindows: the Bash tool takes Git Bash before PowerShell and cmd" {
    const everything = installedOnly(&.{ "D:\\tools\\bash.exe", GIT_BASH_INSTALLS[0], GIT_BASH_INSTALLS[1], "D:\\Git\\bin\\bash.exe", PWSH7, WINPS });
    try expectSelected(.bash, "D:\\tools\\bash.exe", .{ .git_bash_env = "D:\\tools\\bash.exe", .git_exe = "D:\\Git\\cmd\\git.exe", .exists = everything });
    try expectSelected(.bash, GIT_BASH_INSTALLS[0], .{ .git_bash_env = null, .git_exe = "D:\\Git\\cmd\\git.exe", .exists = everything });
    try expectSelected(.bash, GIT_BASH_INSTALLS[1], .{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{ GIT_BASH_INSTALLS[1], PWSH7 }) });
    try expectSelected(.bash, "D:\\Git\\bin\\bash.exe", .{ .git_bash_env = null, .git_exe = "D:\\Git\\cmd\\git.exe", .exists = installedOnly(&.{ "D:\\Git\\bin\\bash.exe", PWSH7 }) });
}

test "selectWindows: a configured path that is missing or relative falls through" {
    const exists = installedOnly(&.{ GIT_BASH_INSTALLS[0], "bash.exe" });
    try expectSelected(.bash, GIT_BASH_INSTALLS[0], .{ .git_bash_env = "D:\\missing\\bash.exe", .git_exe = null, .exists = exists });
    try expectSelected(.bash, GIT_BASH_INSTALLS[0], .{ .git_bash_env = "bash.exe", .git_exe = null, .exists = exists });
}

test "selectWindows: git.exe outside an absolute install never names a bash" {
    const exists = installedOnly(&.{ "bin\\bash.exe", "\\bin\\bash.exe", PWSH7 });
    try expectSelected(.powershell, PWSH7, .{ .git_bash_env = null, .git_exe = "cmd\\git.exe", .exists = exists });
    try expectSelected(.powershell, PWSH7, .{ .git_bash_env = null, .git_exe = "D:\\Git\\cmd\\git.exe", .exists = exists });
}

test "selectWindows: the system shell for hooks and checks never becomes Git Bash" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const with_pwsh = selectWindows(.{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{ GIT_BASH_INSTALLS[0], PWSH7 }) }, &buf);
    try testing.expectEqual(ShellType.bash, with_pwsh.bash_tool.kind);
    try testing.expectEqualStrings(PWSH7, std.mem.span(with_pwsh.system.path));
    const cmd_only = selectWindows(.{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{GIT_BASH_INSTALLS[0]}) }, &buf);
    try testing.expectEqual(ShellType.cmd, cmd_only.system.kind);
}

test "selectWindows: without Git Bash the order stays pwsh7, Windows PowerShell, cmd" {
    try expectSelected(.powershell, PWSH7, .{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{ PWSH7, WINPS }) });
    try expectSelected(.powershell, WINPS, .{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{WINPS}) });
    try expectSelected(.cmd, WINCMD, .{ .git_bash_env = null, .git_exe = "D:\\Git\\cmd\\git.exe", .exists = installedOnly(&.{}) });
}

test "deriveExecArgs: sh 走 -c" {
    const s = Shell{ .kind = .sh, .path = "/bin/sh" };
    var argv: ExecArgs = undefined;
    deriveExecArgs(s, "echo hi", &argv);
    try testing.expectEqualStrings("/bin/sh", std.mem.span(argv[0].?));
    try testing.expectEqualStrings("-c", std.mem.span(argv[1].?));
    try testing.expectEqualStrings("echo hi", std.mem.span(argv[2].?));
    try testing.expect(argv[3] == null);
}

test "deriveExecArgs: powershell 走 -NoProfile -NonInteractive -Command" {
    const s = Shell{ .kind = .powershell, .path = "powershell.exe" };
    var argv: ExecArgs = undefined;
    deriveExecArgs(s, "Get-ChildItem", &argv);
    try testing.expectEqualStrings("-NoProfile", std.mem.span(argv[1].?));
    try testing.expectEqualStrings("-NonInteractive", std.mem.span(argv[2].?));
    try testing.expectEqualStrings("-Command", std.mem.span(argv[3].?));
    try testing.expectEqualStrings("Get-ChildItem", std.mem.span(argv[4].?));
    try testing.expect(argv[5] == null);
}

test "deriveExecArgs: cmd 走 /c" {
    const s = Shell{ .kind = .cmd, .path = "cmd.exe" };
    var argv: ExecArgs = undefined;
    deriveExecArgs(s, "dir", &argv);
    try testing.expectEqualStrings("/c", std.mem.span(argv[1].?));
    try testing.expectEqualStrings("dir", std.mem.span(argv[2].?));
    try testing.expect(argv[3] == null);
}

test "wrapCommand: Git Bash resolves command names to Git's GNU tools first" {
    const a = testing.allocator;
    const bash = Shell{ .kind = .bash, .path = "D:\\tools\\usr\\bin\\bash.exe" };
    const w = try wrapCommand(a, bash, "sort //O out.txt in.txt");
    defer a.free(w);
    try testing.expectEqualStrings("export PATH=\"/mingw64/bin:/usr/bin:$PATH\"; sort //O out.txt in.txt", w);
}

test "wrapCommand: powershell 前置 UTF-8 编码;sh 原样" {
    const a = testing.allocator;
    const ps = Shell{ .kind = .powershell, .path = "powershell.exe" };
    const w = try wrapCommand(a, ps, "Get-ChildItem");
    defer a.free(w);
    try testing.expect(std.mem.indexOf(u8, w, "OutputEncoding") != null);
    try testing.expect(std.mem.endsWith(u8, w, "Get-ChildItem"));

    const sh = Shell{ .kind = .sh, .path = "/bin/sh" };
    const w2 = try wrapCommand(a, sh, "echo hi");
    defer a.free(w2);
    try testing.expectEqualStrings("echo hi", w2);
}

test "selectWindows: without Git Bash the bundled BusyBox comes before PowerShell and cmd" {
    const busybox = "C:\\metacodes\\bin\\busybox.exe";
    try expectSelected(.busybox, busybox, .{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{ PWSH7, WINPS }), .busybox = busybox });
    try expectSelected(.busybox, busybox, .{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{}), .busybox = busybox });
    try expectSelected(.bash, GIT_BASH_INSTALLS[0], .{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{ GIT_BASH_INSTALLS[0], PWSH7 }), .busybox = busybox });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const selected = selectWindows(.{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{PWSH7}), .busybox = busybox }, &buf);
    try testing.expectEqual(ShellType.powershell, selected.system.kind);
}

test "selectPosix: /bin/sh first, the bundled BusyBox only when it is missing" {
    const busybox = "/opt/metacodes/bin/busybox";
    const with_sh = selectPosix(.{ .exists = installedOnly(&.{"/bin/sh"}), .busybox = busybox });
    try testing.expectEqual(ShellType.sh, with_sh.bash_tool.kind);
    try testing.expectEqual(ShellType.sh, with_sh.system.kind);
    const without_sh = selectPosix(.{ .exists = installedOnly(&.{}), .busybox = busybox });
    try testing.expectEqual(ShellType.busybox, without_sh.bash_tool.kind);
    try testing.expectEqualStrings(busybox, std.mem.span(without_sh.bash_tool.path));
    try testing.expectEqual(ShellType.busybox, without_sh.system.kind);
    const nothing = selectPosix(.{ .exists = installedOnly(&.{}), .busybox = null });
    try testing.expectEqualStrings("/bin/sh", std.mem.span(nothing.bash_tool.path));
}

test "deriveExecArgs: busybox runs its own sh with applet overrides removed" {
    const s = Shell{ .kind = .busybox, .path = "/opt/metacodes/bin/busybox" };
    var argv: ExecArgs = undefined;
    deriveExecArgs(s, "find . -name x", &argv);
    const expected = [_][]const u8{ "/opt/metacodes/bin/busybox", "env", "-u", "BB_OVERRIDE_APPLETS", "sh", "-c", "find . -name x" };
    for (expected, 0..) |arg, index| try testing.expectEqualStrings(arg, std.mem.span(argv[index].?));
    try testing.expect(argv[7] == null);
    const w = try wrapCommand(testing.allocator, s, "echo hi");
    defer testing.allocator.free(w);
    try testing.expectEqualStrings("echo hi", w);
}

test "withPathAppended: the bundled tools directory goes last on PATH" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const env = [_][:0]const u8{ "HOME=/home/u", "PATH=/usr/bin:/bin", "LANG=C" };
    const out = try withPathAppended(arena, &env, "/opt/metacodes/bin", .posix);
    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings("HOME=/home/u", out[0]);
    try testing.expectEqualStrings("PATH=/usr/bin:/bin:/opt/metacodes/bin", out[1]);
    try testing.expectEqualStrings("LANG=C", out[2]);
}

test "withPathAppended: Windows matches Path case-insensitively and separates with ;" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const env = [_][:0]const u8{ "=C:=C:\\work", "Path=C:\\Windows\\System32", "PATHEXT=.EXE" };
    const out = try withPathAppended(arena, &env, "C:\\metacodes\\bin", .windows);
    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings("=C:=C:\\work", out[0]);
    try testing.expectEqualStrings("Path=C:\\Windows\\System32;C:\\metacodes\\bin", out[1]);
    try testing.expectEqualStrings("PATHEXT=.EXE", out[2]);
}

test "withPathAppended: a missing or empty PATH becomes the tools directory alone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const missing = try withPathAppended(arena, &.{"HOME=/home/u"}, "/opt/metacodes/bin", .posix);
    try testing.expectEqualStrings("PATH=/opt/metacodes/bin", missing[1]);
    const empty = try withPathAppended(arena, &.{"PATH="}, "/opt/metacodes/bin", .posix);
    try testing.expectEqualStrings("PATH=/opt/metacodes/bin", empty[0]);
}

test "withPathAppended: POSIX leaves a lowercase path variable alone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try withPathAppended(arena, &.{ "path=/x", "PATH=/usr/bin" }, "/opt/metacodes/bin", .posix);
    try testing.expectEqualStrings("path=/x", out[0]);
    try testing.expectEqualStrings("PATH=/usr/bin:/opt/metacodes/bin", out[1]);
}

test "bashToolEnvironment: inherits unchanged without a bundled tools directory" {
    if (toolchain.bundledToolsDir() != null) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect(try bashToolEnvironment(arena_state.allocator()) == null);
}

test "selectWindows: hooks take Git Bash, then the bundled BusyBox, and keep PowerShell apart; cmd is never a hook shell" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const busybox = "C:\\metacodes\\bin\\busybox.exe";
    const everything = selectWindows(.{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{ GIT_BASH_INSTALLS[0], PWSH7, WINPS }), .busybox = busybox }, &buf);
    try testing.expectEqual(ShellType.bash, everything.hooks.sh.?.kind);
    try testing.expectEqualStrings(PWSH7, std.mem.span(everything.hooks.powershell.?.path));
    const bundled = selectWindows(.{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{WINPS}), .busybox = busybox }, &buf);
    try testing.expectEqual(ShellType.busybox, bundled.hooks.sh.?.kind);
    try testing.expectEqualStrings(WINPS, std.mem.span(bundled.hooks.powershell.?.path));
    const powershell_only = selectWindows(.{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{PWSH7}) }, &buf);
    try testing.expect(powershell_only.hooks.sh == null);
    try testing.expectEqual(ShellType.powershell, powershell_only.hooks.powershell.?.kind);
    const bare = selectWindows(.{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{}) }, &buf);
    try testing.expect(bare.hooks.sh == null);
    try testing.expect(bare.hooks.powershell == null);
    try testing.expectEqual(ShellType.cmd, bare.system.kind);
}

test "selectPosix: hooks run in the sh the Bash tool uses; PowerShell is pwsh from PATH or nothing" {
    const with_pwsh = selectPosix(.{ .exists = installedOnly(&.{"/bin/sh"}), .busybox = null, .pwsh = "/usr/local/bin/pwsh" });
    try testing.expectEqualStrings("/bin/sh", std.mem.span(with_pwsh.hooks.sh.?.path));
    try testing.expectEqualStrings("/usr/local/bin/pwsh", std.mem.span(with_pwsh.hooks.powershell.?.path));
    const without = selectPosix(.{ .exists = installedOnly(&.{}), .busybox = "/opt/metacodes/bin/busybox" });
    try testing.expectEqual(ShellType.busybox, without.hooks.sh.?.kind);
    try testing.expect(without.hooks.powershell == null);
}
