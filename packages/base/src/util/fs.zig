//! 文件系统工具：抽离重复的 POSIX syscall 包装。
//!
//! mkdirParents：等价 `mkdir -p`，但不 shell 出子进程。Linux/POSIX only。

const std = @import("std");
const log = @import("log.zig");
const pdir = @import("platform").dir;

pub const MkdirError = error{
    PathTooLong,
    MkdirFailed,
};

/// 递归创建目录（等价 mkdir -p）。已存在视为成功。
/// 权限 0o700；所有层级都用此权限（对 cache/session 目录合适）。
///
/// 错误语义：
///   - 中间层 mkdir 失败若是 EEXIST（常态），忽略；
///   - 中间层若是**其他**错误（EACCES/ENOSPC/ENAMETOOLONG 等），记下来；
///   - 最终完整路径 mkdir 成功 → 返回 OK；
///   - 最终 EEXIST **且**中间无其他错误 → OK（路径已存在）；
///   - 最终 EEXIST **但**中间有其他错误 → MkdirFailed（路径可能被部分创建过，不可信任）；
///   - 最终非 EEXIST 错误 → MkdirFailed。
///
/// 失败时 log.warn 记录 errno + path，便于生产调试（error.MkdirFailed 本身不带信息）。
pub fn mkdirParents(dir: []const u8) MkdirError!void {
    return mkdirAll(dir, 0o700, .strict);
}

/// best-effort 的 `mkdir -p dir`(Write / ApplyPatch / worktree 落盘前自动建目录):任一层失败且
/// 不是 EEXIST 即停,权限等问题交给随后的 open 暴露;只有路径过长是本函数自己的错误。`mode`
/// 一般是 0o755(用户可见的项目目录;`mkdirParents` 的 0o700 是 cache/session 私有目录)。
pub fn mkdirBestEffort(dir: []const u8, mode: c_uint) error{PathTooLong}!void {
    mkdirAll(dir, mode, .best_effort) catch |err| switch (err) {
        error.PathTooLong => return error.PathTooLong,
        error.MkdirFailed => return, // best-effort:按构造不会走到这里
    };
}

/// 为 `path` 建所有缺失的**父**目录(等价 `mkdir -p $(dirname path)`),对齐 TS:Write 到不存在
/// 的目录会先 mkdir -p。Windows 两种分隔符都认。
pub fn mkdirParentsOf(path: []const u8) error{PathTooLong}!void {
    const is_windows = @import("builtin").os.tag == .windows;
    const slash = (if (is_windows) std.mem.lastIndexOfAny(u8, path, "/\\") else std.mem.lastIndexOfScalar(u8, path, '/')) orelse return; // 无目录分量
    if (slash == 0) return; // 直接在根目录下,无需建
    return mkdirBestEffort(path[0..slash], 0o755);
}

const Strictness = enum { strict, best_effort };

/// 唯一的 `mkdir -p` 走查器(#121 review:此前三份拷贝各自漂移——apply_patch 那份没有反斜杠
/// 与盘符处理)。已存在的目录先用一次 `exists` 短路:编辑已有文件是常态,不必逐级发一串必失败
/// 的 mkdir。Windows:跳过根前缀——盘符、UNC 的 `\\server\share`、`\\?\UNC\server\share` 与
/// `\\?\` 设备根,`mkdir` 这些前缀报非 EEXIST 错会把 mid_failed 置真(strict)或让第一层就早退
/// (best-effort),一层都建不出来。建目录走 `pfs.mkdir`,中文分量在 Windows 落到精确的名字。
///
/// strict 的错误语义(cache/session 目录):
///   - 中间层 EEXIST(常态)忽略;其它错误记下来;
///   - 最终 mkdir 成功 → OK;最终 EEXIST 且中间无其它错误 → OK;
///   - 最终 EEXIST 但中间有其它错误 → MkdirFailed(路径可能被部分创建过,不可信任);
///   - 最终非 EEXIST → MkdirFailed。失败时 log.warn 记 errno + path。
/// best-effort:任一层非 EEXIST 失败即静默返回。errno 只按整数比较/按名查表
/// (`pfs.errnoName`):裸 `@enumFromInt` 遇到 `std.c.E` 没命名的值会 panic(#121)。
fn mkdirAll(dir: []const u8, mode: c_uint, strictness: Strictness) MkdirError!void {
    if (dir.len == 0) return;
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (dir.len >= buf.len) {
        log.warn("fs", "mkdirParents: path too long (len={d}): {s}", .{ dir.len, dir });
        return error.PathTooLong;
    }
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = 0;
    if (pfs.exists(@ptrCast(&buf))) return; // 常态:整条链已在

    var mid_failed = false;
    var mid_errno: c_int = 0;
    var i: usize = creatableStart(dir, native_path_style);
    while (i < dir.len) : (i += 1) {
        if (!isSeparator(dir[i], native_path_style)) continue;
        buf[i] = 0;
        if (pfs.mkdir(@ptrCast(&buf), mode) != 0 and !pfs.lastErrnoIs(.EXIST)) {
            const e = pfs.lastErrno();
            if (strictness == .best_effort) return;
            if (!mid_failed) {
                mid_failed = true;
                mid_errno = e;
                log.warn("fs", "mkdirParents: intermediate mkdir failed errno={s}({d}) at prefix={s}", .{ pfs.errnoName(e), e, buf[0..i] });
            }
        }
        buf[i] = dir[i]; // 还原原分隔符(Windows 可能是 '\\')
    }

    // 最终完整路径
    if (pfs.mkdir(@ptrCast(&buf), mode) == 0) return;
    const final_errno = pfs.lastErrno();
    if (pfs.lastErrnoIs(.EXIST)) {
        if (mid_failed) {
            log.warn("fs", "mkdirParents: final EEXIST but mid failed errno={s}({d}); not trusted: {s}", .{ pfs.errnoName(mid_errno), mid_errno, dir });
            return error.MkdirFailed;
        }
        return;
    }
    if (strictness == .best_effort) return;
    log.warn("fs", "mkdirParents: final mkdir failed errno={s}({d}) path={s} (mid_failed={})", .{ pfs.errnoName(final_errno), final_errno, dir, mid_failed });
    return error.MkdirFailed;
}

