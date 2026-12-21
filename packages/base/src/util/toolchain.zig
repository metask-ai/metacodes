//! 外部工具链路径解析。
//!
//! 目前职责：找可用的 ripgrep 二进制（rg / rg.exe）与相邻 Lean kernel。
//! 开发布局查找顺序：RG_BIN、AgentCore 动态库旁、PATH、可执行文件同目录、固定 fallback。
//! 发布布局查找顺序：RG_BIN、可执行文件同目录、AgentCore 动态库旁、PATH；不查询固定 fallback。
//! 动态库旁 = `<库目录>/rg`(SDK 包)或 `<库目录>/../bin/rg`(AgentCore bundle)。
//!
//! "可执行文件同目录"一律从 `platform.paths.selfExeRealPath`(已解 symlink 的物理路径)
//! 推导,与 KgClient 的 vendored tinykg 定位共用同一入口——经 `~/bin/metacodes` symlink
//! 启动时三者必须落到同一个 `<prefix>`,不能一个解 symlink 两个不解。
//!
//! 未命中返回 error.RipgrepNotFound。结果缓存(进程内不变;并发 Grep 线程安全)。

const std = @import("std");
const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;
const pfs = @import("platform").fs;
const platform_paths = @import("platform").paths;
const sync = @import("platform").sync;

const RG_NAME = if (is_windows) "rg.exe" else "rg";
pub const KernelName = enum { formal, project };
const LEAN_KERNEL_NAME = if (is_windows) "metacodes-lean-kernel.exe" else "metacodes-lean-kernel";

fn kernelFileName(_: KernelName) []const u8 {
    return LEAN_KERNEL_NAME;
}

/// 仓库 vendored 二进制(manifest-pinned,见 vendor/ripgrep/manifest.json)。
/// 按编译 target 在 comptime 选中对应文件。相对路径 = 从仓库根运行的
/// 开发/CI 场景专用；发布布局不会查询此路径。
const VENDORED_RG: ?[:0]const u8 = vendoredRipgrep(builtin.os.tag, builtin.cpu.arch);

fn vendoredRipgrep(os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) ?[:0]const u8 {
    return switch (os) {
        .macos => switch (arch) {
            .aarch64 => "./vendor/ripgrep/bin/rg-macos-aarch64",
            .x86_64 => "./vendor/ripgrep/bin/rg-macos-x86_64",
            else => null,
        },
        .linux => switch (arch) {
            .aarch64 => "./vendor/ripgrep/bin/rg-linux-aarch64",
            .x86_64 => "./vendor/ripgrep/bin/rg-linux-x86_64",
            else => null,
        },
        .windows => switch (arch) {
            .aarch64 => "vendor\\ripgrep\\bin\\rg-windows-aarch64.exe",
            .x86_64 => "vendor\\ripgrep\\bin\\rg-windows-x86_64.exe",
            else => null,
        },
        else => null,
    };
}

const VENDORED_FALLBACK = if (VENDORED_RG) |vendored| [_][:0]const u8{vendored} else [_][:0]const u8{};
// A distinct `vendored` source will arrive with the release layout in a later #47 stage.

const FALLBACK_PATHS = VENDORED_FALLBACK ++ (if (is_windows) [_][:0]const u8{
    // scoop / choco / winget 常见位(用户目录展开在 PATH 搜索兜住,这里放系统级)
    "C:\\ProgramData\\chocolatey\\bin\\rg.exe",
} else [_][:0]const u8{
    "/usr/bin/rg",
    "/usr/local/bin/rg",
    "/opt/homebrew/bin/rg",
    "/root/.cargo/bin/rg",
    "/usr/share/kiro/resources/app/node_modules/@vscode/ripgrep/bin/rg",
});

// 缓存:rg 路径进程内不变。PATH 搜索命中的路径存这里(静态生命周期)。
// **task#24 并发修**:cache_done atomic 只护"已缓存"读——首次 init 时多线程(并发后台 subagent
// 的 Glob)会同时进 resolve()→searchPath(),并发写**共享静态 path_buf** → 互相踩,返回的
// path_buf[0..need :0] sentinel 位是别的线程的字符 → sentinel mismatch 崩(test:new 后台 Glob 实证)。
// 修:init_mutex 双检锁串行首次 resolve;缓存后走无锁快路径(cache_done),path_buf 首次后不再写。
var cache_done = std.atomic.Value(bool).init(false);
var cached_resolution: ?RipgrepResolution = null;
var path_buf: [std.fs.max_path_bytes]u8 = undefined;
var resolved_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var init_mutex: sync.Mutex = .{};
pub const Layout = enum { development, release };
var current_layout: Layout = .development;

const LeanKernelPathCache = struct {
    mutex: sync.Mutex = .{},
    interned: std.ArrayListUnmanaged([:0]const u8) = .empty,
    adjacent: ?[:0]const u8 = null,
    fallback: ?[:0]const u8 = null,
    exe_scratch: [std.fs.max_path_bytes]u8 = undefined,
    path_scratch: [std.fs.max_path_bytes]u8 = undefined,

    fn internLocked(self: *LeanKernelPathCache, allocator: std.mem.Allocator, value: []const u8) error{OutOfMemory}![:0]const u8 {
        for (self.interned.items) |existing| {
            if (std.mem.eql(u8, existing, value)) return existing;
        }
        const owned = try allocator.dupeZ(u8, value);
        errdefer allocator.free(owned);
        try self.interned.append(allocator, owned);
        return owned;
    }

    fn setAdjacentLocked(self: *LeanKernelPathCache, allocator: std.mem.Allocator, value: []const u8) error{OutOfMemory}![:0]const u8 {
        if (self.adjacent) |cached| {
            if (std.mem.eql(u8, cached, value)) return cached;
        }
        const owned = try self.internLocked(allocator, value);
        self.adjacent = owned;
        return owned;
    }

    fn setFallbackLocked(self: *LeanKernelPathCache, allocator: std.mem.Allocator, value: ?[]const u8) error{OutOfMemory}!?[:0]const u8 {
        const path = value orelse {
            self.fallback = null;
            return null;
        };
        if (path.len == 0) {
            self.fallback = null;
            return null;
        }
        if (self.fallback) |cached| {
            if (std.mem.eql(u8, cached, path)) return cached;
        }
        const owned = try self.internLocked(allocator, path);
        self.fallback = owned;
        return owned;
    }
};

