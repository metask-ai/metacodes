//! 可移植 shell 抽象 —— shell 选择 + exec 参数。
//!
//! - POSIX:`/bin/sh -c <cmd>`
//! - Windows:装了 Git Bash 就用 `bash.exe -c <cmd>`;否则 `pwsh`/`powershell -NoProfile -NonInteractive -Command <cmd>`,兜底 `cmd /c <cmd>`
//!
//! 平台化工具描述在 tools/descriptions.zig。
//! 危险命令防护(PowerShell/cmd 等价)在 tools/shell_lex.zig validateWindows。

const std = @import("std");
const platform = @import("platform");
const pfs = platform.fs;
const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;
const win = std.os.windows;

pub const ShellType = enum { sh, bash, powershell, cmd };

pub const Shell = struct {
    kind: ShellType,
    /// shell 可执行路径(静态 well-known 字符串,进程生命周期有效)。
    path: [*:0]const u8,

    pub fn name(self: Shell) []const u8 {
        return switch (self.kind) {
            .sh => "sh",
            .bash => "bash",
            .powershell => "powershell",
            .cmd => "cmd",
        };
    }
};

// Windows 系统自带 shell 固定路径。powershell.exe(Windows PowerShell 5.1)Win10+ 必有;
// pwsh.exe(PowerShell 7)需单独装,有则优先(体验更好);cmd.exe 永远存在,终极兜底。
const PWSH7 = "C:\\Program Files\\PowerShell\\7\\pwsh.exe";
const WINPS = "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe";
const WINCMD = "C:\\Windows\\System32\\cmd.exe";
const GIT_BASH_INSTALLS = [_][:0]const u8{
    "C:\\Program Files\\Git\\bin\\bash.exe",
    "C:\\Program Files (x86)\\Git\\bin\\bash.exe",
};

// 检测结果缓存:一个进程内 shell 不变,避免每条 Bash 命令重复探测。并发工具线程会并发调
// detectDefault:快路径读 atomic 标志(release/acquire),首次检测在锁内只做一次,
// git_bash_path_buf 写完后不再改动。
var cache_done = std.atomic.Value(bool).init(false);
var cache_mutex: platform.sync.Mutex = .{};
var cached_shell: Shell = undefined;
var git_bash_path_buf: [std.fs.max_path_bytes]u8 = undefined;

pub fn detectDefault() Shell {
    if (cache_done.load(.acquire)) return cached_shell;
    cache_mutex.lock();
    defer cache_mutex.unlock();
    if (!cache_done.load(.monotonic)) {
        cached_shell = detectUncached();
        cache_done.store(true, .release);
    }
    return cached_shell;
}

fn detectUncached() Shell {
    if (is_windows) {
        var git_exe_buf: [platform.exe_lookup.max_exe_path_bytes]u8 = undefined;
        return selectWindows(.{
            .git_bash_env = platform.paths.gitBashEnv(),
            .git_exe = platform.exe_lookup.lookup("git", &git_exe_buf),
            .exists = fileExists,
        }, &git_bash_path_buf);
    }
    return .{ .kind = .sh, .path = "/bin/sh" };
}

pub const WindowsInstall = struct {
    git_bash_env: ?[]const u8,
    git_exe: ?[]const u8,
    exists: *const fn ([:0]const u8) bool,
};