const PathStyle = enum { posix, windows };

const native_path_style: PathStyle = if (@import("builtin").os.tag == .windows) .windows else .posix;

fn isSeparator(c: u8, style: PathStyle) bool {
    return c == '/' or (style == .windows and c == '\\');
}

fn creatableStart(dir: []const u8, style: PathStyle) usize {
    if (style == .posix) return 1;
    if (dir.len >= 2 and isSeparator(dir[0], .windows) and isSeparator(dir[1], .windows)) {
        const device_root = dir.len >= 4 and (dir[2] == '?' or dir[2] == '.') and isSeparator(dir[3], .windows);
        if (!device_root) return pastComponents(dir, 2, 2);
        const unc_marker = dir.len >= 8 and std.ascii.eqlIgnoreCase(dir[4..7], "UNC") and isSeparator(dir[7], .windows);
        return if (unc_marker) pastComponents(dir, 8, 2) else pastComponents(dir, 4, 1);
    }
    if (dir.len >= 2 and dir[1] == ':') return 3;
    return 1;
}

fn pastComponents(dir: []const u8, start: usize, count: usize) usize {
    var remaining = count;
    var i = start;
    while (i < dir.len) : (i += 1) {
        if (!isSeparator(dir[i], .windows)) continue;
        remaining -= 1;
        if (remaining == 0) return i + 1;
    }
    return dir.len;
}

/// 包装 `getcwd(3)`，返回 allocator-owned 的 slice。
///
/// 为什么需要：裸 `std.c.getcwd(&buf, buf.len)` 返回 `?[*]u8`，各 call site 用
/// `@ptrCast(ptr) + std.mem.span` 把 buf 当 NUL-terminated C 字符串——这信任 libc
/// 写了终止符，不验证。POSIX 保证会写，但任何一处对 `buf` 越界的假设都会栈读爆。
///
/// 防护：
///   1. `buf[len-1] = 0` 手动写一个哨兵 NUL；调用 getcwd 传 `buf.len - 1`，保证
///      libc 最多写 `len-1` 字节——**哨兵永远在**，NUL 扫描永远在边界内终止。
///   2. `indexOfScalar` 从头找 0——因为哨兵已存在，`orelse unreachable` 表达
///      "逻辑上不可能 null"，避免伪装的防御性返回值误导 reviewer。
pub const GetCwdError = error{ GetCwdFailed, OutOfMemory };

pub fn getCwd(allocator: std.mem.Allocator) GetCwdError![]u8 {
    // 哨兵与 NUL 扫描住在 pfs.getCwd 里;Windows 在那里走 GetCurrentDirectoryW(UTF-8 输出,#121)。
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = pfs.getCwd(&buf) orelse return error.GetCwdFailed;
    return try allocator.dupe(u8, cwd);
}

// ============================================================================
// Testing helpers（命名空间隔离，生产代码误用不了）
// ============================================================================
// 生产安全递归删除(swarm team 目录清理:orphan cleanup / TeamDelete)。
// ============================================================================

pub const RemoveTreeError = error{
    AccessDenied,
    RemoveFailed,
    OutOfMemory,
};

pub const RemoveTreeOptions = struct {
    skip_name: ?[]const u8 = null,
    max_depth: u32 = 64,
};

fn isAccessErrno() bool {
    return pfs.lastErrnoIs(.ACCES) or pfs.lastErrnoIs(.PERM) or pfs.lastErrnoIs(.ROFS);
}

fn isNotFoundErrno() bool {
    return pfs.lastErrnoIs(.NOENT) or pfs.lastErrnoIs(.NOTDIR);
}

fn unlinkLeafNoFollow(path_z: [*:0]const u8, kind: pfs.PathStat.Kind) RemoveTreeError!void {
    pfs.unlinkPath(path_z) catch |err| switch (err) {
        error.NotFound => {},
        error.UnlinkFailed => {
            if (@import("builtin").os.tag == .windows and kind == .symlink) {
                if (pfs.rmdir(path_z) == 0 or pfs.lastErrnoIs(.NOENT)) return;
            }
            return if (isAccessErrno()) error.AccessDenied else error.RemoveFailed;
        },
    };
}

pub fn removeTreeNoFollow(
    allocator: std.mem.Allocator,
    path: []const u8,
    opts: RemoveTreeOptions,
) RemoveTreeError!void {
    if (path.len == 0) return;
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    const st = pfs.statNoFollow(path_z.ptr) catch |err| switch (err) {
        error.NotFound => return,
        error.Unavailable => return if (isAccessErrno()) error.AccessDenied else error.RemoveFailed,
    };
    if (st.kind != .directory) {
        if (opts.skip_name != null) return error.RemoveFailed;
        return unlinkLeafNoFollow(path_z.ptr, st.kind);
    }
    try removeDirNoFollow(allocator, path, opts.skip_name, opts.max_depth);
}

fn removeDirNoFollow(
    allocator: std.mem.Allocator,
    root: []const u8,
    skip_name: ?[]const u8,
    max_depth: u32,
) RemoveTreeError!void {
    var path = std.ArrayList(u8).empty;
    defer path.deinit(allocator);
    try path.appendSlice(allocator, root);
    var parent_lens = std.ArrayList(usize).empty;
    defer parent_lens.deinit(allocator);

    while (true) {
        const depth = parent_lens.items.len;
        const subdir = try removeFilesIn(allocator, path.items, if (depth == 0) skip_name else null);
        if (subdir) |name| {
            defer allocator.free(name);
            if (depth >= max_depth) return error.RemoveFailed;
            try parent_lens.append(allocator, path.items.len);
            try path.append(allocator, '/');
            try path.appendSlice(allocator, name);
            continue;
        }
        if (depth == 0 and skip_name != null) return;
        try path.append(allocator, 0);
        const removed = pfs.rmdir(@ptrCast(path.items.ptr)) == 0 or pfs.lastErrnoIs(.NOENT);
        if (!removed) return if (isAccessErrno()) error.AccessDenied else error.RemoveFailed;
        const parent_len = parent_lens.pop() orelse return;
        path.shrinkRetainingCapacity(parent_len);
    }
}