var lean_kernel_cache: LeanKernelPathCache = .{};

/// Must be called before the first resolution. A later call is a programming error.
pub fn setLayout(layout: Layout) void {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    std.debug.assert(!cache_done.load(.acquire));
    current_layout = layout;
}

pub fn adoptLayout(layout: Layout) error{AlreadyResolved}!void {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    if (current_layout == layout) return;
    if (cache_done.load(.acquire)) return error.AlreadyResolved;
    current_layout = layout;
}

pub fn resetLayoutForTest() void {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    current_layout = .development;
    cached_resolution = null;
    cache_done.store(false, .release);
}

pub fn currentLayout() Layout {
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    return current_layout;
}

/// 测试 seam(仅测试构建存在;生产构建为 void,不可误用):catalog 依赖门的
/// 两个方向都需要确定性覆盖——开发机/CI 几乎总能解析到 rg,负路径在真实环境
/// 不可构造。串行 test runner 内设置后必须 defer 复位为 null。
pub var test_ripgrep_override: if (builtin.is_test) ?bool else void =
    if (builtin.is_test) null else {};

/// 测试 seam(同上,仅测试构建存在):把 `ripgrepPath` 钉到一个确定的可执行文件,
/// 供需要"仓库钉住的 ripgrep"(vendor/ripgrep,按 SHA-256 核对)的回归测试使用,
/// 不受 PATH 上的 rg 版本影响(#460)。设置后必须 defer 复位为 null。
pub var test_ripgrep_path_override: if (builtin.is_test) ?[:0]const u8 else void =
    if (builtin.is_test) null else {};

const BUSYBOX_NAME = if (is_windows) "busybox.exe" else "busybox";
var busybox_buf: [std.fs.max_path_bytes]u8 = undefined;
var busybox_initialized = false;
var busybox_cached: ?[:0]const u8 = null;

pub var test_busybox_path_override: if (builtin.is_test) ?[:0]const u8 else void =
    if (builtin.is_test) null else {};

pub fn busyboxPath() ?[:0]const u8 {
    if (comptime builtin.is_test) {
        if (test_busybox_path_override) |forced| return forced;
    }
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    if (!busybox_initialized) {
        var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        busybox_cached = if (@import("platform").paths.selfExeRealPath(&exe_buf)) |exe|
            busyboxBeside(exe, &busybox_buf)
        else
            null;
        busybox_initialized = true;
    }
    return busybox_cached;
}

pub fn busyboxBeside(exe_path: []const u8, buf: []u8) ?[:0]const u8 {
    const exe_dir = std.fs.path.dirname(exe_path) orelse return null;
    const candidate = std.fmt.bufPrintZ(buf, "{s}{c}{s}", .{ exe_dir, std.fs.path.sep, BUSYBOX_NAME }) catch return null;
    return if (pfs.exists(candidate.ptr)) candidate else null;
}

test "busybox is found only beside the executable" {
    const sep = std.fs.path.sep_str;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "prefix/bin");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = try std.fmt.bufPrint(&exe_buf, "{s}" ++ sep ++ "prefix" ++ sep ++ "bin" ++ sep ++ "metacodes", .{root});
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(busyboxBeside(exe, &out) == null);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "prefix/" ++ BUSYBOX_NAME, .data = "busybox" });
    try std.testing.expect(busyboxBeside(exe, &out) == null);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "prefix/bin/" ++ BUSYBOX_NAME, .data = "busybox" });
    var expect_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&expect_buf, "{s}" ++ sep ++ "prefix" ++ sep ++ "bin" ++ sep ++ BUSYBOX_NAME, .{root}),
        busyboxBeside(exe, &out) orelse return error.TestUnexpectedResult,
    );
}

pub var test_bundled_tools_dir_override: if (builtin.is_test) ?[]const u8 else void =
    if (builtin.is_test) null else {};

pub fn bundledToolsDir() ?[]const u8 {
    if (comptime builtin.is_test) {
        if (test_bundled_tools_dir_override) |forced| return forced;
    }
    const resolution = ripgrepResolution() catch return null;
    if (resolution.source != .adjacent) return null;
    return std.fs.path.dirname(resolution.path);
}

pub const RipgrepSource = enum { env, path, adjacent, fallback };
const Step = enum { env, path, adjacent, library, fallbacks };
fn resolutionOrder(layout: Layout) []const Step {
    return switch (layout) {
        .development => &[_]Step{ .env, .library, .path, .adjacent, .fallbacks },
        .release => &[_]Step{ .env, .adjacent, .library, .path },
    };
}
pub const RipgrepResolution = struct { path: [:0]const u8, source: RipgrepSource };

/// 依赖可用性探测(catalog 准入用):rg 是否可解析。复用 ripgrepPath 的
/// 进程内缓存,不引入新的解析顺序。
pub fn ripgrepAvailable() bool {
    if (comptime builtin.is_test) {
        if (test_ripgrep_override) |forced| return forced;
    }
    _ = ripgrepPath() catch return false;
    return true;
}