pub fn selectWindows(install: WindowsInstall, path_buf: []u8) Shell {
    if (gitBashPath(install, path_buf)) |path| return .{ .kind = .bash, .path = path.ptr };
    if (install.exists(PWSH7)) return .{ .kind = .powershell, .path = PWSH7 };
    if (install.exists(WINPS)) return .{ .kind = .powershell, .path = WINPS };
    return .{ .kind = .cmd, .path = WINCMD };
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

/// 把命令拼成 exec argv(复刻 codex derive_exec_args)。写进 out(尾部 null 填充);
/// 调用方把整个 out[0..] 传给 spawn(spawn 遇 null 即停,多余槽位无害)。out 至少 [6]。
/// - Sh/Bash:`[sh, "-c", cmd, null, ...]`
/// - PowerShell:`[ps, "-NoProfile", "-NonInteractive", "-Command", cmd, null]`
///   -NoProfile:不加载用户配置(快+纯净);-NonInteractive:cmdlet 遇确认提示直接失败而非
///   挂到超时(子进程无可用 stdin,交互提示会死等)。
/// - Cmd:`[cmd, "/c", cmd, null, ...]`
pub fn deriveExecArgs(shell: Shell, command_z: [*:0]const u8, out: *[6]?[*:0]const u8) void {
    switch (shell.kind) {
        .sh, .bash => out.* = .{ shell.path, "-c", command_z, null, null, null },
        .powershell => out.* = .{ shell.path, "-NoProfile", "-NonInteractive", "-Command", command_z, null },
        .cmd => out.* = .{ shell.path, "/c", command_z, null, null, null },
    }
}

/// 为 shell 准备最终要跑的命令串(caller free)。PowerShell:前置强制 UTF-8 输出编码——
/// Windows PowerShell 5.1 默认按控制台 OEM 代码页/UTF-16 输出,原样喂给 JSON(按 UTF-8 编码)
/// 会对非 ASCII(CJK/带音符文件名/框线字符)产生乱码或 stringify 失败(Linus finding 2)。
/// cmd:chcp 65001 切 UTF-8 代码页。sh/bash:原样(已 UTF-8)。
pub fn wrapCommand(allocator: std.mem.Allocator, shell: Shell, command: []const u8) ![:0]u8 {
    return switch (shell.kind) {
        .powershell => std.fmt.allocPrintSentinel(allocator, "[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; $OutputEncoding=[System.Text.Encoding]::UTF8; {s}", .{command}, 0),
        .cmd => std.fmt.allocPrintSentinel(allocator, "chcp 65001>nul & {s}", .{command}, 0),
        .sh, .bash => allocator.dupeZ(u8, command),
    };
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
    const s = selectWindows(install, &buf);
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

test "selectWindows: Git Bash comes before PowerShell and cmd" {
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

test "selectWindows: without Git Bash the order stays pwsh7, Windows PowerShell, cmd" {
    try expectSelected(.powershell, PWSH7, .{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{ PWSH7, WINPS }) });
    try expectSelected(.powershell, WINPS, .{ .git_bash_env = null, .git_exe = null, .exists = installedOnly(&.{WINPS}) });
    try expectSelected(.cmd, WINCMD, .{ .git_bash_env = null, .git_exe = "D:\\Git\\cmd\\git.exe", .exists = installedOnly(&.{}) });
}

test "deriveExecArgs: sh 走 -c" {
    const s = Shell{ .kind = .sh, .path = "/bin/sh" };
    var argv: [6]?[*:0]const u8 = undefined;
    deriveExecArgs(s, "echo hi", &argv);
    try testing.expectEqualStrings("/bin/sh", std.mem.span(argv[0].?));
    try testing.expectEqualStrings("-c", std.mem.span(argv[1].?));
    try testing.expectEqualStrings("echo hi", std.mem.span(argv[2].?));
    try testing.expect(argv[3] == null);
}

test "deriveExecArgs: powershell 走 -NoProfile -NonInteractive -Command" {
    const s = Shell{ .kind = .powershell, .path = "powershell.exe" };
    var argv: [6]?[*:0]const u8 = undefined;
    deriveExecArgs(s, "Get-ChildItem", &argv);
    try testing.expectEqualStrings("-NoProfile", std.mem.span(argv[1].?));
    try testing.expectEqualStrings("-NonInteractive", std.mem.span(argv[2].?));
    try testing.expectEqualStrings("-Command", std.mem.span(argv[3].?));
    try testing.expectEqualStrings("Get-ChildItem", std.mem.span(argv[4].?));
    try testing.expect(argv[5] == null);
}

test "deriveExecArgs: cmd 走 /c" {
    const s = Shell{ .kind = .cmd, .path = "cmd.exe" };
    var argv: [6]?[*:0]const u8 = undefined;
    deriveExecArgs(s, "dir", &argv);
    try testing.expectEqualStrings("/c", std.mem.span(argv[1].?));
    try testing.expectEqualStrings("dir", std.mem.span(argv[2].?));
    try testing.expect(argv[3] == null);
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