fn removeFilesIn(
    allocator: std.mem.Allocator,
    dir: []const u8,
    skip_name: ?[]const u8,
) RemoveTreeError!?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir_z = try arena.dupeZ(u8, dir);
    var names = std.ArrayList([]const u8).empty;
    {
        var it = pdir.open(dir_z.ptr) orelse {
            if (isNotFoundErrno()) return null;
            if (isAccessErrno()) return error.AccessDenied;
            return error.RemoveFailed;
        };
        defer pdir.close(&it);
        while (pdir.next(&it)) |ent| {
            if (std.mem.eql(u8, ent.name, ".") or std.mem.eql(u8, ent.name, "..")) continue;
            if (skip_name) |skip| if (std.mem.eql(u8, ent.name, skip)) continue;
            try names.append(arena, try arena.dupe(u8, ent.name));
        }
    }

    var subdir: ?[]const u8 = null;
    for (names.items) |name| {
        const child = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, name }, 0);
        const st = pfs.statNoFollow(child.ptr) catch |err| switch (err) {
            error.NotFound => continue,
            error.Unavailable => return if (isAccessErrno()) error.AccessDenied else error.RemoveFailed,
        };
        if (st.kind == .directory) {
            if (subdir == null) subdir = name;
        } else {
            try unlinkLeafNoFollow(child.ptr, st.kind);
        }
    }
    return if (subdir) |name| try allocator.dupe(u8, name) else null;
}

/// **生产安全**递归删除 swarm team 目录。**双重护栏**:
///   ① 路径必须严格位于 `<state_root>/teams/` 之下(前缀匹配,拒删任意目录与 teams 根本身)
///      且不含 `..`(拒穿越);
///   ② 递归中遇 symlink **不跟随**(unlink 链接本身,绝不删目标)——防对抗性 symlink 逃逸。
/// best-effort:遇错跳过。Linus SW4 HIGH-1:旧代码误用 testing.rmrfBestEffort(仅 /tmp/cc-zig-
/// 前缀生效)→ orphan cleanup/TeamDelete 在生产是静默 no-op(teams 僵尸目录堆积)。
pub fn removeTeamDirTree(state_root: []const u8, path: []const u8) void {
    if (state_root.len == 0 or path.len == 0) return;
    var components = std.mem.tokenizeAny(u8, path, "/\\");
    while (components.next()) |component| if (std.mem.eql(u8, component, "..")) return; // 护栏①:拒穿越
    var prefix_buf: [std.fs.max_path_bytes]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "{s}/teams/", .{std.mem.trimEnd(u8, state_root, "/")}) catch return;
    if (!std.mem.startsWith(u8, path, prefix) or path.len == prefix.len) return; // 护栏①:必须在 teams 下
    removeTreeNoFollow(std.heap.page_allocator, path, .{ .max_depth = 64 }) catch {};
}