/// 返回可执行 rg。开发顺序为 RG_BIN、PATH、相邻、fallback；发布顺序为
/// RG_BIN、相邻、PATH。返回值静态生命周期。
pub fn ripgrepPath() error{RipgrepNotFound}![:0]const u8 {
    if (comptime builtin.is_test) {
        if (test_ripgrep_path_override) |forced| return forced;
    }
    return (ripgrepResolution() catch return error.RipgrepNotFound).path;
}

pub fn ripgrepResolution() error{RipgrepNotFound}!RipgrepResolution {
    if (cache_done.load(.acquire)) {
        return cached_resolution orelse error.RipgrepNotFound;
    }
    // 首次 init:串行(双检)——否则并发 searchPath 踩共享 path_buf。
    _ = init_mutex.lock();
    defer _ = init_mutex.unlock();
    if (cache_done.load(.acquire)) {
        return cached_resolution orelse error.RipgrepNotFound;
    }
    const result = resolve();
    cached_resolution = result;
    cache_done.store(true, .release);
    return result orelse error.RipgrepNotFound;
}

fn resolve() ?RipgrepResolution {
    for (resolutionOrder(current_layout)) |step| switch (step) {
        .env => if (platform_paths.rgBinEnv()) |env_p| {
            if (pfs.exists(env_p.ptr)) {
                if (absolutizeInto(env_p, &resolved_path_buf)) |abs| {
                    return .{ .path = abs, .source = .env };
                }
            }
        },
        .path => if (searchPath(&resolved_path_buf)) |p| return .{ .path = p, .source = .path },
        .adjacent => if (nextToExecutable()) |p| return .{ .path = p, .source = .adjacent },
        .library => if (besideSelfLibrary()) |p| return .{ .path = p, .source = .adjacent },
        .fallbacks => for (FALLBACK_PATHS) |p| {
            if (pfs.exists(p.ptr)) {
                if (absolutizeInto(p, &resolved_path_buf)) |abs| {
                    return .{ .path = abs, .source = .fallback };
                }
            }
        },
    };
    return null;
}

/// 把已存在的 rg 路径固化成静态缓冲 `out` 里的绝对路径:开发布局的 vendored fallback
/// (`./vendor/ripgrep/bin/rg-...`)、相对 `RG_BIN` 或含相对目录项的 `PATH` 原本会在
/// 子进程先 `chdir(cwd)` 再 `execve(argv[0])` 时找不到二进制(#1592)。
///
/// 已是绝对路径时仅复制到 `out`(不改写原路径形态,并脱离环境变量缓冲生命周期);
/// 相对路径优先走 `pfs.realpath`(POSIX 解 `.`/`..` 与 symlink;Windows `_wfullpath` 词法补全),
/// 失败时退回 `pfs.getCwd` + `std.fs.path.resolve`。输入 `path` 不得与 `out` 重叠。
fn absolutizeInto(path: [:0]const u8, out: *[std.fs.max_path_bytes]u8) ?[:0]const u8 {
    if (std.fs.path.isAbsolute(path)) {
        if (path.len >= out.len) return null;
        @memcpy(out[0..path.len], path);
        out[path.len] = 0;
        return out[0..path.len :0];
    }
    if (pfs.realpath(path.ptr, out)) |resolved| {
        const slice = std.mem.span(resolved);
        if (slice.len > 0 and std.fs.path.isAbsolute(slice)) return slice;
    }
    return absolutizeViaCwd(path, out);
}

noinline fn absolutizeViaCwd(path: [:0]const u8, out: *[std.fs.max_path_bytes]u8) ?[:0]const u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = pfs.getCwd(&cwd_buf) orelse return null;
    const joined = std.fs.path.resolve(std.heap.page_allocator, &.{ cwd, path }) catch return null;
    defer std.heap.page_allocator.free(joined);
    if (joined.len == 0 or joined.len >= out.len or !std.fs.path.isAbsolute(joined)) return null;
    @memcpy(out[0..joined.len], joined);
    out[joined.len] = 0;
    return out[0..joined.len :0];
}

test "resolution order follows layout" {
    try std.testing.expectEqualSlices(Step, &[_]Step{ .env, .adjacent, .library, .path }, resolutionOrder(.release));
    try std.testing.expectEqualSlices(Step, &[_]Step{ .env, .library, .path, .adjacent, .fallbacks }, resolutionOrder(.development));
}

var exe_dir_buf: [std.fs.max_path_bytes]u8 = undefined;

/// <dir-of-self-executable>/rg[.exe]。resolve() 已在 init_mutex 内,静态 buf 安全。
/// 目录取自物理路径(selfExeRealPath):经 symlink 启动时 rg 在 symlink 目标旁,不在 symlink 旁。
fn nextToExecutable() ?[:0]const u8 {
    const paths = @import("platform").paths;
    // 可执行文件路径用满尺寸缓冲解析,再把 <dir>/rg 拼进静态 exe_dir_buf:旧写法把缩短了
    // RG_NAME.len+2 的 buf 交给解析器,接近 PATH_MAX 的合法路径会在拼接前就被拒(Codex review)。
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = paths.selfExeRealPath(&exe_buf) orelse return null;
    const dir_sep: u8 = if (is_windows) '\\' else '/';
    const cut = std.mem.lastIndexOfScalar(u8, exe, dir_sep) orelse return null;
    const need = cut + 1 + RG_NAME.len;
    if (need + 1 > exe_dir_buf.len) return null;
    @memcpy(exe_dir_buf[0 .. cut + 1], exe[0 .. cut + 1]);
    @memcpy(exe_dir_buf[cut + 1 ..][0..RG_NAME.len], RG_NAME);
    exe_dir_buf[need] = 0;
    if (pfs.exists(@ptrCast(&exe_dir_buf))) return exe_dir_buf[0..need :0];
    return null;
}

var library_dir_buf: [std.fs.max_path_bytes]u8 = undefined;

fn besideSelfLibrary() ?[:0]const u8 {
    var library_buf: [std.fs.max_path_bytes]u8 = undefined;
    const library = @import("platform").paths.selfLibraryRealPath(&library_buf) orelse return null;
    return ripgrepBesideLibrary(library, &library_dir_buf);
}

pub fn ripgrepBesideLibrary(library_path: []const u8, buf: []u8) ?[:0]const u8 {
    const sep = std.fs.path.sep;
    const library_dir = std.fs.path.dirname(library_path) orelse return null;
    if (std.fmt.bufPrintZ(buf, "{s}{c}{s}", .{ library_dir, sep, RG_NAME })) |candidate| {
        if (pfs.exists(candidate.ptr)) return candidate;
    } else |_| {}
    const prefix = std.fs.path.dirname(library_dir) orelse return null;
    const candidate = std.fmt.bufPrintZ(buf, "{s}{c}bin{c}{s}", .{ prefix, sep, sep, RG_NAME }) catch return null;
    return if (pfs.exists(candidate.ptr)) candidate else null;
}

test "ripgrep beside a library is found in an SDK package and in a bundle's bin" {
    const sep = std.fs.path.sep_str;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "package");
    try tmp.dir.createDirPath(std.testing.io, "bundle/lib");
    try tmp.dir.createDirPath(std.testing.io, "bundle/bin");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    var library_buf: [std.fs.max_path_bytes]u8 = undefined;
    var expect_buf: [std.fs.max_path_bytes]u8 = undefined;
    var out: [std.fs.max_path_bytes]u8 = undefined;

    const package_library = try std.fmt.bufPrint(&library_buf, "{s}" ++ sep ++ "package" ++ sep ++ "agentcore", .{root});
    try std.testing.expect(ripgrepBesideLibrary(package_library, &out) == null);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "package/" ++ RG_NAME, .data = "rg" });
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&expect_buf, "{s}" ++ sep ++ "package" ++ sep ++ RG_NAME, .{root}),
        ripgrepBesideLibrary(package_library, &out) orelse return error.TestUnexpectedResult,
    );

    const bundle_library = try std.fmt.bufPrint(&library_buf, "{s}" ++ sep ++ "bundle" ++ sep ++ "lib" ++ sep ++ "agentcore", .{root});
    try std.testing.expect(ripgrepBesideLibrary(bundle_library, &out) == null);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bundle/bin/" ++ RG_NAME, .data = "rg" });
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&expect_buf, "{s}" ++ sep ++ "bundle" ++ sep ++ "bin" ++ sep ++ RG_NAME, .{root}),
        ripgrepBesideLibrary(bundle_library, &out) orelse return error.TestUnexpectedResult,
    );
}

pub fn leanKernelPathBeside(exe_path: []const u8, buf: []u8) ?[:0]const u8 {
    return kernelPathBeside(exe_path, .formal, buf);
}

pub fn kernelPathBeside(exe_path: []const u8, name: KernelName, buf: []u8) ?[:0]const u8 {
    const exe_dir = std.fs.path.dirname(exe_path) orelse return null;
    const prefix = std.fs.path.dirname(exe_dir) orelse return null;
    const sep: u8 = if (is_windows) '\\' else '/';
    const file_name = kernelFileName(name);
    const need = prefix.len + 1 + "libexec/metacodes".len + 1 + file_name.len;
    if (need + 1 > buf.len) return null;
    var index: usize = 0;
    @memcpy(buf[index..][0..prefix.len], prefix);
    index += prefix.len;
    buf[index] = sep;
    index += 1;
    const libexec = "libexec/metacodes";
    @memcpy(buf[index..][0..libexec.len], libexec);
    index += libexec.len;
    buf[index] = sep;
    index += 1;
    @memcpy(buf[index..][0..file_name.len], file_name);
    index += file_name.len;
    buf[index] = 0;
    if (!pfs.exists(@ptrCast(buf.ptr))) return null;
    return buf[0..index :0];
}

fn kernelBesideSelf(name: KernelName, exe_buf: []u8, buf: []u8) ?[:0]const u8 {
    const exe = @import("platform").paths.selfExeRealPath(exe_buf) orelse return null;
    return kernelPathBeside(exe, name, buf);
}

pub fn setLeanKernelFallbackPath(path: ?[]const u8) error{OutOfMemory}!void {
    lean_kernel_cache.mutex.lock();
    defer lean_kernel_cache.mutex.unlock();
    _ = try lean_kernel_cache.setFallbackLocked(std.heap.page_allocator, path);
}

pub fn resetLeanKernelCacheForTest() void {
    lean_kernel_cache.mutex.lock();
    defer lean_kernel_cache.mutex.unlock();
    lean_kernel_cache.adjacent = null;
    lean_kernel_cache.fallback = null;
}

pub fn leanKernelAdjacentPath() ?[:0]const u8 {
    return kernelAdjacentPath(.formal);
}

pub fn kernelAdjacentPath(name: KernelName) ?[:0]const u8 {
    lean_kernel_cache.mutex.lock();
    defer lean_kernel_cache.mutex.unlock();
    if (kernelBesideSelf(name, &lean_kernel_cache.exe_scratch, &lean_kernel_cache.path_scratch)) |found| {
        return lean_kernel_cache.setAdjacentLocked(std.heap.page_allocator, found) catch null;
    }
    lean_kernel_cache.adjacent = null;
    if (lean_kernel_cache.fallback) |fb| {
        if (pfs.exists(fb.ptr)) return fb;
    }
    return null;
}