/// 测试专用 helpers。放在命名空间里，避免 pub API 鼓励生产误用。
pub const testing = struct {
    /// 类 `rm -rf` 递归删除。
    /// **安全护栏**:路径必须位于 `<tmpRoot>/cc-zig-*`(见 `isFixturePath`),否则直接返回
    /// 不做事,避免测试代码误删用户数据。POSIX 上即老规则 `/tmp/cc-zig-`;Windows 上是
    /// `%TEMP%/cc-zig-`——老规则在那里永远不匹配,cleanup 曾是静默 no-op。
    /// best-effort:遇到错误跳过,不 return。仅用于测试 cleanup。
    pub fn rmrfBestEffort(path: []const u8) void {
        var rbuf: [std.fs.max_path_bytes]u8 = undefined;
        if (!isFixturePath(path, &rbuf)) return;
        rmrfImpl(path, 32); // 32 层深度上限:防对抗性路径栈溢出;测试数据远低于此
    }

    /// `path` 是否落在 `<tmpRoot>/cc-zig-` 之下——测试 fixture 的唯一合法家。
    pub fn isFixturePath(path: []const u8, buf: []u8) bool {
        const root = tmpRoot(buf);
        if (!std.mem.startsWith(u8, path, root)) return false;
        return std.mem.startsWith(u8, path[root.len..], "/cc-zig-");
    }

    /// 内部递归实现。深度上限防对抗性场景（虽然前缀护栏已限制到 /tmp/cc-zig-*，
    /// 但万一哪天护栏松了或深度本身恶意构造，也不会栈溢出）。
    ///
    /// 实现要点：先把子项名字收集到本地 buffer 并 closedir，再递归。
    /// 这样递归深度 N 时只占 1 个 fd（当前正在 readdir 的那个），不是 N 个。
    /// 测试并行跑时不会因为持 fd 过多而 ulimit 爆。
    fn rmrfImpl(path: []const u8, depth_left: u32) void {
        if (depth_left == 0) return;
        var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (path.len >= pbuf.len) return;
        @memcpy(pbuf[0..path.len], path);
        pbuf[path.len] = 0;
        var it = pdir.open(@ptrCast(&pbuf)) orelse {
            pfs.unlinkPath(@ptrCast(&pbuf)) catch {};
            return;
        };

        // 先收集所有子项名到 local buffer，closedir，再递归。
        // 上限 256 个 child 够测试用；多余的下一次 rmrfBestEffort 调用会处理（或被忽略）。
        const MAX_CHILDREN = 256;
        const MAX_NAME = 256;
        var names: [MAX_CHILDREN][MAX_NAME]u8 = undefined;
        var name_lens: [MAX_CHILDREN]usize = undefined;
        var count: usize = 0;
        while (pdir.next(&it)) |ent| {
            const name = ent.name;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (count >= MAX_CHILDREN) break;
            if (name.len >= MAX_NAME) continue;
            @memcpy(names[count][0..name.len], name);
            name_lens[count] = name.len;
            count += 1;
        }
        pdir.close(&it); // 句柄在递归前释放

        // 递归处理每个 child
        var k: usize = 0;
        while (k < count) : (k += 1) {
            const name = names[k][0..name_lens[k]];
            var child_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
            const child = std.fmt.bufPrint(&child_buf, "{s}/{s}", .{ path, name }) catch continue;
            if (child.len >= child_buf.len) continue;
            child_buf[child.len] = 0;
            rmrfImpl(child, depth_left - 1);
        }

        _ = pfs.rmdir(@ptrCast(&pbuf));
    }

    /// 测试 fixture 的临时目录根(不含末尾分隔符)。**唯一规则源**,src 内测试经
    /// tools/test_tmp.zig、组件测试经 `cc.util_fs.testing` 都走这里:
    /// - POSIX 固定 "/tmp"(macOS $TMPDIR ≠ /tmp,其它按 /tmp 拼路径的测试要对得上);
    /// - Windows 用 %TEMP%(当前驱动器根下的 `\tmp` 不保证存在),拷进 buf 并把反斜杠
    ///   归一为正斜杠——Windows API 两种都认,而路径常要嵌进 JSON 工具参数。
    pub fn tmpRoot(buf: []u8) []const u8 {
        if (@import("builtin").os.tag != .windows) return "/tmp";
        const raw = @import("platform").paths.tempDir();
        std.debug.assert(raw.len <= buf.len); // 截断的路径是陷阱,不是降级
        for (raw, 0..) |c, i| buf[i] = if (c == '\\') '/' else c;
        return buf[0..raw.len];
    }

    /// `<tmpRoot>/<tag>-<pid>`,NUL 结尾写进 buf。固定路径被并行的测试进程共用会互相踩;
    /// 每个进程一个自己的目录。调用方负责 mkdir 与清理。`tag` 须以 `cc-zig-` 开头,
    /// 否则 `rmrfBestEffort` 的护栏会拒绝清理它。
    pub fn perPidDir(buf: []u8, tag: []const u8) [:0]const u8 {
        std.debug.assert(std.mem.startsWith(u8, tag, "cc-zig-"));
        var rbuf: [std.fs.max_path_bytes]u8 = undefined;
        const pid = @import("platform").process.currentPid();
        return std.fmt.bufPrintZ(buf, "{s}/{s}-{d}", .{ tmpRoot(&rbuf), tag, pid }) catch unreachable;
    }

    /// `<tmpRoot>/<tag>-<pid>-<n>`,n 取自 `nextUniqueNs`(贴着单调纳秒、本进程严格递增):
    /// 同一进程内多次调用(含多线程)也互不相同(同一 helper 被多个用例反复 setup 时用这个;
    /// 只需进程级隔离用 `perPidDir`)。规则同上。
    pub fn uniqueDir(buf: []u8, tag: []const u8) [:0]const u8 {
        std.debug.assert(std.mem.startsWith(u8, tag, "cc-zig-"));
        var rbuf: [std.fs.max_path_bytes]u8 = undefined;
        const pid = @import("platform").process.currentPid();
        return std.fmt.bufPrintZ(buf, "{s}/{s}-{d}-{d}", .{ tmpRoot(&rbuf), tag, pid, nextUniqueNs() }) catch unreachable;
    }

    /// 本进程已发出的最大 `uniqueDir` 后缀。
    var last_unique_ns = std.atomic.Value(u64).init(0);

    /// max(单调纳秒, 上次 + 1),CAS 发布:进程内(跨线程)严格递增,两次调用按构造不相同。
    /// 裸时钟读数不行——macOS CLOCK_MONOTONIC 分辨率 1µs、Windows QPC 常见 100ns,同一 tick
    /// 内的调用拿到同一读数(ReleaseSafe 连发两次就撞)。只在 tick 内连发时超前时钟几纳秒,
    /// 数值量级与时钟读数相同,调用方按老格式留的定长 buffer 不受影响。u64 纳秒够开机 584 年。
    fn nextUniqueNs() u64 {
        const now = std.math.lossyCast(u64, @import("time.zig").nowNs());
        var last = last_unique_ns.load(.monotonic);
        while (true) {
            const next = @max(now, last + 1);
            last = last_unique_ns.cmpxchgWeak(last, next, .monotonic, .monotonic) orelse return next;
        }
    }
};

// ============================================================================
// Tests
// ============================================================================

test "testing.perPidDir / uniqueDir: root + tag + pid, forward slashes, NUL-terminated, guard accepts them" {
    var buf: [512]u8 = undefined;
    const d = testing.perPidDir(&buf, "cc-zig-fs-selftest");
    var rbuf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, d, testing.tmpRoot(&rbuf)));
    try std.testing.expect(std.mem.indexOf(u8, d, "/cc-zig-fs-selftest-") != null);
    try std.testing.expect(std.mem.indexOf(u8, d, "\\") == null);
    try std.testing.expect(d[d.len] == 0);
    try std.testing.expect(testing.isFixturePath(d, &rbuf));

    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    const first = testing.uniqueDir(&b1, "cc-zig-fs-selftest");
    const second = testing.uniqueDir(&b2, "cc-zig-fs-selftest");
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expect(testing.isFixturePath(first, &rbuf));
}