/// PATH 逐目录拼 <dir><sep>rg[.exe],存在即把绝对路径写进 `out`(与 `path_buf` 独立,不互踩)。
fn searchPath(out: *[std.fs.max_path_bytes]u8) ?[:0]const u8 {
    const path = (platform_paths.envOwned(std.heap.page_allocator, "PATH") catch return null) orelse return null;
    defer std.heap.page_allocator.free(path);
    const list_sep: u8 = if (is_windows) ';' else ':';
    const dir_sep: u8 = if (is_windows) '\\' else '/';
    var it = std.mem.splitScalar(u8, path, list_sep);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const need = dir.len + 1 + RG_NAME.len;
        if (need + 1 > path_buf.len) continue;
        @memcpy(path_buf[0..dir.len], dir);
        path_buf[dir.len] = dir_sep;
        @memcpy(path_buf[dir.len + 1 ..][0..RG_NAME.len], RG_NAME);
        path_buf[need] = 0;
        if (!pfs.exists(@ptrCast(&path_buf))) continue;
        if (absolutizeInto(path_buf[0..need :0], out)) |abs| return abs;
    }
    return null;
}

test "ripgrepPath resolves whenever a vendored rg exists" {
    // The dual-outcome ancestor of this test ("finds some rg or returns
    // NotFound") passed in every environment by construction and let the
    // deployed resolver stay broken for ~200 container trials.  A conditional
    // POSITIVE is the honest form: when the repo's vendored rg is present
    // (every dev/CI checkout running from the repo root), resolution MUST
    // succeed; only environments that genuinely lack any rg may skip.
    const vendored_reachable = if (VENDORED_RG) |vendored| pfs.exists(vendored.ptr) else false;
    var probe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const reachable = vendored_reachable or searchPath(&probe_buf) != null;
    const resolved = ripgrepPath() catch |err| {
        try std.testing.expect(err == error.RipgrepNotFound);
        if (reachable) return error.TestUnexpectedResult;
        return error.SkipZigTest;
    };
    try std.testing.expect(resolved.len > 0);
    try std.testing.expect(std.fs.path.isAbsolute(resolved));
}

test "a Linux ARM64 build falls back to the vendored rg" {
    try std.testing.expectEqualStrings(
        "./vendor/ripgrep/bin/rg-linux-aarch64",
        vendoredRipgrep(.linux, .aarch64) orelse return error.TestUnexpectedResult,
    );
    if (builtin.os.tag == .linux and builtin.cpu.arch == .aarch64) {
        try std.testing.expectEqualStrings("./vendor/ripgrep/bin/rg-linux-aarch64", FALLBACK_PATHS[0]);
    }
}

test "every target the ripgrep manifest pins has its vendored fallback, and no other target has one" {
    const gpa = std.testing.allocator;
    const Manifest = struct {
        artifacts: []const struct { path: []const u8, targets: []const []const u8 },
    };
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "vendor/ripgrep/manifest.json", gpa, .limited(64 * 1024));
    defer gpa.free(bytes);
    const parsed = try std.json.parseFromSlice(Manifest, gpa, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    var pinned: usize = 0;
    for (parsed.value.artifacts) |artifact| {
        for (artifact.targets) |target| {
            const dash = std.mem.indexOfScalar(u8, target, '-') orelse return error.TestUnexpectedResult;
            const arch = std.meta.stringToEnum(std.Target.Cpu.Arch, target[0..dash]) orelse return error.TestUnexpectedResult;
            const os = std.meta.stringToEnum(std.Target.Os.Tag, target[dash + 1 ..]) orelse return error.TestUnexpectedResult;
            var expect_buf: [std.fs.max_path_bytes]u8 = undefined;
            const expected = try std.fmt.bufPrint(&expect_buf, "{s}{s}", .{
                if (os == .windows) "vendor/ripgrep/" else "./vendor/ripgrep/",
                artifact.path,
            });
            if (os == .windows) std.mem.replaceScalar(u8, expected, '/', '\\');
            const vendored = vendoredRipgrep(os, arch) orelse {
                std.debug.print("no vendored fallback for manifest target {s}\n", .{target});
                return error.TestUnexpectedResult;
            };
            try std.testing.expectEqualStrings(expected, vendored);
            pinned += 1;
        }
    }

    var vendored_targets: usize = 0;
    for (std.enums.values(std.Target.Os.Tag)) |os| {
        for (std.enums.values(std.Target.Cpu.Arch)) |arch| {
            if (vendoredRipgrep(os, arch) != null) vendored_targets += 1;
        }
    }
    try std.testing.expectEqual(pinned, vendored_targets);
}

test "ripgrepAvailable mirrors ripgrepPath and honors the test override" {
    // 无 override 时必须与 ripgrepPath 同判——探测是解析的布尔投影,不是第二套逻辑。
    const resolved = if (ripgrepPath()) |_| true else |_| false;
    try std.testing.expectEqual(resolved, ripgrepAvailable());

    test_ripgrep_override = false;
    defer test_ripgrep_override = null;
    try std.testing.expect(!ripgrepAvailable());
    test_ripgrep_override = true;
    try std.testing.expect(ripgrepAvailable());
}

test "next-to-executable probe finds an adjacent rg" {
    if (is_windows) return error.SkipZigTest;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const paths = @import("platform").paths;
    const exe = paths.selfExePath(&buf) orelse return error.SkipZigTest;
    const cut = std.mem.lastIndexOfScalar(u8, exe, '/') orelse return error.SkipZigTest;
    var rg_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rg_path = try std.fmt.bufPrint(&rg_path_buf, "{s}/rg", .{exe[0..cut]});
    std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = rg_path,
        .data = "#!/bin/sh\n",
    }) catch return error.SkipZigTest;
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, rg_path) catch {};
    const found = nextToExecutable() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, found, "/rg"));
}

/// Stage `<root>/prefix/{bin/metacodes,bin/rg,libexec/metacodes/<kernels>}` plus
/// `<root>/elsewhere/metacodes -> prefix/bin/metacodes`; returns the realpath'd root.
fn stageSymlinkedInstall(tmp: *std.testing.TmpDir, root_buf: []u8) ![]const u8 {
    try tmp.dir.createDirPath(std.testing.io, "prefix/bin");
    try tmp.dir.createDirPath(std.testing.io, "prefix/libexec/metacodes");
    try tmp.dir.createDirPath(std.testing.io, "elsewhere");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "prefix/bin/metacodes", .data = "#!/bin/sh\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "prefix/bin/" ++ RG_NAME, .data = "#!/bin/sh\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "prefix/libexec/metacodes/" ++ LEAN_KERNEL_NAME, .data = "kernel" });
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, root_buf)];
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = try std.fmt.bufPrint(&real_buf, "{s}/prefix/bin/metacodes", .{root});
    try tmp.dir.symLink(std.testing.io, real, "elsewhere/metacodes", .{});
    return root;
}

test "adjacent rg and kernels resolve when the executable is invoked through a symlink elsewhere" {
    // 复现 2026-09-21 的安装形态:`ln -s <prefix>/bin/metacodes ~/bin/metacodes`。macOS 的
    // selfExePath 报告的是 ~/bin 里的 symlink;相邻查找必须落到 <prefix>,不是 ~/bin。
    if (is_windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try stageSymlinkedInstall(&tmp, &root_buf);
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "{s}/elsewhere/metacodes", .{root});
    const paths = @import("platform").paths;
    paths.test_self_exe_override = link;
    defer paths.test_self_exe_override = null;

    var expect_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rg = nextToExecutable() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expect_buf, "{s}/prefix/bin/rg", .{root}), rg);

    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const formal = kernelBesideSelf(.formal, &exe_buf, &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expect_buf, "{s}/prefix/libexec/metacodes/{s}", .{ root, LEAN_KERNEL_NAME }), formal);
    const project = kernelBesideSelf(.project, &exe_buf, &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expect_buf, "{s}/prefix/libexec/metacodes/{s}", .{ root, LEAN_KERNEL_NAME }), project);
}

test "adjacent lookups from the symlink directory itself find nothing (the fix is realpath, not a second search root)" {
    // 负例:没有 realpath 时同一布局在 elsewhere/ 旁一无所获。把 override 指向一个**不是**
    // symlink 的 elsewhere/metacodes 副本,证明命中来自解 symlink,而非 elsewhere 恰好也有产物。
    if (is_windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try stageSymlinkedInstall(&tmp, &root_buf);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "elsewhere/metacodes-copy", .data = "#!/bin/sh\n" });
    var copy_buf: [std.fs.max_path_bytes]u8 = undefined;
    const copy = try std.fmt.bufPrint(&copy_buf, "{s}/elsewhere/metacodes-copy", .{root});
    const paths = @import("platform").paths;
    paths.test_self_exe_override = copy;
    defer paths.test_self_exe_override = null;
    try std.testing.expect(nextToExecutable() == null);
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(kernelBesideSelf(.formal, &exe_buf, &out) == null);
    try std.testing.expect(kernelBesideSelf(.project, &exe_buf, &out) == null);
}

test "kernelPathBeside finds an adjacent Kernel without dot segments" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "bin");
    try tmp.dir.createDirPath(std.testing.io, "libexec/metacodes");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = try std.fmt.bufPrint(&exe_buf, "{s}/bin/metacodes", .{root});
    const file_name = if (is_windows) "metacodes-lean-kernel.exe" else "metacodes-lean-kernel";
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = try std.fmt.bufPrint(&file_buf, "libexec/metacodes/{s}", .{file_name});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file, .data = "kernel" });
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const found = kernelPathBeside(exe, .formal, &out) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, found, "..") == null);
    try std.testing.expect(std.mem.endsWith(u8, found, file_name));
    try tmp.dir.deleteFile(std.testing.io, file);
    try std.testing.expect(kernelPathBeside(exe, .formal, &out) == null);
}

test "leanKernelAdjacentPath refreshes after install instead of negative caching" {
    defer resetLeanKernelCacheForTest();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "bin");
    try tmp.dir.createDirPath(std.testing.io, "libexec/metacodes");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const paths = @import("platform").paths;
    const exe = try std.fs.path.join(std.testing.allocator, &.{ root, "bin", "metacodes" });
    defer std.testing.allocator.free(exe);
    const exe_z = try std.testing.allocator.dupeZ(u8, exe);
    defer std.testing.allocator.free(exe_z);
    paths.test_self_exe_override = exe_z;
    defer paths.test_self_exe_override = null;

    resetLeanKernelCacheForTest();
    try std.testing.expect(leanKernelAdjacentPath() == null);

    const kernel_rel = try std.fs.path.join(std.testing.allocator, &.{ "libexec", "metacodes", LEAN_KERNEL_NAME });
    defer std.testing.allocator.free(kernel_rel);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = kernel_rel, .data = "kernel" });

    const found = leanKernelAdjacentPath() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, found, LEAN_KERNEL_NAME));
}