test "testing.uniqueDir: 10k back-to-back calls never repeat a path, even inside one clock tick" {
    // macOS CLOCK_MONOTONIC 只有 1µs 分辨率(Windows QPC 常见 100ns):ReleaseSafe 下一个 tick
    // 内能连发好几次,纯时钟后缀会重复。唯一性必须按构造成立,不能指望时钟跳得够快。
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    const calls = 10_000;
    try seen.ensureTotalCapacity(arena, calls);
    var buf: [512]u8 = undefined;
    var prev: u64 = 0;
    for (0..calls) |i| {
        const d = testing.uniqueDir(&buf, "cc-zig-fs-unique-burst");
        if (seen.getOrPutAssumeCapacity(try arena.dupe(u8, d)).found_existing) {
            std.debug.print("uniqueDir repeated {s} on call {d}\n", .{ d, i });
            return error.TestUnexpectedResult;
        }
        // 后缀严格递增,且超前时钟至多 1ns/次(末尾断言):量级不变,调用方定长 buffer 够用。
        const n = try std.fmt.parseInt(u64, d[std.mem.lastIndexOfScalar(u8, d, '-').? + 1 ..], 10);
        try std.testing.expect(n > prev);
        prev = n;
    }
    const clock_after: u64 = @intCast(@import("time.zig").nowNs());
    try std.testing.expect(prev <= clock_after + calls);
}

test "testing.uniqueDir: concurrent callers never get the same path" {
    const threads = 4;
    const per_thread = 2_500;
    const gpa = std.testing.allocator;
    const bufs = try gpa.alloc([512]u8, threads * per_thread);
    defer gpa.free(bufs);
    const paths = try gpa.alloc([:0]const u8, threads * per_thread);
    defer gpa.free(paths);
    const Racer = struct {
        fn run(out_bufs: [][512]u8, out_paths: [][:0]const u8) void {
            for (out_bufs, out_paths) |*b, *p| p.* = testing.uniqueDir(b, "cc-zig-fs-unique-race");
        }
    };
    {
        var handles: [threads]std.Thread = undefined;
        var spawned: usize = 0;
        defer for (handles[0..spawned]) |h| h.join(); // spawn 中途失败也先收齐已起的线程
        while (spawned < threads) : (spawned += 1) {
            const lo = spawned * per_thread;
            handles[spawned] = try std.Thread.spawn(.{}, Racer.run, .{ bufs[lo..][0..per_thread], paths[lo..][0..per_thread] });
        }
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    try seen.ensureTotalCapacity(gpa, threads * per_thread);
    for (paths) |p| {
        if (seen.getOrPutAssumeCapacity(p).found_existing) {
            std.debug.print("uniqueDir handed {s} to two callers\n", .{p});
            return error.TestUnexpectedResult;
        }
    }
}

test "testing.isFixturePath: refuses anything outside <tmpRoot>/cc-zig-" {
    var rbuf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(!testing.isFixturePath("/", &rbuf));
    try std.testing.expect(!testing.isFixturePath("/home/alice/cc-zig-x", &rbuf));
    var root_buf: [std.fs.max_path_bytes]u8 = undefined; // 独立于 rbuf:isFixturePath 会改写 rbuf
    const root = testing.tmpRoot(&root_buf);
    var b1: [512]u8 = undefined;
    const outside = try std.fmt.bufPrint(&b1, "{s}/metacodes-not-a-fixture", .{root});
    try std.testing.expect(!testing.isFixturePath(outside, &rbuf));
    var b2: [512]u8 = undefined;
    const sibling = try std.fmt.bufPrint(&b2, "{s}-evil/cc-zig-x", .{root});
    try std.testing.expect(!testing.isFixturePath(sibling, &rbuf));
}

const pfs = @import("platform").fs;

/// Temp file + fsync + rename, 0600, with the parent created on demand — the
/// same durability contract `config_store` uses, for the same reason: a partial
/// write here costs the user their login.
pub fn writeAtomicPrivate(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    return writeAtomicMode(allocator, path, bytes, 0o600);
}

fn persistFailure() error{ NoSpace, PersistFailed } {
    return if (pfs.lastErrnoIsNoSpace()) error.NoSpace else error.PersistFailed;
}

pub fn writeAtomicMode(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8, mode: c_uint) !void {
    if (std.fs.path.dirname(path)) |dir| mkdirParents(dir) catch {};
    const temp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(temp);
    const temp_z = try allocator.dupeZ(u8, temp);
    defer allocator.free(temp_z);
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    const fd = openFreshTemp(temp_z, mode);
    if (fd < 0) return persistFailure();
    var wrote: usize = 0;
    while (wrote < bytes.len) {
        const n = pfs.write(fd, bytes[wrote..]);
        if (n <= 0) {
            const failure = persistFailure();
            pfs.close(fd);
            _ = pfs.unlinkPath(temp_z) catch {};
            return failure;
        }
        wrote += @intCast(n);
    }
    pfs.fsyncChecked(fd) catch {
        const failure = persistFailure();
        pfs.close(fd);
        _ = pfs.unlinkPath(temp_z) catch {};
        return failure;
    };
    pfs.close(fd);
    if (pfs.renameReplace(temp_z.ptr, path_z.ptr) != 0) {
        _ = pfs.unlinkPath(temp_z) catch {};
        return error.PersistFailed;
    }
    // Directory fsync is best effort: the file itself is already fsynced and
    // renamed, and some filesystems / sandboxes refuse to open or sync a
    // directory. Failing the rotation here would be worse than a rare lost
    // rename after power loss.
    fsyncParentDir(allocator, path) catch {};
}

pub fn openFreshTemp(temp_z: [*:0]const u8, mode: c_uint) pfs.Fd {
    pfs.unlinkPath(temp_z) catch {};
    return pfs.open(temp_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, mode);
}

pub fn openPrivateWrite(path_z: [*:0]const u8) pfs.Fd {
    return pfs.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
}

pub fn openPrivateRead(path_z: [*:0]const u8) pfs.Fd {
    if (@import("builtin").os.tag == .windows) return pfs.openReadShared(path_z);
    return pfs.open(path_z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
}

fn fsyncParentDir(allocator: std.mem.Allocator, path: []const u8) !void {
    if (@import("builtin").os.tag == .windows) return;
    const dir = std.fs.path.dirname(path) orelse ".";
    const dir_z = try allocator.dupeZ(u8, dir);
    defer allocator.free(dir_z);
    const fd = pfs.open(dir_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    if (fd < 0) return error.OpenFailed;
    defer _ = pfs.close(fd);
    try pfs.fsyncChecked(fd);
}

test "a child spawned while a fresh temporary file is open cannot write into it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const temp = try std.fmt.bufPrintZ(&path_buf, "{s}/auth.json.tmp", .{dir});
    const fd = openFreshTemp(temp, 0o600);
    try std.testing.expect(fd >= 0);
    {
        defer pfs.close(fd);
        var script_buf: [64]u8 = undefined;
        const script = try std.fmt.bufPrintZ(&script_buf, "printf leaked >&{d}", .{fd});
        const child = try @import("platform").process.capture(&.{ "/bin/sh", "-c", script.ptr, null }, std.testing.allocator, .{ .timeout_ms = 10_000 });
        std.testing.allocator.free(child.stdout);
        std.testing.allocator.free(child.stderr);
    }
    var read_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("", try tmp.dir.readFile(std.testing.io, "auth.json.tmp", &read_buf));
}

test "a child spawned while a private file is open for writing cannot write into it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, "{s}/auth.json", .{dir});
    const fd = openPrivateWrite(path);
    try std.testing.expect(fd >= 0);
    {
        defer pfs.close(fd);
        var script_buf: [64]u8 = undefined;
        const script = try std.fmt.bufPrintZ(&script_buf, "printf leaked >&{d}", .{fd});
        const child = try @import("platform").process.capture(&.{ "/bin/sh", "-c", script.ptr, null }, std.testing.allocator, .{ .timeout_ms = 10_000 });
        std.testing.allocator.free(child.stdout);
        std.testing.allocator.free(child.stderr);
    }
    var read_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("", try tmp.dir.readFile(std.testing.io, "auth.json", &read_buf));
}

test "writeAtomicPrivate replaces a file while a private reader still holds it open, and that reader keeps the bytes it opened" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "old-bytes" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, "{s}/auth.json", .{dir});

    const reader = openPrivateRead(path);
    try std.testing.expect(reader >= 0);
    defer pfs.close(reader);
    try writeAtomicPrivate(std.testing.allocator, path, "new-bytes");

    var held_buf: [32]u8 = undefined;
    const held = pfs.read(reader, &held_buf);
    try std.testing.expect(held >= 0);
    try std.testing.expectEqualStrings("old-bytes", held_buf[0..@intCast(held)]);
    var fresh_buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("new-bytes", try tmp.dir.readFile(std.testing.io, "auth.json", &fresh_buf));
}