test "leanKernelAdjacentPath falls back to injected path and prefers adjacent binary" {
    defer resetLeanKernelCacheForTest();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "bin");
    try tmp.dir.createDirPath(std.testing.io, "libexec/metacodes");
    try tmp.dir.createDirPath(std.testing.io, "state/components/lean-kernel/gen-0123456789abcdef");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const paths = @import("platform").paths;
    const exe = try std.fs.path.join(std.testing.allocator, &.{ root, "bin", "metacodes" });
    defer std.testing.allocator.free(exe);
    const exe_z = try std.testing.allocator.dupeZ(u8, exe);
    defer std.testing.allocator.free(exe_z);
    paths.test_self_exe_override = exe_z;
    defer paths.test_self_exe_override = null;

    const fb_rel = try std.fs.path.join(std.testing.allocator, &.{ "state", "components", "lean-kernel", "gen-0123456789abcdef", LEAN_KERNEL_NAME });
    defer std.testing.allocator.free(fb_rel);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = fb_rel, .data = "fallback" });
    const fb_abs = try std.fs.path.join(std.testing.allocator, &.{ root, fb_rel });
    defer std.testing.allocator.free(fb_abs);

    resetLeanKernelCacheForTest();
    try setLeanKernelFallbackPath(fb_abs);
    const from_fb = leanKernelAdjacentPath() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(fb_abs, from_fb);

    const adj_rel = try std.fs.path.join(std.testing.allocator, &.{ "libexec", "metacodes", LEAN_KERNEL_NAME });
    defer std.testing.allocator.free(adj_rel);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = adj_rel, .data = "adjacent" });
    var adj_buf: [std.fs.max_path_bytes]u8 = undefined;
    const adj_expected = kernelPathBeside(exe, .formal, &adj_buf) orelse return error.TestUnexpectedResult;

    const from_adj = leanKernelAdjacentPath() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, from_adj, LEAN_KERNEL_NAME));
    try std.testing.expect(!std.mem.eql(u8, from_fb, from_adj));
    try std.testing.expectEqualStrings(fb_abs, from_fb);
    try std.testing.expectEqualStrings(adj_expected, from_adj);
    try std.testing.expectEqual(@as(u8, 0), from_fb.ptr[from_fb.len]);
}

test "leanKernelAdjacentPath refreshes safely across threads" {
    defer resetLeanKernelCacheForTest();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "bin");
    try tmp.dir.createDirPath(std.testing.io, "gen-a");
    try tmp.dir.createDirPath(std.testing.io, "gen-b");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    const paths = @import("platform").paths;
    const exe = try std.fs.path.join(std.testing.allocator, &.{ root, "bin", "metacodes" });
    defer std.testing.allocator.free(exe);
    const exe_z = try std.testing.allocator.dupeZ(u8, exe);
    defer std.testing.allocator.free(exe_z);
    paths.test_self_exe_override = exe_z;
    defer paths.test_self_exe_override = null;

    const rel_a = try std.fs.path.join(std.testing.allocator, &.{ "gen-a", LEAN_KERNEL_NAME });
    defer std.testing.allocator.free(rel_a);
    const rel_b = try std.fs.path.join(std.testing.allocator, &.{ "gen-b", LEAN_KERNEL_NAME });
    defer std.testing.allocator.free(rel_b);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = rel_a, .data = "a" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = rel_b, .data = "b" });
    const abs_a = try std.fs.path.join(std.testing.allocator, &.{ root, rel_a });
    defer std.testing.allocator.free(abs_a);
    const abs_b = try std.fs.path.join(std.testing.allocator, &.{ root, rel_b });
    defer std.testing.allocator.free(abs_b);

    resetLeanKernelCacheForTest();
    try setLeanKernelFallbackPath(abs_a);

    const Shared = struct {
        path_a: []const u8,
        path_b: []const u8,
        readers_done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        reads: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        fn writer(self: *@This()) void {
            var i: usize = 0;
            while ((i < 200 or self.readers_done.load(.acquire) < 2) and !self.failed.load(.acquire)) : (i += 1) {
                const next = if (i % 2 == 0) self.path_b else self.path_a;
                setLeanKernelFallbackPath(next) catch {
                    self.failed.store(true, .release);
                    break;
                };
            }
        }

        fn reader(self: *@This()) void {
            defer _ = self.readers_done.fetchAdd(1, .release);
            var i: usize = 0;
            while (i < 200 and !self.failed.load(.acquire)) : (i += 1) {
                const resolved = leanKernelAdjacentPath() orelse {
                    self.failed.store(true, .release);
                    return;
                };
                if (resolved.ptr[resolved.len] != 0) {
                    self.failed.store(true, .release);
                    return;
                }
                const ok = std.mem.eql(u8, resolved, self.path_a) or std.mem.eql(u8, resolved, self.path_b);
                if (!ok) {
                    self.failed.store(true, .release);
                    return;
                }
                _ = self.reads.fetchAdd(1, .monotonic);
            }
        }
    };

    var shared: Shared = .{ .path_a = abs_a, .path_b = abs_b };
    const pthread = @import("platform").thread;
    const w = try pthread.spawn(.waiter, Shared.writer, .{&shared});
    const r1 = try pthread.spawn(.waiter, Shared.reader, .{&shared});
    const r2 = try pthread.spawn(.waiter, Shared.reader, .{&shared});
    w.join();
    r1.join();
    r2.join();

    try std.testing.expect(!shared.failed.load(.acquire));
    try std.testing.expectEqual(@as(u32, 400), shared.reads.load(.monotonic));
}

const SavedEnv = struct {
    name: [:0]const u8,
    posix_value: ?[:0]u8 = null,
    win_name: ?[:0]u16 = null,
    win_value: ?[:0]u16 = null,

    fn capture(allocator: std.mem.Allocator, name: [:0]const u8) !SavedEnv {
        if (is_windows) {
            const name_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, name);
            errdefer allocator.free(name_w);
            var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
            const len = GetEnvironmentVariableW(name_w.ptr, &wbuf, wbuf.len);
            const saved_w: ?[:0]u16 = if (len > 0 and len < wbuf.len) blk: {
                const copy = try allocator.allocSentinel(u16, len, 0);
                @memcpy(copy, wbuf[0..len]);
                break :blk copy;
            } else null;
            return .{ .name = name, .win_name = name_w, .win_value = saved_w };
        }
        return .{ .name = name, .posix_value = try platform_paths.envOwnedZ(allocator, name) };
    }

    fn set(self: *const SavedEnv, allocator: std.mem.Allocator, value: ?[:0]const u8) !void {
        if (is_windows) {
            const name_w = self.win_name.?;
            if (value) |v| {
                const val_w = try std.unicode.utf8ToUtf16LeAllocZ(allocator, v);
                defer allocator.free(val_w);
                try std.testing.expect(SetEnvironmentVariableW(name_w.ptr, val_w.ptr) != 0);
            } else {
                _ = SetEnvironmentVariableW(name_w.ptr, null);
            }
            return;
        }
        if (value) |v| {
            platform_paths.setEnv(self.name.ptr, v.ptr);
        } else {
            platform_paths.unsetEnv(self.name.ptr);
        }
    }

    fn restore(self: *SavedEnv, allocator: std.mem.Allocator) void {
        if (is_windows) {
            if (self.win_name) |name_w| {
                _ = SetEnvironmentVariableW(name_w.ptr, if (self.win_value) |v| v.ptr else null);
                allocator.free(name_w);
            }
            if (self.win_value) |v| allocator.free(v);
            return;
        }
        if (self.posix_value) |v| {
            platform_paths.setEnv(self.name.ptr, v.ptr);
            allocator.free(v);
        } else {
            platform_paths.unsetEnv(self.name.ptr);
        }
    }
};