test "a child spawned while a private file is open for reading cannot read it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "fixture-secret" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, "{s}/auth.json", .{dir});
    const fd = openPrivateRead(path);
    try std.testing.expect(fd >= 0);
    defer pfs.close(fd);
    var script_buf: [64]u8 = undefined;
    const script = try std.fmt.bufPrintZ(&script_buf, "cat <&{d}", .{fd});
    const child = try @import("platform").process.capture(&.{ "/bin/sh", "-c", script.ptr, null }, std.testing.allocator, .{ .timeout_ms = 10_000 });
    defer std.testing.allocator.free(child.stdout);
    defer std.testing.allocator.free(child.stderr);
    try std.testing.expect(std.mem.indexOf(u8, child.stdout, "fixture-secret") == null);
    try std.testing.expect(child.exit_code != 0);
}

test "removeTeamDirTree: 删 teams 子树 + 护栏拒非 teams 路径 + 不跟随 symlink" {
    var hb: [256]u8 = undefined;
    // 造 {root}/teams/proj/{config.json, inboxes/bob.json}(root 在 <tmpRoot>/cc-zig-)。
    const home = testing.uniqueDir(&hb, "cc-zig-rmteam");
    var db: [512]u8 = undefined;
    const teamdir = std.fmt.bufPrint(&db, "{s}/teams/proj", .{home}) catch unreachable;
    var ib: [600]u8 = undefined;
    const inboxdir = std.fmt.bufPrint(&ib, "{s}/inboxes", .{teamdir}) catch unreachable;
    mkdirParents(inboxdir) catch unreachable;
    // 写两个文件。
    inline for (.{ "config.json", "inboxes/bob.json" }) |rel| {
        var fb: [700:0]u8 = undefined;
        const fp = std.fmt.bufPrintZ(&fb, "{s}/{s}", .{ teamdir, rel }) catch unreachable;
        const fd = pfs.open(fp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o644));
        if (fd >= 0) {
            _ = pfs.write(fd, "{}");
            pfs.close(fd);
        }
    }
    // 护栏:非 teams 路径拒删(状态根本身、teams 根本身、别的状态根下的 teams 都不删)。
    removeTeamDirTree(home, home);
    var teams_root_buf: [512]u8 = undefined;
    removeTeamDirTree(home, std.fmt.bufPrint(&teams_root_buf, "{s}/teams/", .{home}) catch unreachable);
    removeTeamDirTree("/elsewhere", teamdir);
    var hz: [200:0]u8 = undefined;
    @memcpy(hz[0..home.len], home);
    hz[home.len] = 0;
    try std.testing.expect(pfs.exists(&hz)); // home 仍在(护栏生效)

    // 删 team 子树 → 目录没了。
    var tz: [512:0]u8 = undefined;
    @memcpy(tz[0..teamdir.len], teamdir);
    tz[teamdir.len] = 0;
    try std.testing.expect(pfs.exists(&tz)); // 上面三次拒删后 team 目录仍在
    removeTeamDirTree(home, teamdir);
    try std.testing.expect(!pfs.exists(&tz));

    // 收尾。
    testing.rmrfBestEffort(home);
}

test "removeTeamDirTree: `..` 穿越被拒" {
    // 含 .. 的路径即便在 <state_root>/teams/ 前缀下也拒(护栏②)。
    removeTeamDirTree("/tmp/cc-zig-x", "/tmp/cc-zig-x/teams/../../../etc");
    // 不崩即通过(无副作用);拿各平台必存在的目录做"世界还在"锚点(Windows 无 /etc)。
    const anchor = if (@import("builtin").os.tag == .windows) "C:\\Windows" else "/etc";
    try std.testing.expect(pfs.exists(anchor));
}

test "removeTeamDirTree: a `..` inside a name is not traversal" {
    var hb: [256]u8 = undefined;
    const base = testing.uniqueDir(&hb, "cc-zig-rmteam-dots");
    defer testing.rmrfBestEffort(base);
    var rb: [400]u8 = undefined;
    const root = std.fmt.bufPrint(&rb, "{s}/a..b", .{base}) catch unreachable;
    var tb: [512:0]u8 = undefined;
    const teamdir = std.fmt.bufPrintZ(&tb, "{s}/teams/proj", .{root}) catch unreachable;
    mkdirParents(teamdir) catch unreachable;
    try std.testing.expect(pfs.exists(teamdir.ptr));
    removeTeamDirTree(root, teamdir);
    try std.testing.expect(!pfs.exists(teamdir.ptr));
}

test "removeTreeNoFollow removes directories with more than 512 entries" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];

    const target = try std.fmt.allocPrintSentinel(a, "{s}/many", .{root}, 0);
    defer a.free(target);
    try mkdirParents(target);

    var i: usize = 0;
    while (i < 550) : (i += 1) {
        var fbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const fpath = try std.fmt.bufPrintZ(&fbuf, "{s}/f_{d:0>4}.txt", .{ target, i });
        const fd = pfs.open(fpath.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try std.testing.expect(fd >= 0);
        pfs.close(fd);
    }

    try removeTreeNoFollow(a, target, .{});
    try std.testing.expect(!pfs.exists(target.ptr));
}

test "removeTreeNoFollow refuses a tree deeper than max_depth and removes it whole when max_depth allows it" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];

    const target = try std.fmt.allocPrintSentinel(a, "{s}/deep", .{root}, 0);
    defer a.free(target);
    var deepest = std.ArrayList(u8).empty;
    defer deepest.deinit(a);
    try deepest.appendSlice(a, target);
    for (0..12) |_| try deepest.appendSlice(a, "/d");
    try mkdirParents(deepest.items);
    try deepest.appendSlice(a, "/leaf\x00");
    const fd = pfs.open(@ptrCast(deepest.items.ptr), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    try std.testing.expect(fd >= 0);
    pfs.close(fd);

    try std.testing.expectError(error.RemoveFailed, removeTreeNoFollow(a, target, .{ .max_depth = 8 }));
    try std.testing.expect(pfs.exists(target.ptr));
    try removeTreeNoFollow(a, target, .{ .max_depth = std.math.maxInt(u32) });
    try std.testing.expect(!pfs.exists(target.ptr));
}

test "removeTreeNoFollow does not follow symlinks pointing outside the directory" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];

    const outside = try std.fmt.allocPrintSentinel(a, "{s}/outside", .{root}, 0);
    defer a.free(outside);
    try mkdirParents(outside);
    const keep_file = try std.fmt.allocPrintSentinel(a, "{s}/keep.txt", .{outside}, 0);
    defer a.free(keep_file);
    const kfd = pfs.open(keep_file.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    try std.testing.expect(kfd >= 0);
    pfs.close(kfd);

    const target = try std.fmt.allocPrintSentinel(a, "{s}/target", .{root}, 0);
    defer a.free(target);
    try mkdirParents(target);
    const link_path = try std.fmt.allocPrint(a, "{s}/escape", .{target});
    defer a.free(link_path);
    std.Io.Dir.cwd().symLink(std.testing.io, outside, link_path, .{ .is_directory = true }) catch |err| switch (err) {
        error.PermissionDenied, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    try removeTreeNoFollow(a, target, .{});
    try std.testing.expect(!pfs.exists(target.ptr));
    try std.testing.expect(pfs.exists(outside.ptr));
    try std.testing.expect(pfs.exists(keep_file.ptr));
}

test "mkdirParents creates nested dirs" {
    var root_buf: [512]u8 = undefined;
    const root = testing.perPidDir(&root_buf, "cc-zig-mkdirp-test-root");
    var tmp_buf: [600]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}/a/b/c/d", .{root});
    defer testing.rmrfBestEffort(root);
    try mkdirParents(tmp);
    // 再调一次应该静默成功（幂等）
    try mkdirParents(tmp);
}

test "mkdirParents empty is noop" {
    try mkdirParents("");
}

test "mkdirParentsOf creates the parent chain of a file path and leaves the leaf alone" {
    var root_buf: [512]u8 = undefined;
    const root = testing.perPidDir(&root_buf, "cc-zig-mkdirp-of-root");
    defer testing.rmrfBestEffort(root);
    var file_buf: [600]u8 = undefined;
    const file = try std.fmt.bufPrintZ(&file_buf, "{s}/a/b/leaf.txt", .{root});
    try mkdirParentsOf(file);
    var parent_buf: [600]u8 = undefined;
    const parent = try std.fmt.bufPrintZ(&parent_buf, "{s}/a/b", .{root});
    try std.testing.expect(pfs.exists(parent.ptr));
    try std.testing.expect(!pfs.exists(file.ptr)); // 只建父目录,叶子归调用方
    try mkdirParentsOf(file); // 幂等
    try mkdirParentsOf("leaf.txt"); // 无目录分量 → no-op
    try mkdirParentsOf("/leaf.txt"); // 根下 → no-op
}