test "searchPath returns null for empty PATH" {
    const a = std.testing.allocator;
    var saved = try SavedEnv.capture(a, "PATH");
    defer saved.restore(a);
    try saved.set(a, "");
    var probe_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(searchPath(&probe_buf) == null);
}

test "relative RG_BIN and relative PATH entries resolve to absolute paths" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = RG_NAME, .data = "rg" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = pfs.getCwd(&cwd_buf) orelse return error.SkipZigTest;
    const rel_dir = try std.fs.path.relative(a, cwd, null, cwd, root);
    defer a.free(rel_dir);
    if (rel_dir.len == 0 or std.fs.path.isAbsolute(rel_dir)) return error.SkipZigTest;
    const rel_dir_z = try a.dupeZ(u8, rel_dir);
    defer a.free(rel_dir_z);
    const rel_file_z = try std.fmt.allocPrintSentinel(a, "{s}{c}{s}", .{ rel_dir, std.fs.path.sep, RG_NAME }, 0);
    defer a.free(rel_file_z);

    defer resetLayoutForTest();
    var saved_rg = try SavedEnv.capture(a, "RG_BIN");
    defer saved_rg.restore(a);
    var saved_path = try SavedEnv.capture(a, "PATH");
    defer saved_path.restore(a);

    try saved_rg.set(a, null);
    try saved_path.set(a, rel_dir_z);
    resetLayoutForTest();
    const from_path = try ripgrepResolution();
    try std.testing.expectEqual(RipgrepSource.path, from_path.source);
    try std.testing.expect(std.fs.path.isAbsolute(from_path.path));
    try std.testing.expect(pfs.exists(from_path.path.ptr));

    try saved_rg.set(a, rel_file_z);
    try saved_path.set(a, "");
    resetLayoutForTest();
    const from_env = try ripgrepResolution();
    try std.testing.expectEqual(RipgrepSource.env, from_env.source);
    try std.testing.expect(std.fs.path.isAbsolute(from_env.path));
    try std.testing.expect(pfs.exists(from_env.path.ptr));
}

test "vendored fallback and relative RG_BIN spawn from another working directory (#1592)" {
    const vendored = VENDORED_RG orelse return error.SkipZigTest;
    if (!pfs.exists(vendored.ptr)) return error.SkipZigTest;

    const a = std.testing.allocator;
    const process = @import("platform").process;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "probe.txt", .data = "hello\n" });
    var workspace_buf: [std.fs.max_path_bytes]u8 = undefined;
    const workspace = workspace_buf[0..try tmp.dir.realPath(std.testing.io, &workspace_buf)];

    defer resetLayoutForTest();
    var saved_rg = try SavedEnv.capture(a, "RG_BIN");
    defer saved_rg.restore(a);
    var saved_path = try SavedEnv.capture(a, "PATH");
    defer saved_path.restore(a);

    // 1. Development fallback with PATH empty and RG_BIN unset.
    try saved_rg.set(a, null);
    try saved_path.set(a, "");
    resetLayoutForTest();
    const fallback = try ripgrepResolution();
    if (nextToExecutable() == null) {
        try std.testing.expectEqual(RipgrepSource.fallback, fallback.source);
    }
    try std.testing.expect(std.fs.path.isAbsolute(fallback.path));
    {
        var argv = [_]?[*:0]const u8{ fallback.path.ptr, "--files", "--no-config", null };
        const captured = try process.capture(&argv, a, .{ .cwd = workspace, .timeout_ms = 10_000 });
        defer a.free(captured.stdout);
        defer a.free(captured.stderr);
        try std.testing.expectEqual(@as(i32, 0), captured.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, captured.stdout, "probe.txt") != null);
    }

    // 2. Relative RG_BIN pointing to the same vendored binary.
    try saved_rg.set(a, vendored);
    resetLayoutForTest();
    const from_env = try ripgrepResolution();
    try std.testing.expectEqual(RipgrepSource.env, from_env.source);
    try std.testing.expect(std.fs.path.isAbsolute(from_env.path));
    {
        var argv = [_]?[*:0]const u8{ from_env.path.ptr, "--files", "--no-config", null };
        const captured = try process.capture(&argv, a, .{ .cwd = workspace, .timeout_ms = 10_000 });
        defer a.free(captured.stdout);
        defer a.free(captured.stderr);
        try std.testing.expectEqual(@as(i32, 0), captured.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, captured.stdout, "probe.txt") != null);
    }
}

extern "kernel32" fn GetEnvironmentVariableW(lpName: [*:0]const u16, lpBuffer: [*]u16, nSize: u32) callconv(.winapi) u32;
extern "kernel32" fn SetEnvironmentVariableW(lpName: [*:0]const u16, lpValue: ?[*:0]const u16) callconv(.winapi) c_int;