fn expectMkdirSequence(dir: []const u8, style: PathStyle, expected: []const []const u8) !void {
    var got: std.ArrayList([]const u8) = .empty;
    defer got.deinit(std.testing.allocator);
    var i = creatableStart(dir, style);
    while (i < dir.len) : (i += 1) {
        if (isSeparator(dir[i], style)) try got.append(std.testing.allocator, dir[0..i]);
    }
    try got.append(std.testing.allocator, dir);
    try std.testing.expectEqual(expected.len, got.items.len);
    for (expected, got.items) |want, have| try std.testing.expectEqualStrings(want, have);
}

test "mkdir -p on Windows starts below the drive, the UNC share and the device root" {
    try expectMkdirSequence("\\\\srv\\share", .windows, &.{"\\\\srv\\share"});
    try expectMkdirSequence("\\\\srv\\share\\", .windows, &.{"\\\\srv\\share\\"});
    try expectMkdirSequence("\\\\srv\\share\\a\\b", .windows, &.{ "\\\\srv\\share\\a", "\\\\srv\\share\\a\\b" });
    try expectMkdirSequence("//srv/share/a", .windows, &.{"//srv/share/a"});
    try expectMkdirSequence("\\\\srv/share\\a/b", .windows, &.{ "\\\\srv/share\\a", "\\\\srv/share\\a/b" });
    try expectMkdirSequence("\\\\?\\UNC\\srv\\share\\a", .windows, &.{"\\\\?\\UNC\\srv\\share\\a"});
    try expectMkdirSequence("\\\\?\\unc\\srv\\share\\a\\b", .windows, &.{ "\\\\?\\unc\\srv\\share\\a", "\\\\?\\unc\\srv\\share\\a\\b" });
    try expectMkdirSequence("\\\\?\\C:\\a\\b", .windows, &.{ "\\\\?\\C:\\a", "\\\\?\\C:\\a\\b" });
    try expectMkdirSequence("\\\\?\\C:\\", .windows, &.{"\\\\?\\C:\\"});
    try expectMkdirSequence("\\\\.\\C:\\a", .windows, &.{"\\\\.\\C:\\a"});
    try expectMkdirSequence("\\\\?\\UNC\\srv\\share", .windows, &.{"\\\\?\\UNC\\srv\\share"});
    try expectMkdirSequence("\\\\srv", .windows, &.{"\\\\srv"});
    try expectMkdirSequence("\\\\srv\\", .windows, &.{"\\\\srv\\"});
    try expectMkdirSequence("C:", .windows, &.{"C:"});
    try expectMkdirSequence("C:\\a\\b", .windows, &.{ "C:\\a", "C:\\a\\b" });
    try expectMkdirSequence("C:/a/b", .windows, &.{ "C:/a", "C:/a/b" });
    try expectMkdirSequence("a\\b\\c", .windows, &.{ "a", "a\\b", "a\\b\\c" });
    try expectMkdirSequence("\\a\\b", .windows, &.{ "\\a", "\\a\\b" });
}

test "mkdir -p on POSIX keeps walking every slash after the first byte, whatever the path looks like on Windows" {
    try std.testing.expectEqual(if (@import("builtin").os.tag == .windows) PathStyle.windows else PathStyle.posix, native_path_style);
    try expectMkdirSequence("/a/b", .posix, &.{ "/a", "/a/b" });
    try expectMkdirSequence("a/b", .posix, &.{ "a", "a/b" });
    try expectMkdirSequence("//srv/share/a", .posix, &.{ "/", "//srv", "//srv/share", "//srv/share/a" });
    try expectMkdirSequence("\\\\srv\\share\\a", .posix, &.{"\\\\srv\\share\\a"});
    try expectMkdirSequence("C:\\a/b", .posix, &.{ "C:\\a", "C:\\a/b" });
    try expectMkdirSequence("/", .posix, &.{"/"});
}

test "mkdirParents existing dir ok" {
    try mkdirParents("/tmp"); // 已存在
}

test "rmrfBestEffort rejects non-/tmp/cc-zig- paths" {
    // 这些都不应该真的删除任何东西；只要不 panic 就算过
    testing.rmrfBestEffort("/etc");
    testing.rmrfBestEffort("/home");
    testing.rmrfBestEffort("/tmp/foo"); // /tmp 但不是 cc-zig- 前缀
    testing.rmrfBestEffort("");
}

test "getCwd returns non-empty absolute path" {
    const cwd = try getCwd(std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    try std.testing.expect(cwd.len > 0);
    // 绝对路径:POSIX 以 '/' 开头;Windows 以盘符 'X:' 开头。
    if (@import("builtin").os.tag == .windows) {
        try std.testing.expect(cwd.len >= 2 and cwd[1] == ':');
    } else {
        try std.testing.expect(cwd[0] == '/');
    }
    // 不应包含 NUL 字节
    try std.testing.expect(std.mem.indexOfScalar(u8, cwd, 0) == null);
}

test "getCwd matches libc's native result exactly" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // 窄字符 getcwd 在 Windows 给 ANSI 字节,不是 oracle
    // 对比 wrapper 返回和 std.c.getcwd 的原生 NUL-terminated 结果。
    // 如果 wrapper 的边界/哨兵逻辑错（例如返回整个 undefined buf），长度和内容会不一致。
    var expected_buf: [std.fs.max_path_bytes]u8 = [_]u8{0} ** std.fs.max_path_bytes;
    const ret = std.c.getcwd(&expected_buf, expected_buf.len - 1);
    try std.testing.expect(ret != null);
    const expected = std.mem.span(@as([*:0]const u8, @ptrCast(ret.?)));

    const cwd = try getCwd(std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    try std.testing.expectEqualStrings(expected, cwd);
}
