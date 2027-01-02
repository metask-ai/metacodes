//! W2 可移植【文件 fd】IO（跨平台移植 roadmap，tinykg node 8866）。
//!
//! 现状病灶：全仓 fd 基文件 IO 直接用 `std.c.open/read/write/close/lseek`。在 windows-gnu 上
//! `std.c.open` 的 oflag 类型 `std.c.O` 是 `void`（POSIX flags 不存在）→ 硬编译错误；
//! `std.c.close/read/write/lseek` 也未为 windows 绑定 → 全 FAIL。
//!
//! 本模块把【文件 fd】IO 收编成中立 API：
//! - **POSIX**：直通 `std.c.*`（`O = std.c.O`，零行为变化）。
//! - **Windows**：MSVCRT `_wopen/_read/_write/_close/_lseek`（fd 仍是 c_int，模型一致），
//!   O 结构翻译成 `_O_*` int，并**强制 `_O_BINARY`**（否则 MSVCRT 文本模式做 CRLF 翻译，
//!   破坏字节精确读写——这是 Windows FS 移植最隐蔽的坑）。**路径一律 UTF-8 → UTF-16 走宽字符
//!   入口**(`_wopen`/`_wmkdir`/`*W` API):窄字符 `_open`/`_mkdir` 按 ANSI 代码页解码路径字节,
//!   中文路径会落到另一个文件系统对象上(#121)。
//!
//! ⚠️ **严格边界：仅限文件 fd**。POSIX 一切皆 fd，但 Windows 上 close/read/write 按 fd 种类
//! 分道：文件 fd→`_close`/`_read`/`_write`；**socket fd→`closesocket`/`recv`/`send`**（web
//! server）；**pipe/子进程 HANDLE→`CloseHandle`/`ReadFile`**（W3 进程模块）。故 socket 与
//! pipe 的 close/read/write **不得**走本模块——它们各归 socket 可移植化与 W3。迁移时必须
//! 逐站点分类 fd 来源，不能盲目前缀替换（Linus/PM 双 review 的红线）。

const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

/// Whether opening the final path component with `NOFOLLOW` is one atomic OS
/// operation. MSVCRT has no O_NOFOLLOW; its defensive attribute precheck is
/// useful for ordinary callers but cannot authorize a security-sensitive
/// read/compare/write transaction across a path-swap race.
pub const atomic_final_nofollow = !is_windows;

/// 文件 fd 类型。两平台皆 c_int:POSIX 天然 fd;Windows 走 MSVCRT `_open`(返回 CRT 层
/// int fd,非内核 HANDLE),故模型一致。**勿用 `std.c.fd_t`**——它在 Windows 是 HANDLE
/// (*anyopaque),会与 pfs.open 返回的 c_int 冲突(-1 哨兵无法赋值)。
pub const Fd = c_int;
pub const invalid_fd: Fd = -1;

// ============================================================================
// O flags：POSIX 直通 std.c.O；Windows 镜像本代码实际用到的字段子集
// ============================================================================

pub const O = if (is_windows) WindowsO else std.c.O;

/// Windows 端 O：字段名与 std.c.O 对齐，使调用点 `.{ .ACCMODE = .WRONLY, .CREAT = true }`
/// 在两平台同构（迁移=纯前缀 swap）。仅含本仓用到的 flag。
const WindowsO = struct {
    ACCMODE: AccessMode = .RDONLY,
    CREAT: bool = false,
    TRUNC: bool = false,
    APPEND: bool = false,
    EXCL: bool = false,
    NOFOLLOW: bool = false,
    /// Accepted for the shared spelling. On Windows no handle opened here is
    /// inheritable, with or without it (`windowsOflag`).
    CLOEXEC: bool = false,

    pub const AccessMode = enum(u2) { RDONLY = 0, WRONLY = 1, RDWR = 2 };
};

// MSVCRT _O_* 常量（<fcntl.h>）
const _O_RDONLY: c_int = 0x0000;
const _O_WRONLY: c_int = 0x0001;
const _O_RDWR: c_int = 0x0002;
const _O_APPEND: c_int = 0x0008;
const _O_CREAT: c_int = 0x0100;
const _O_TRUNC: c_int = 0x0200;
const _O_EXCL: c_int = 0x0400;
const _O_BINARY: c_int = 0x8000; // 必须：关掉 CRLF 文本翻译，保字节精确
const _O_NOINHERIT: c_int = 0x0080;

extern "c" fn _read(fd: c_int, buf: [*]u8, count: c_uint) c_int;
extern "c" fn _write(fd: c_int, buf: [*]const u8, count: c_uint) c_int;
extern "c" fn _close(fd: c_int) c_int;
extern "c" fn _lseek(fd: c_int, offset: c_long, origin: c_int) c_long;
extern "c" fn _lseeki64(fd: c_int, offset: i64, origin: c_int) i64; // Win64:64 位 offset(_lseek 仅 32 位)
extern "c" fn _commit(fd: c_int) c_int; // MSVCRT:等价 fsync(刷到磁盘)
extern "c" fn _chsize_s(fd: c_int, size: i64) c_int;
extern "c" fn _fullpath(absPath: ?[*]u8, relPath: [*:0]const u8, maxLength: usize) ?[*:0]u8; // MSVCRT:规范化路径(纯词法,不解 symlink/junction)
// 宽字符入口(#121):窄字符 `_open`/`_mkdir` 把路径字节按进程 ANSI 代码页解码,UTF-8 的 `测试.txt`
// 在 CP936 下变成 `娴嬭瘯.txt`——而 exists/statPath/unlinkPath 早已走 UTF-16,同一个路径字符串会被
// 两条路指到两个不同的文件系统对象。本模块所有接路径的 CRT 调用一律先转 UTF-16。
extern "c" fn _wopen(path: [*:0]const u16, oflag: c_int, ...) c_int;
extern "c" fn _open_osfhandle(osfhandle: isize, flags: c_int) c_int;
extern "c" fn _wmkdir(path: [*:0]const u16) c_int;
extern "c" fn _wrmdir(path: [*:0]const u16) c_int;
extern "c" fn _wchdir(path: [*:0]const u16) c_int;
extern "c" fn _wchmod(path: [*:0]const u16, pmode: c_int) c_int;
extern "c" fn _wfopen(path: [*:0]const u16, mode: [*:0]const u16) ?*std.c.FILE;
extern "c" fn _wfullpath(absPath: ?[*]u16, relPath: [*:0]const u16, maxLength: usize) ?[*:0]u16;

/// UTF-8 → NUL 结尾 UTF-16,供 Win32/UCRT 宽字符入口用。非法 UTF-8 或放不下 → 错误(**绝不截断**:
/// 截断的路径会指向别的文件)。UTF-16 code unit 数 ≤ UTF-8 字节数,故 `len < wbuf.len` 即放得下——
/// `utf8ToUtf16Le` 自身不对输出做边界检查,这条前置判断是唯一的护栏。
///
/// 失败时**先写好 errno 与 GetLastError**(ENAMETOOLONG / ERROR_FILENAME_EXCED_RANGE,
/// EINVAL / ERROR_INVALID_NAME)再返回:本模块没调 CRT 就拒绝了操作,调用方无论按 errno 还是
/// GetLastError 分类(`isWindowsTransientFileError` 的重试判定)拿到的都是本次失败的原因,
/// 不是上一次调用的残留值。
fn toWide(path: []const u8, wbuf: *[std.os.windows.PATH_MAX_WIDE + 1]u16) error{InvalidPath}![:0]const u16 {
    if (path.len >= wbuf.len) {
        setErrno(.NAMETOOLONG);
        SetLastError(ERROR_FILENAME_EXCED_RANGE);
        return error.InvalidPath;
    }
    const wlen = std.unicode.utf8ToUtf16Le(wbuf, path) catch {
        setErrno(.INVAL);
        SetLastError(ERROR_INVALID_NAME);
        return error.InvalidPath;
    };
    wbuf[wlen] = 0;
    return wbuf[0..wlen :0];
}

/// UTF-16 → UTF-8 写进 `out`,NUL 结尾,返回哨兵指针。`utf16LeToUtf8` 不对输出做边界检查,
/// 先按最坏 3 字节/code unit 保证放得下(同 dir.zig / paths.zig)。放不下或非法 → null。
fn fromWide(wide: []const u16, out: []u8) ?[*:0]u8 {
    if (wide.len * 3 + 1 > out.len) return null;
    const len = std.unicode.utf16LeToUtf8(out, wide) catch return null;
    out[len] = 0;
    return out[0..len :0].ptr;
}

fn windowsAttributes(wide: [:0]const u16) ?u32 {
    const attr = GetFileAttributesW(wide.ptr);
    return if (attr == 0xFFFF_FFFF) null else attr; // INVALID_FILE_ATTRIBUTES
}

/// 路径是否 symlink / junction——按 reparse **tag** 判,不是 REPARSE_POINT 属性位:OneDrive
/// 按需文件占位、去重、AppExecLink 等**普通文件**也带 reparse 位,按位判会把用户 Documents 下的
/// 每个文件当成链接(Edit 的 NOFOLLOW 全部 ELOOP)。有 reparse 位但 tag 查不到 → 保守当链接。
fn windowsIsLink(wide: [:0]const u16) bool {
    const attr = windowsAttributes(wide) orelse return false;
    if ((attr & FILE_ATTRIBUTE_REPARSE_POINT) == 0) return false;
    var data: WIN32_FIND_DATAW = undefined;
    const handle = FindFirstFileW(wide.ptr, &data);
    if (handle == std.os.windows.INVALID_HANDLE_VALUE) return true;
    _ = FindClose(handle);
    return data.dwReserved0 == IO_REPARSE_TAG_SYMLINK or data.dwReserved0 == IO_REPARSE_TAG_MOUNT_POINT;
}

const WIN32_FIND_DATAW = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: [2]u32,
    ftLastAccessTime: [2]u32,
    ftLastWriteTime: [2]u32,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
    dwReserved0: u32, // reparse tag(仅当 dwFileAttributes 含 REPARSE_POINT 时有意义)
    dwReserved1: u32,
    cFileName: [260]u16,
    cAlternateFileName: [14]u16,
};
extern "kernel32" fn FindFirstFileW(lpFileName: [*:0]const u16, lpFindFileData: *WIN32_FIND_DATAW) callconv(.winapi) std.os.windows.HANDLE;
extern "kernel32" fn FindClose(hFindFile: std.os.windows.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn SetLastError(dwErrCode: u32) callconv(.winapi) void;
extern "kernel32" fn GetCurrentDirectoryW(nBufferLength: u32, lpBuffer: [*]u16) callconv(.winapi) u32;
const IO_REPARSE_TAG_MOUNT_POINT: u32 = 0xA000_0003;
const IO_REPARSE_TAG_SYMLINK: u32 = 0xA000_000C;
const ERROR_INVALID_NAME: u32 = 123;
const ERROR_FILENAME_EXCED_RANGE: u32 = 206;
const ERROR_DIRECTORY: u32 = 267;

fn windowsOflag(flags: WindowsO) c_int {
    var o: c_int = _O_BINARY | _O_NOINHERIT;
    o |= switch (flags.ACCMODE) {
        .RDONLY => _O_RDONLY,
        .WRONLY => _O_WRONLY,
        .RDWR => _O_RDWR,
    };
    if (flags.CREAT) o |= _O_CREAT;
    if (flags.TRUNC) o |= _O_TRUNC;
    if (flags.APPEND) o |= _O_APPEND;
    if (flags.EXCL) o |= _O_EXCL;
    return o;
}

// ============================================================================
// 中立文件 fd API
// ============================================================================

/// 只读打开一个可能正被别的线程/进程**原子替换**(写临时文件 + renameReplace)的文件,返回 CRT fd
/// (失败 -1,errno 已按本次失败设置)。POSIX = `open(O_RDONLY)`(rename 对读者本就原子)。
///
/// Windows 必须用它而不是 `open`:UCRT `_wopen` 的共享模式没有 `FILE_SHARE_DELETE`,而替换方
/// 在改名期间持有带 DELETE 访问权的句柄——共享检查是双向的,读者一开就撞
/// ERROR_SHARING_VIOLATION(32);写方连续替换时读者的重试会被一直挡住(swarm config 竞态测试在
/// 负载下实测 32 次、160 ms 重试全部落空)。这里以 READ|WRITE|DELETE 全共享打开:读者不被改名中
/// 的句柄挡;`renameReplace` 的 POSIX 语义改名也能在读者打开期间替换文件(读者继续读旧内容)。
pub fn openReadShared(path: [*:0]const u8) c_int {
    if (is_windows) {
        const GENERIC_READ: u32 = 0x8000_0000;
        return openSharedWindows(path, GENERIC_READ, OPEN_EXISTING, _O_RDONLY);
    }
    return open(path, .{ .ACCMODE = .RDONLY }, 0);
}

pub fn openReadSharedNoFollow(path: [*:0]const u8) c_int {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return -1;
        if (windowsIsLink(wide)) {
            setErrno(.LOOP);
            return -1;
        }
        return openReadShared(path);
    }
    return open(path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
}

/// Create or truncate a private spool. Inherited writer handles must allow
/// Windows to delete the file as soon as its output has been released.
pub fn createSpoolFile(path: [*:0]const u8) c_int {
    if (is_windows) {
        const GENERIC_WRITE: u32 = 0x4000_0000;
        const CREATE_ALWAYS: u32 = 2;
        return openSharedWindows(path, GENERIC_WRITE, CREATE_ALWAYS, _O_WRONLY);
    }
    return open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
}

fn openSharedWindows(path: [*:0]const u8, access: u32, disposition: u32, crt_flags: c_int) c_int {
    const win = std.os.windows;
    var wbuf: [win.PATH_MAX_WIDE + 1]u16 = undefined;
    const wide = toWide(std.mem.span(path), &wbuf) catch return -1;
    const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
    const handle = CreateFileW(wide.ptr, access, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, disposition, FILE_ATTRIBUTE_NORMAL, null);
    if (handle == win.INVALID_HANDLE_VALUE) {
        // CreateFileW 不写 CRT errno:按本次 Win32 错误补上,调用方(isWindowsTransientFileError、
        // lastErrnoIs)读到的不能是上一次调用的残留值。
        setErrno(switch (GetLastError()) {
            2, 3 => .NOENT,
            5, 32, 33 => .ACCES,
            else => .IO,
        });
        return -1;
    }
    // fd 接管句柄:之后由 close(fd) 一并关闭。
    const fd = _open_osfhandle(@bitCast(@intFromPtr(handle)), crt_flags | _O_BINARY);
    if (fd < 0) win.CloseHandle(handle);
    return fd;
}

/// 打开文件，返回 fd（失败返 -1，errno 语义同各平台 CRT）。mode 为 CREAT 时的权限位。
pub fn open(path: [*:0]const u8, flags: O, mode: c_uint) c_int {
    // 显式 if/else(非 if-return 落穿):后者在 refAllDecls(zig test)下 POSIX 分支仍被分析,
    // 而 std.c.open 的 `oflag: O` 在 windows 是 void(std.c.O=void)→ winapi void-param 报错。
    // else 块保证该分支 comptime 死、不被分析(nowMs 同款,已验证)。
    if (is_windows) {
        // 路径先转 UTF-16 走 `_wopen`(#121,见文件头 extern 处的说明);errno 语义与 CRT 同款,
        // 失败一律 -1。
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return -1;
        // MSVCRT 没有 O_NOFOLLOW。先拒绝 symlink/junction(按 reparse tag,见 windowsIsLink),并像
        // POSIX 一样给出 ELOOP——调用方按 errno 分类失败原因时不能拿到上一次调用的残留值。真正
        // 需要抵抗路径竞态的安全边界应传已打开 fd(evaluation harness 正是如此),不要依赖此检查。
        if (flags.NOFOLLOW and windowsIsLink(wide)) {
            setErrno(.LOOP);
            return -1;
        }
        // UCRT _wopen:第三变参是 pmode(_S_IREAD/_S_IWRITE),仅 CREAT 时生效。
        return _wopen(wide.ptr, windowsOflag(flags), @as(c_int, @intCast(mode & 0o777)));
    } else {
        return std.c.open(path, flags, mode);
    }
}

/// mkdir(2) 形状的建目录。POSIX 直通 `std.c.mkdir`;Windows 转 UTF-16 走 `_wmkdir`(窄字符 `_mkdir`
/// 同样按 ANSI 代码页解码,含中文的父目录会建成乱码名或直接失败,#121),`mode` 在 Windows 无意义。
/// 返回 0 / -1,errno 与各平台 CRT 同款(已存在为 EEXIST)。全仓建目录一律走这里,不要直接调
/// `std.c.mkdir`(Windows 下它就是那个窄字符 `_mkdir` 的 shim)。
pub fn mkdir(path: [*:0]const u8, mode: c_uint) c_int {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return -1;
        return _wmkdir(wide.ptr);
    } else {
        return std.c.mkdir(path, @intCast(mode & 0o7777));
    }
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

pub fn makeFifo(path: [*:0]const u8, mode: c_uint) c_int {
    if (is_windows) return -1;
    return mkfifo(path, @intCast(mode & 0o7777));
}

pub fn unreadBytes(fd: Fd) ?usize {
    if (is_windows) {
        return null;
    } else {
        const fionread: c_int = switch (builtin.os.tag) {
            .linux => @bitCast(@as(u32, std.os.linux.T.FIONREAD)),
            .macos, .ios, .tvos, .watchos, .visionos => 0x4004667f,
            else => @compileError("FIONREAD is not mapped for this target"),
        };
        var count: c_int = 0;
        if (std.c.ioctl(fd, fionread, &count) != 0) return null;
        return @intCast(@max(count, 0));
    }
}

test "unreadBytes on a FIFO's read-only probe follows what another reader takes" {
    if (is_windows) {
        return error.SkipZigTest;
    } else {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrintZ(&path_buf, "{s}/channel", .{dir});
        try std.testing.expectEqual(@as(c_int, 0), makeFifo(path.ptr, 0o600));
        const writer = open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NONBLOCK = true }, 0);
        try std.testing.expect(writer >= 0);
        defer close(writer);
        const probe = open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0);
        try std.testing.expect(probe >= 0);
        defer close(probe);
        const reader = open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0);
        try std.testing.expect(reader >= 0);
        defer close(reader);
        try std.testing.expectEqual(@as(?usize, 0), unreadBytes(probe));
        try std.testing.expect(writeAll(writer, "reply\n"));
        try std.testing.expectEqual(@as(?usize, 6), unreadBytes(probe));
        var buf: [16]u8 = undefined;
        try std.testing.expectEqual(@as(isize, 4), read(reader, buf[0..4]));
        try std.testing.expectEqual(@as(?usize, 2), unreadBytes(probe));
        try std.testing.expectEqual(@as(isize, 2), read(reader, &buf));
        try std.testing.expectEqual(@as(?usize, 0), unreadBytes(probe));
    }
}

/// rmdir(2) 形状的删空目录。Windows `_wrmdir`。返回 0 / -1(errno 同各平台 CRT)。
pub fn rmdir(path: [*:0]const u8) c_int {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return -1;
        return _wrmdir(wide.ptr);
    } else {
        return std.c.rmdir(path);
    }
}

/// chdir(2) 形状的切换进程工作目录。Windows `_wchdir`。返回 0 / -1。
pub fn chdir(path: [*:0]const u8) c_int {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return -1;
        return _wchdir(wide.ptr);
    } else {
        return std.c.chdir(path);
    }
}

/// chmod(2) 形状的改权限。Windows `_wchmod`(只有 _S_IREAD/_S_IWRITE 两位有意义:0o200 ⇔ 可写,
/// 其余位忽略——调用方在 Windows 上得到的是"只读属性"语义,不是 POSIX 权限)。返回 0 / -1。
pub fn chmod(path: [*:0]const u8, mode: c_uint) c_int {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return -1;
        return _wchmod(wide.ptr, @as(c_int, @intCast(mode & 0o777)));
    } else {
        return std.c.chmod(path, @intCast(mode & 0o7777));
    }
}

/// fopen(3) 形状的流式打开。Windows `_wfopen`(mode 串限 ASCII,如 "r"/"w"/"rb")。失败 → null。
/// 只给仍在用 FILE* 的旧站点(kg 指针文件);新代码用 `openZ` + `read`/`write`。
pub fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*std.c.FILE {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return null;
        const mode_bytes = std.mem.span(mode);
        var wmode: [16:0]u16 = undefined;
        if (mode_bytes.len + 1 >= wmode.len) return null;
        for (mode_bytes, 0..) |byte, index| wmode[index] = byte;
        wmode[mode_bytes.len] = 'N';
        wmode[mode_bytes.len + 1] = 0;
        return _wfopen(wide.ptr, @ptrCast(&wmode));
    } else {
        return std.c.fopen(path, mode);
    }
}

/// 当前工作目录(UTF-8)写进 `buf`,返回 slice;失败/放不下 → null。Windows 走
/// `GetCurrentDirectoryW`:窄字符 `_getcwd` 给的是 ANSI 代码页字节,中文目录下不是 UTF-8,喂给
/// 本模块的宽字符入口会被当成非法 UTF-8 拒掉(#121 输入侧)。POSIX `getcwd(3)`,手工哨兵 NUL
/// 保证扫描不越界(见 util/fs.zig getCwd 的说明)。
pub fn getCwd(buf: []u8) ?[]const u8 {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const n = GetCurrentDirectoryW(wbuf.len, &wbuf);
        if (n == 0 or n >= wbuf.len) return null;
        if (buf.len < @as(usize, n) * 3) return null;
        const len = std.unicode.utf16LeToUtf8(buf, wbuf[0..n]) catch return null;
        return buf[0..len];
    } else {
        if (buf.len < 2) return null;
        buf[buf.len - 1] = 0; // 哨兵:libc 最多写 len-1 字节,NUL 扫描永远在边界内终止
        if (std.c.getcwd(buf.ptr, buf.len - 1) == null) return null;
        const end = std.mem.indexOfScalar(u8, buf, 0) orelse return null;
        if (end == 0) return null;
        return buf[0..end];
    }
}

// ── errno(跨平台安全读法)────────────────────────────────────────────────────
// `@enumFromInt(std.c._errno().*)` 在 Debug/ReleaseSafe 下遇到 `std.c.E` 没命名的值(UCRT 的部分
// 错误码、极端情况下的负数)会 panic(#121)。统一用整数比较或按名查表(未命名 → null),不裸转。

/// 上一次失败调用留下的原始 errno(整数)。
pub fn lastErrno() c_int {
    return std.c._errno().*;
}

/// errno 是否等于 `code`。整数比较,任何取值都不会触发枚举安全检查。
pub fn lastErrnoIs(code: std.c.E) bool {
    return lastErrno() == @intFromEnum(code);
}

pub fn lastErrnoIsNoSpace() bool {
    return lastErrnoIs(.NOSPC) or (if (comptime @hasField(std.c.E, "DQUOT")) lastErrnoIs(.DQUOT) else false);
}

/// `raw` 对应的 `std.c.E` 名;没命名的值返回 null(而不是 panic)。非穷举枚举(Linux)同样只认命名值。
pub fn errnoTag(raw: c_int) ?std.c.E {
    inline for (@typeInfo(std.c.E).@"enum".fields) |field| {
        if (raw == field.value) return @enumFromInt(field.value);
    }
    return null;
}

/// 日志用:errno 的名字;`std.c.E` 没命名的值返回 "unnamed"(数值另行打印)。
pub fn errnoName(raw: c_int) []const u8 {
    return if (errnoTag(raw)) |tag| @tagName(tag) else "unnamed";
}

/// 本模块在**没有**调用 CRT 就拒绝一个操作时(路径过长、非法 UTF-8、NOFOLLOW 撞上 reparse point)
/// 显式写 errno,调用方读到的永远是本次操作的原因,不是上一次调用的残留。
pub fn setErrno(code: std.c.E) void {
    std.c._errno().* = @intFromEnum(code);
}

const S_IFREG: u32 = 0o100000;

pub const FileInfo = struct {
    size: u64,
    is_regular: bool,
    link_count: u64,
    mode: u32,
    /// Stable identity for one open file while the descriptor remains live.
    /// Security-sensitive pathname re-observation must compare both fields;
    /// matching size/content alone cannot detect a same-byte final-path swap.
    device: u64,
    inode: u64,
    /// Owner. Zero on Windows, where the concept does not map; callers that
    /// need ownership there must use a Windows-specific check instead of
    /// trusting this field.
    uid: u32,
    /// True for a directory. `is_regular` answers the common case; a caller
    /// that hands a pathname to another process has to know the difference.
    is_dir: bool,
    /// Last data modification, wall-clock nanoseconds since the Unix epoch
    /// (Windows: 100 ns resolution). For a file never written since it was
    /// created, its creation time.
    modified_wall_ns: i128,
};

/// 对已打开 fd 做类型与大小检查。安全敏感读取必须先 open(O_NOFOLLOW)，再 fstat fd，
/// 不能只 lstat path 后 open（两步之间可被换成 symlink/FIFO）。
pub fn fileInfo(fd: Fd) error{StatFailed}!FileInfo {
    if (is_windows) {
        var st: Stat64 = undefined;
        if (_fstat64(fd, &st) != 0 or st.st_size < 0) return error.StatFailed;
        return .{
            .size = @intCast(st.st_size),
            .is_regular = (@as(u32, st.st_mode) & S_IFMT) == S_IFREG,
            .link_count = @intCast(@max(st.st_nlink, 0)),
            .mode = @intCast(st.st_mode),
            .device = @intCast(st.st_dev),
            .inode = @intCast(st.st_ino),
            .uid = 0,
            .is_dir = (@as(u32, st.st_mode) & S_IFMT) == S_IFDIR,
            .modified_wall_ns = windowsModifiedNs(fd) orelse @as(i128, st.st_mtime) * std.time.ns_per_s,
        };
    }
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        const empty_path: [*:0]const u8 = "";
        const AT_EMPTY_PATH: u32 = 0x1000;
        const rc = std.os.linux.statx(fd, empty_path, AT_EMPTY_PATH, std.os.linux.STATX.BASIC_STATS, &stx);
        if (@as(isize, @bitCast(rc)) < 0) return error.StatFailed;
        return .{
            .size = stx.size,
            .is_regular = (@as(u32, stx.mode) & S_IFMT) == S_IFREG,
            .link_count = stx.nlink,
            .mode = stx.mode,
            .device = (@as(u64, stx.dev_major) << 32) | @as(u64, stx.dev_minor),
            .inode = stx.ino,
            .uid = stx.uid,
            .is_dir = (@as(u32, stx.mode) & S_IFMT) == S_IFDIR,
            .modified_wall_ns = @as(i128, stx.mtime.sec) * std.time.ns_per_s + stx.mtime.nsec,
        };
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstat(fd, &st) != 0 or st.size < 0) return error.StatFailed;
    return .{
        .size = @intCast(st.size),
        .is_regular = (@as(u32, @intCast(st.mode)) & S_IFMT) == S_IFREG,
        .link_count = @intCast(st.nlink),
        .mode = @intCast(st.mode),
        .device = deviceNumber(st.dev),
        .inode = @intCast(st.ino),
        .uid = @intCast(st.uid),
        .is_dir = (@as(u32, @intCast(st.mode)) & S_IFMT) == S_IFDIR,
        .modified_wall_ns = @as(i128, st.mtime().sec) * std.time.ns_per_s + st.mtime().nsec,
    };
}

fn deviceNumber(dev: anytype) u64 {
    return switch (@typeInfo(@TypeOf(dev)).int.signedness) {
        .signed => @bitCast(@as(i64, dev)),
        .unsigned => dev,
    };
}

pub const FileIdentity = extern struct {
    volume: u64,
    id: [16]u8,
};

pub fn regularFileIdentity(fd: Fd) error{StatFailed}!?FileIdentity {
    const info = try fileInfo(fd);
    if (!info.is_regular) return null;
    if (!is_windows) return .{ .volume = info.device, .id = @bitCast(@as(u128, info.inode)) };

    const raw = _get_osfhandle(fd);
    if (raw == -1) return error.StatFailed;
    const handle: std.os.windows.HANDLE = @ptrFromInt(@as(usize, @bitCast(raw)));
    const FileIdInfo = 18;
    var identity: FileIdentity = undefined;
    if (GetFileInformationByHandleEx(handle, FileIdInfo, &identity, @sizeOf(FileIdentity)) == 0) return error.StatFailed;
    return identity;
}

extern "kernel32" fn GetFileInformationByHandleEx(handle: std.os.windows.HANDLE, class: u32, info: *anyopaque, size: u32) callconv(.winapi) c_int;

/// `_fstat64` keeps whole seconds; the handle's write time has 100 ns.
fn windowsModifiedNs(fd: Fd) ?i128 {
    const raw = _get_osfhandle(fd);
    if (raw == -1) return null;
    var written: std.os.windows.FILETIME = undefined;
    if (GetFileTime(@ptrFromInt(@as(usize, @bitCast(raw))), null, null, &written) == 0) return null;
    const ticks = (@as(i128, written.dwHighDateTime) << 32) | written.dwLowDateTime;
    // FILETIME counts 100 ns ticks from 1601-01-01.
    return (ticks - 116_444_736_000_000_000) * 100;
}
extern "kernel32" fn GetFileTime(
    hFile: *anyopaque,
    lpCreationTime: ?*std.os.windows.FILETIME,
    lpLastAccessTime: ?*std.os.windows.FILETIME,
    lpLastWriteTime: ?*std.os.windows.FILETIME,
) callconv(.winapi) c_int;

// Windows 路径 stat(对目录也有效)。
const WIN32_FILE_ATTRIBUTE_DATA = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: [2]u32,
    ftLastAccessTime: [2]u32,
    ftLastWriteTime: [2]u32,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
};
extern "kernel32" fn GetFileAttributesExW(lpFileName: [*:0]const u16, fInfoLevelId: i32, lpFileInformation: *WIN32_FILE_ATTRIBUTE_DATA) callconv(.winapi) c_int;
extern "kernel32" fn GetDiskFreeSpaceExW(
    lpDirectoryName: ?[*:0]const u16,
    lpFreeBytesAvailableToCaller: *u64,
    lpTotalNumberOfBytes: ?*u64,
    lpTotalNumberOfFreeBytes: ?*u64,
) callconv(.winapi) c_int;

pub fn freeDiskBytes(path_z: [*:0]const u8) ?u64 {
    if (is_windows) {
        const path = std.mem.span(path_z);
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(path, &wbuf) catch return null;
        var available: u64 = 0;
        var total: u64 = 0;
        if (GetDiskFreeSpaceExW(wide.ptr, &available, &total, null) == 0) return null;
        return freeBytesFromTotals(available, total);
    } else if (builtin.os.tag == .linux) {
        const statfs_c = @cImport(@cInclude("sys/statfs.h"));
        var st: statfs_c.struct_statfs = undefined;
        if (statfs_c.statfs(path_z, &st) != 0) return null;
        return freeBytesFromFsStat(&st);
    } else {
        const statvfs_c = @cImport(@cInclude("sys/statvfs.h"));
        var st: statvfs_c.struct_statvfs = undefined;
        if (statvfs_c.statvfs(path_z, &st) != 0) return null;
        return freeBytesFromFsStat(&st);
    }
}

fn freeBytesFromFsStat(st: anytype) ?u64 {
    const avail: u64 = std.math.cast(u64, st.f_bavail) orelse return null;
    const total_blocks: u64 = std.math.cast(u64, st.f_blocks) orelse return null;
    const frsize: u64 = std.math.cast(u64, st.f_frsize) orelse return null;
    const bsize: u64 = std.math.cast(u64, st.f_bsize) orelse return null;
    return freeBytesFromStatvfs(avail, total_blocks, frsize, bsize);
}

fn freeBytesFromTotals(available: u64, total: u64) ?u64 {
    if (total == 0) return null;
    return available;
}

fn freeBytesFromStatvfs(avail_blocks: u64, total_blocks: u64, frsize: u64, bsize: u64) ?u64 {
    const unit = if (frsize != 0) frsize else bsize;
    if (unit == 0 or total_blocks == 0) return null;
    return std.math.mul(u64, avail_blocks, unit) catch null;
}

pub const StatInfo = struct { mtime_ns: i128, size: u64 };

/// 从 fd stat 出 mtime_ns 和 size。
/// Linux：std.c.fstat 为 void，必须走 statx。
/// macOS/BSD：std.c.Stat 可用，直接 fstat。
pub fn statFd(fd: Fd) !StatInfo {
    if (is_windows) {
        var st: Stat64 = undefined;
        if (_fstat64(fd, &st) != 0) return error.StatFailed;
        return .{ .mtime_ns = windowsModifiedNs(fd) orelse @as(i128, st.st_mtime) * std.time.ns_per_s, .size = @intCast(st.st_size) };
    }
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        const empty_path: [*:0]const u8 = "";
        // AT_EMPTY_PATH（0x1000）让 statx 对 fd 本身 stat
        const AT_EMPTY_PATH: u32 = 0x1000;
        const rc = std.os.linux.statx(fd, empty_path, AT_EMPTY_PATH, std.os.linux.STATX.BASIC_STATS, &stx);
        if (@as(isize, @bitCast(rc)) < 0) return error.StatFailed;
        const sec: i128 = @intCast(stx.mtime.sec);
        const nsec: i128 = @intCast(stx.mtime.nsec);
        return .{ .mtime_ns = sec * std.time.ns_per_s + nsec, .size = stx.size };
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(fd, &st) != 0) return error.StatFailed;
        const mt = st.mtime();
        const sec: i128 = @intCast(mt.sec);
        const nsec: i128 = @intCast(mt.nsec);
        return .{
            .mtime_ns = sec * std.time.ns_per_s + nsec,
            .size = @intCast(st.size),
        };
    }
}

/// 从 path 打开并 stat；caller 不需要 fd 时用这个。
pub fn statPath(path: []const u8) !StatInfo {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len >= buf.len) return error.PathTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(&buf);

    if (is_windows) {
        // **GetFileAttributesExW 而非 open+fstat**:Windows _open 打不开目录 → 对目录路径
        // (Grep/Glob 的搜索目录参数)会误判 StatFailed。GetFileAttributesEx 对文件/目录都работает。
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wlen = std.unicode.utf8ToUtf16Le(&wbuf, path) catch return error.StatFailed;
        if (wlen >= wbuf.len) return error.StatFailed;
        wbuf[wlen] = 0;
        var data: WIN32_FILE_ATTRIBUTE_DATA = undefined;
        if (GetFileAttributesExW(@ptrCast(&wbuf), 0, &data) == 0) return error.StatFailed;
        // FILETIME(100ns since 1601)→ unix ns
        const ticks: i128 = (@as(i128, data.ftLastWriteTime[1]) << 32) | @as(i128, data.ftLastWriteTime[0]);
        const mtime_ns = (ticks - 116_444_736_000_000_000) * 100;
        const size: u64 = (@as(u64, data.nFileSizeHigh) << 32) | @as(u64, data.nFileSizeLow);
        return .{ .mtime_ns = mtime_ns, .size = size };
    }
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        const AT_FDCWD: std.c.fd_t = -100;
        const rc = std.os.linux.statx(AT_FDCWD, path_z, 0, std.os.linux.STATX.BASIC_STATS, &stx);
        if (@as(isize, @bitCast(rc)) < 0) return error.StatFailed;
        const sec: i128 = @intCast(stx.mtime.sec);
        const nsec: i128 = @intCast(stx.mtime.nsec);
        return .{ .mtime_ns = sec * std.time.ns_per_s + nsec, .size = stx.size };
    } else {
        // macOS arm64: std.c.stat 绑定缺失（private.stat 未声明）。改为 open + fstat。
        const fd = open(path_z, nonBlocking(.{ .ACCMODE = .RDONLY }), @as(std.c.mode_t, 0));
        if (fd < 0) return error.StatFailed;
        defer _ = close(fd);
        return statFd(fd);
    }
}

/// 禁止 fd 穿过后续 exec 边界。POSIX 用 FD_CLOEXEC；Windows 清底层 HANDLE 的
/// HANDLE_FLAG_INHERIT，避免 bInheritHandles=TRUE 的工具子进程拿到可信 artifact fd。
pub fn makeCloseOnExec(fd: Fd) error{CloseOnExecFailed}!void {
    if (is_windows) {
        const raw = _get_osfhandle(fd);
        if (raw == -1) return error.CloseOnExecFailed;
        if (SetHandleInformation(@ptrFromInt(@as(usize, @bitCast(raw))), HANDLE_FLAG_INHERIT, 0) == 0)
            return error.CloseOnExecFailed;
        return;
    }
    const current = std.c.fcntl(fd, std.c.F.GETFD);
    if (current < 0 or std.c.fcntl(fd, std.c.F.SETFD, current | std.c.FD_CLOEXEC) < 0)
        return error.CloseOnExecFailed;
}

/// Take an exclusive advisory lock that lasts exactly as long as this open
/// file: the system drops it when the descriptor is closed, which includes the
/// process dying by any signal. `WouldBlock` means another open of the same
/// file holds it now — in another process or in this one, since the lock
/// belongs to the open file, not to the process.
///
/// POSIX `flock(LOCK_EX | LOCK_NB)`. Windows `LockFileEx` on one byte far past
/// any content: a Windows byte-range lock is mandatory for its range, and a
/// reader that finds the lock taken must still read what the file says.
pub fn tryLockExclusive(fd: Fd) error{ WouldBlock, LockFailed }!void {
    return tryLock(fd, .exclusive);
}

pub fn tryLockShared(fd: Fd) error{ WouldBlock, LockFailed }!void {
    return tryLock(fd, .shared);
}

fn tryLock(fd: Fd, mode: enum { shared, exclusive }) error{ WouldBlock, LockFailed }!void {
    if (is_windows) {
        const raw = _get_osfhandle(fd);
        if (raw == -1) return error.LockFailed;
        var overlapped: Overlapped = .{ .OffsetHigh = lock_range_offset_high };
        const flags: u32 = LOCKFILE_FAIL_IMMEDIATELY | switch (mode) {
            .shared => 0,
            .exclusive => LOCKFILE_EXCLUSIVE_LOCK,
        };
        if (LockFileEx(@ptrFromInt(@as(usize, @bitCast(raw))), flags, 0, 1, 0, &overlapped) == 0)
            return if (GetLastError() == ERROR_LOCK_VIOLATION) error.WouldBlock else error.LockFailed;
        return;
    }
    const operation: c_int = switch (mode) {
        .shared => std.c.LOCK.SH,
        .exclusive => std.c.LOCK.EX,
    };
    while (std.c.flock(fd, operation | std.c.LOCK.NB) != 0) {
        if (lastErrnoIs(.INTR)) continue;
        return if (lastErrnoIs(.AGAIN)) error.WouldBlock else error.LockFailed;
    }
}

pub fn unlock(fd: Fd) void {
    if (is_windows) {
        const raw = _get_osfhandle(fd);
        if (raw == -1) return;
        var overlapped: Overlapped = .{ .OffsetHigh = lock_range_offset_high };
        _ = UnlockFileEx(@ptrFromInt(@as(usize, @bitCast(raw))), 0, 1, 0, &overlapped);
        return;
    }
    while (std.c.flock(fd, std.c.LOCK.UN) != 0 and lastErrnoIs(.INTR)) {}
}

pub fn lockFirstByte(fd: Fd) error{LockFailed}!void {
    if (is_windows) {
        const raw = _get_osfhandle(fd);
        if (raw == -1) return error.LockFailed;
        var overlapped: Overlapped = .{};
        if (LockFileEx(@ptrFromInt(@as(usize, @bitCast(raw))), LOCKFILE_EXCLUSIVE_LOCK, 0, 1, 0, &overlapped) == 0)
            return error.LockFailed;
    } else {
        while (std.c.flock(fd, std.c.LOCK.EX) != 0) {
            if (!lastErrnoIs(.INTR)) return error.LockFailed;
        }
    }
}

pub fn tryLockFirstByte(fd: Fd) error{LockFailed}!bool {
    if (is_windows) {
        const raw = _get_osfhandle(fd);
        if (raw == -1) return error.LockFailed;
        var overlapped: Overlapped = .{};
        if (LockFileEx(@ptrFromInt(@as(usize, @bitCast(raw))), LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &overlapped) != 0)
            return true;
        if (GetLastError() == ERROR_LOCK_VIOLATION) return false;
        return error.LockFailed;
    }
    while (std.c.flock(fd, std.c.LOCK.EX | std.c.LOCK.NB) != 0) {
        if (lastErrnoIs(.INTR)) continue;
        if (lastErrnoIs(.AGAIN)) return false;
        return error.LockFailed;
    }
    return true;
}

/// 4 GiB × 0x4000_0000: past any file this lock guards.
const lock_range_offset_high: u32 = 0x4000_0000;
const LOCKFILE_FAIL_IMMEDIATELY: u32 = 0x1;
const LOCKFILE_EXCLUSIVE_LOCK: u32 = 0x2;
const ERROR_LOCK_VIOLATION: u32 = 33;
const Overlapped = extern struct {
    Internal: usize = 0,
    InternalHigh: usize = 0,
    Offset: u32 = 0,
    OffsetHigh: u32 = 0,
    hEvent: ?*anyopaque = null,
};
extern "kernel32" fn LockFileEx(
    hFile: *anyopaque,
    dwFlags: u32,
    dwReserved: u32,
    nNumberOfBytesToLockLow: u32,
    nNumberOfBytesToLockHigh: u32,
    lpOverlapped: *Overlapped,
) callconv(.winapi) c_int;
extern "kernel32" fn UnlockFileEx(
    hFile: *anyopaque,
    dwReserved: u32,
    nNumberOfBytesToUnlockLow: u32,
    nNumberOfBytesToUnlockHigh: u32,
    lpOverlapped: *Overlapped,
) callconv(.winapi) c_int;

const Stat64 = extern struct {
    st_dev: u32,
    st_ino: u16,
    st_mode: u16,
    st_nlink: i16,
    st_uid: i16,
    st_gid: i16,
    st_rdev: u32,
    st_size: i64,
    st_atime: i64,
    st_mtime: i64,
    st_ctime: i64,
};
extern "c" fn _fstat64(fd: c_int, buf: *Stat64) c_int;
extern "c" fn _get_osfhandle(fd: c_int) isize;
const HANDLE_FLAG_INHERIT: u32 = 0x1;
extern "kernel32" fn SetHandleInformation(handle: *anyopaque, mask: u32, flags: u32) callconv(.winapi) c_int;

/// `open` 的 error-union 包装:收编全仓 `std.posix.openat(AT.FDCWD, …) catch/try` 样板
/// (std.posix.openat 在 Windows 无 AT.FDCWD、返回 HANDLE 而非 c_int fd)。语义等价:失败
/// 返 error.OpenFailed(不区分 errno——原调用方几乎都 blanket `catch return error.X`,
/// 无一按 errno 分支)。返回 pfs c_int fd,与 pfs.read/write/close 直接配套。
pub fn openZ(path: []const u8, flags: O, mode: c_uint) error{OpenFailed}!Fd {
    // 接受**非**哨兵 slice(对齐 std.posix.openat 契约:它也收 []const u8 内部补 NUL),
    // 故所有旧 openat 站点无论传 slice 还是 [:0] 都直接通过。
    var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len >= pbuf.len) {
        setErrno(.NAMETOOLONG); // 没调 CRT 也给出本次失败的原因:调用方按 errno 分类(#121)
        return error.OpenFailed;
    }
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    const fd = open(@ptrCast(&pbuf), flags, mode);
    if (fd < 0) return error.OpenFailed;
    return fd;
}

pub const NoLinkOpenError = error{ OpenFailed, PathChanged };

const darwin_nofollow_any: u32 = 0x20000000;

pub fn openWithoutLinks(path: []const u8, flags: O, mode: c_uint) NoLinkOpenError!Fd {
    var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len == 0 or path.len >= pbuf.len) {
        setErrno(.NAMETOOLONG);
        return error.OpenFailed;
    }
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(&pbuf);
    if (is_windows) {
        return windowsOpenWithoutLinks(path, path_z, flags, mode);
    } else if (builtin.os.tag == .linux) {
        return linuxOpenWithoutLinks(pbuf[0..path.len :0], flags, mode);
    } else {
        var no_links = flags;
        no_links.NOFOLLOW = false;
        no_links.CLOEXEC = true;
        const raw: u32 = @bitCast(no_links);
        const fd = std.c.open(path_z, @bitCast(raw | darwin_nofollow_any), mode);
        if (fd >= 0) return fd;
        return if (lastErrnoIs(.LOOP)) error.PathChanged else error.OpenFailed;
    }
}

fn linuxOpenWithoutLinks(path: [:0]u8, flags: O, mode: c_uint) NoLinkOpenError!Fd {
    if (path[0] != '/') {
        setErrno(.INVAL);
        return error.OpenFailed;
    }
    const dir_flags: O = .{ .PATH = true, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    var dir = std.c.open("/", .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, @as(std.c.mode_t, 0));
    if (dir < 0) return error.OpenFailed;
    defer _ = std.c.close(dir);
    const base_start = (std.mem.lastIndexOfScalar(u8, path, '/') orelse 0) + 1;
    if (base_start >= path.len) {
        setErrno(.ISDIR);
        return error.OpenFailed;
    }
    var start: usize = 1;
    while (start < base_start) {
        var end = start;
        while (path[end] != '/') end += 1;
        if (end > start) {
            path[end] = 0;
            const next = std.c.openat(dir, path[start..end :0].ptr, dir_flags, @as(std.c.mode_t, 0));
            if (next < 0) {
                const replaced_by_link = lastErrnoIs(.LOOP) or (lastErrnoIs(.NOTDIR) and linuxIsLinkAt(dir, path[start..end :0].ptr));
                path[end] = '/';
                if (replaced_by_link) {
                    setErrno(.LOOP);
                    return error.PathChanged;
                }
                return error.OpenFailed;
            }
            path[end] = '/';
            _ = std.c.close(dir);
            dir = next;
        }
        start = end + 1;
    }
    var final = flags;
    final.NOFOLLOW = true;
    final.CLOEXEC = true;
    const fd = std.c.openat(dir, path[base_start..].ptr, final, mode);
    if (fd >= 0) return fd;
    return if (lastErrnoIs(.LOOP)) error.PathChanged else error.OpenFailed;
}

fn linuxIsLinkAt(dir: Fd, name: [*:0]const u8) bool {
    if (builtin.os.tag != .linux) return false;
    var stx: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(dir, name, 0x100, std.os.linux.STATX.BASIC_STATS, &stx);
    if (@as(isize, @bitCast(rc)) < 0) return false;
    return (@as(u32, stx.mode) & S_IFMT) == S_IFLNK;
}

fn windowsOpenWithoutLinks(path: []const u8, path_z: [*:0]const u8, flags: O, mode: c_uint) NoLinkOpenError!Fd {
    var deferred = flags;
    deferred.TRUNC = false;
    deferred.NOFOLLOW = true;
    const fd = open(path_z, deferred, mode);
    if (fd < 0) return if (lastErrnoIs(.LOOP)) error.PathChanged else error.OpenFailed;
    errdefer close(fd);
    var final_buf: [std.fs.max_path_bytes]u8 = undefined;
    const final = windowsFdFinalPath(fd, volumeNameForm(path), &final_buf) orelse return error.OpenFailed;
    if (!sameWindowsPath(final, path)) {
        setErrno(.LOOP);
        return error.PathChanged;
    }
    if (flags.TRUNC) setSize(fd, 0) catch return error.OpenFailed;
    return fd;
}

fn windowsFdFinalPath(fd: Fd, form: VolumeNameForm, out: []u8) ?[]const u8 {
    if (!is_windows) return null;
    const raw = _get_osfhandle(fd);
    if (raw == -1) return null;
    const fetcher = HandleNames{ .handle = @ptrFromInt(@as(usize, @bitCast(raw))) };
    if (builtin.is_test and volume_name_failures_for_test.contains(form)) return null;
    const reported = fetcher.fetch(form, out) orelse return null;
    return spellVolumeName(form, reported, out);
}

pub const VolumeNameForm = enum(u32) { dos = 0, guid = 1, nt = 2 };

pub var volume_name_failures_for_test: std.EnumSet(VolumeNameForm) = .initEmpty();

const verbatim_volume_prefix = "\\\\?\\Volume{";
const nt_device_root = "\\\\?\\GLOBALROOT";

pub fn volumeNameForm(path: []const u8) VolumeNameForm {
    if (startsWithIgnoreCase(path, verbatim_volume_prefix)) return .guid;
    if (startsWithIgnoreCase(path, nt_device_root ++ "\\")) return .nt;
    return .dos;
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

pub fn spellVolumeName(form: VolumeNameForm, reported: []const u8, out: []u8) ?[]const u8 {
    switch (form) {
        .dos => {
            if (!std.mem.startsWith(u8, reported, verbatim_prefix)) return copyInto(out, 0, reported);
            const rest = reported[verbatim_prefix.len..];
            if (!startsWithIgnoreCase(rest, verbatim_unc_marker)) return copyInto(out, 0, rest);
            const spelled = copyInto(out, 2, rest[verbatim_unc_marker.len..]) orelse return null;
            out[0] = '\\';
            out[1] = '\\';
            return spelled;
        },
        .guid => return if (startsWithIgnoreCase(reported, verbatim_volume_prefix)) copyInto(out, 0, reported) else null,
        .nt => {
            if (reported.len == 0 or reported[0] != '\\') return null;
            const spelled = copyInto(out, nt_device_root.len, reported) orelse return null;
            @memcpy(out[0..nt_device_root.len], nt_device_root);
            return spelled;
        },
    }
}

fn copyInto(out: []u8, offset: usize, text: []const u8) ?[]const u8 {
    if (out.len < offset + text.len) return null;
    const dest = out[offset..][0..text.len];
    if (@intFromPtr(dest.ptr) <= @intFromPtr(text.ptr)) std.mem.copyForwards(u8, dest, text) else std.mem.copyBackwards(u8, dest, text);
    return out[0 .. offset + text.len];
}

pub fn firstVolumeSpelling(fetcher: anytype, out: []u8) ?[]const u8 {
    for ([_]VolumeNameForm{ .dos, .guid, .nt }) |form| {
        if (builtin.is_test and volume_name_failures_for_test.contains(form)) continue;
        const reported = fetcher.fetch(form, out) orelse continue;
        if (spellVolumeName(form, reported, out)) |spelled| return spelled;
    }
    return null;
}

const HandleNames = struct {
    handle: std.os.windows.HANDLE,

    fn fetch(self: HandleNames, form: VolumeNameForm, out: []u8) ?[]const u8 {
        if (!is_windows) return null;
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const n = GetFinalPathNameByHandleW(self.handle, &wbuf, wbuf.len, @intFromEnum(form));
        if (n == 0 or n >= wbuf.len) return null;
        const plain = fromWide(wbuf[0..n], out) orelse return null;
        return std.mem.span(plain);
    }
};

pub fn fdFinalPath(fd: Fd, out: []u8) ?[]const u8 {
    switch (builtin.os.tag) {
        .windows => {
            const raw = _get_osfhandle(fd);
            if (raw == -1) return null;
            return firstVolumeSpelling(HandleNames{ .handle = @ptrFromInt(@as(usize, @bitCast(raw))) }, out);
        },
        .macos, .ios, .tvos, .watchos, .visionos => {
            if (out.len < 1024) return null;
            if (std.c.fcntl(fd, std.c.F.GETPATH, out.ptr) == -1) return null;
            return std.mem.sliceTo(out, 0);
        },
        .linux => {
            var link_buf: [32]u8 = undefined;
            const link = std.fmt.bufPrintZ(&link_buf, "/proc/self/fd/{d}", .{fd}) catch return null;
            const count = std.c.readlink(link.ptr, out.ptr, out.len);
            if (count <= 0 or @as(usize, @intCast(count)) >= out.len) return null;
            return out[0..@intCast(count)];
        },
        else => return null,
    }
}

test "fdFinalPath names the physical file an open descriptor refers to" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "opened.txt", .data = "x" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const path = try std.fs.path.joinZ(std.testing.allocator, &.{ root, "opened.txt" });
    defer std.testing.allocator.free(path);
    const fd = try openZ(path, .{ .ACCMODE = .RDONLY }, 0);
    defer close(fd);
    const expected_buf = try std.testing.allocator.alloc(u8, std.fs.max_path_bytes);
    defer std.testing.allocator.free(expected_buf);
    const expected = finalPathAnyVolume(path.ptr, expected_buf) orelse return error.SkipZigTest;
    const got_buf = try std.testing.allocator.alloc(u8, std.fs.max_path_bytes);
    defer std.testing.allocator.free(got_buf);
    const got = fdFinalPath(fd, got_buf) orelse return error.SkipZigTest;
    try std.testing.expectEqualStrings(expected, got);
}

pub fn finalPathAnyVolume(file_name: [*:0]const u8, resolved_name: []u8) ?[]const u8 {
    if (is_windows) {
        const win = std.os.windows;
        var wbuf: [win.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(file_name), &wbuf) catch return null;
        const handle = CreateFileW(wide.ptr, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, null);
        if (handle == win.INVALID_HANDLE_VALUE) return null;
        defer win.CloseHandle(handle);
        return firstVolumeSpelling(HandleNames{ .handle = handle }, resolved_name);
    } else {
        const resolved = std.c.realpath(file_name, resolved_name.ptr) orelse return null;
        return std.mem.span(resolved);
    }
}

fn sameWindowsPath(opened: []const u8, expected: []const u8) bool {
    var opened_segments = std.mem.tokenizeAny(u8, opened, "/\\");
    var expected_segments = std.mem.tokenizeAny(u8, expected, "/\\");
    while (true) {
        const got = opened_segments.next();
        const want = expected_segments.next();
        if (got == null or want == null) return got == null and want == null;
        if (!std.ascii.eqlIgnoreCase(got.?, win32SegmentSpelling(want.?))) return false;
    }
}

fn win32SegmentSpelling(segment: []const u8) []const u8 {
    if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return segment;
    const trimmed = std.mem.trimEnd(u8, segment, ". ");
    return if (trimmed.len == 0) segment else trimmed;
}

/// `read` 的 error-union 包装:收编 `std.posix.read(fd, buf) catch …` 样板。返回读到字节
/// 数(0=EOF);<0 → error.ReadFailed。
pub fn readZ(fd: Fd, buf: []u8) error{ReadFailed}!usize {
    const n = read(fd, buf);
    if (n < 0) return error.ReadFailed;
    return @intCast(n);
}

/// 读取，返回读到字节数（0=EOF，<0=错误）。
pub fn read(fd: c_int, buf: []u8) isize {
    if (is_windows) {
        const n = _read(fd, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(c_uint))));
        return n;
    }
    return std.c.read(fd, buf.ptr, buf.len);
}

/// 写入，返回写出字节数（<0=错误）。
pub fn write(fd: c_int, buf: []const u8) isize {
    if (is_windows) {
        const n = _write(fd, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(c_uint))));
        return n;
    }
    return std.c.write(fd, buf.ptr, buf.len);
}

/// Write all of `bytes`, retrying a write that a signal cut short before it
/// moved a byte (EINTR: the REPL's SIGWINCH handler has no SA_RESTART, so a
/// resize interrupts a write the terminal is blocking). False when a write
/// fails or makes no progress; what was written stays written. Windows writes
/// never report EINTR, so a stale errno there is not taken for one.
pub fn writeAll(fd: c_int, bytes: []const u8) bool {
    return writeAllVia(write, fd, bytes);
}

fn writeAllVia(comptime writeFn: fn (c_int, []const u8) isize, fd: c_int, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len > 0) {
        const n = writeFn(fd, rest);
        if (n < 0) {
            if (!is_windows and lastErrnoIs(.INTR)) continue;
            return false;
        }
        if (n == 0) return false;
        rest = rest[@intCast(n)..];
    }
    return true;
}

const FakeWrite = struct {
    /// What each call does: a byte count, or an errno to fail with.
    const Step = union(enum) { wrote: usize, fail: std.c.E };
    var steps: []const Step = &.{};
    var calls: usize = 0;
    var out: [64]u8 = undefined;
    var len: usize = 0;

    fn reset(script: []const Step) void {
        steps = script;
        calls = 0;
        len = 0;
    }

    fn write(_: c_int, buf: []const u8) isize {
        const step = steps[calls];
        calls += 1;
        switch (step) {
            .wrote => |n| {
                const take = @min(n, buf.len);
                @memcpy(out[len..][0..take], buf[0..take]);
                len += take;
                return @intCast(take);
            },
            .fail => |code| {
                std.c._errno().* = @intFromEnum(code);
                return -1;
            },
        }
    }
};

test "writeAll retries a write a signal interrupted and finishes the frame" {
    if (is_windows) return error.SkipZigTest;
    FakeWrite.reset(&.{ .{ .wrote = 3 }, .{ .fail = .INTR }, .{ .wrote = 64 } });
    try std.testing.expect(writeAllVia(FakeWrite.write, 1, "frame-bytes"));
    try std.testing.expectEqualStrings("frame-bytes", FakeWrite.out[0..FakeWrite.len]);
    try std.testing.expectEqual(@as(usize, 3), FakeWrite.calls);
}

test "writeAll stops on a real write error and on a write that moves nothing" {
    FakeWrite.reset(&.{ .{ .wrote = 2 }, .{ .fail = .IO }, .{ .wrote = 64 } });
    try std.testing.expect(!writeAllVia(FakeWrite.write, 1, "frame"));
    try std.testing.expectEqualStrings("fr", FakeWrite.out[0..FakeWrite.len]);
    try std.testing.expectEqual(@as(usize, 2), FakeWrite.calls);

    FakeWrite.reset(&.{ .{ .wrote = 0 }, .{ .wrote = 64 } });
    try std.testing.expect(!writeAllVia(FakeWrite.write, 1, "frame"));
    try std.testing.expectEqual(@as(usize, 1), FakeWrite.calls);
}

/// 刷盘。POSIX fsync / Windows _commit。
pub fn fsync(fd: c_int) void {
    fsyncChecked(fd) catch {};
}

/// 可观测的刷盘结果。安全控制面不能用上面的 best-effort 包装，否则磁盘错误会被
/// 误报成“授权/观测已经持久化”。
pub fn fsyncChecked(fd: c_int) error{SyncFailed}!void {
    if (is_windows) {
        if (_commit(fd) != 0) return error.SyncFailed;
    } else {
        if (std.c.fsync(fd) != 0) return error.SyncFailed;
    }
}

/// Resize one already-open regular file descriptor.  Security-sensitive
/// read/compare/write paths use this instead of reopening the pathname with
/// O_TRUNC, which would reintroduce a path-swap race after validation.
pub fn setSize(fd: Fd, size: u64) error{ResizeFailed}!void {
    if (size > std.math.maxInt(i64)) return error.ResizeFailed;
    if (is_windows) {
        if (_chsize_s(fd, @intCast(size)) != 0) return error.ResizeFailed;
    } else {
        if (std.c.ftruncate(fd, @intCast(size)) != 0) return error.ResizeFailed;
    }
}

/// 规范化绝对路径。签名对齐 std.c.realpath(失败返 null;`resolved_name` 至少
/// `std.fs.max_path_bytes` 字节)。POSIX realpath(解 symlink;不存在的路径失败)。
///
/// Windows:**词法**规范化(`_wfullpath`:补全成绝对路径、折叠 `.`/`..`、统一分隔符),不跟随
/// symlink/junction,也不改大小写、不展开 8.3 短名、不把映射盘符换成 UNC——调用方拿它和自己拼的
/// 路径做前缀比较(workspace root、权限规则、memdir),物理化会让 `Z:\proj` 与 `\\srv\share\proj`
/// 对不上。要物理路径(相邻产物定位)用 `finalPath`。路径不存在照样成功(与 POSIX 不同,沿袭
/// `_fullpath` 的旧契约)。宽字符版:窄字符 `_fullpath` 按 ANSI 代码页解码 UTF-8 字节,会把中文
/// 路径里的 `\` 吃进双字节字符(#121)。
pub fn realpath(file_name: [*:0]const u8, resolved_name: [*]u8) ?[*:0]u8 {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(file_name), &wbuf) catch return null;
        var abs: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const resolved = _wfullpath(&abs, wide.ptr, abs.len) orelse return null;
        return fromWide(std.mem.span(resolved), resolved_name[0..std.fs.max_path_bytes]);
    } else {
        return std.c.realpath(file_name, resolved_name);
    }
}

/// **物理**路径:跟随 symlink 与 junction。POSIX = realpath(3);Windows = `CreateFileW` +
/// `GetFinalPathNameByHandleW`(#140:`_fullpath` 是纯词法的,经 symlink/junction 启动的
/// metacodes.exe 会把相邻的 rg/kernel/tinykg 找到链接旁边而不是真二进制旁边)。打不开
/// (不存在、无权限)→ null,与 POSIX realpath 对不存在路径失败一致——调用方决定退路
/// (`selfExeRealPath` 退回被调用路径)。Windows 上给出的是磁盘上的规范形态(真实大小写、
/// 长文件名、映射盘符展开成 `\\server\share`),与用户输入比对时须对两端做物理化与词法归一化。
pub fn finalPath(file_name: [*:0]const u8, resolved_name: [*]u8) ?[*:0]u8 {
    if (is_windows) {
        return windowsFinalPath(std.mem.span(file_name), resolved_name);
    } else {
        return std.c.realpath(file_name, resolved_name);
    }
}

/// 经句柄取物理路径(见 `finalPath`)。任何一步失败 → null。
fn windowsFinalPath(path: []const u8, resolved_name: [*]u8) ?[*:0]u8 {
    const win = std.os.windows;
    var wbuf: [win.PATH_MAX_WIDE + 1]u16 = undefined;
    const wide = toWide(path, &wbuf) catch return null;
    // 0 访问权限 + 全部共享位:只取路径,不与任何已打开的句柄冲突;BACKUP_SEMANTICS 才能打开目录。
    const handle = CreateFileW(wide.ptr, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, null);
    if (handle == win.INVALID_HANDLE_VALUE) return null;
    defer win.CloseHandle(handle);
    // 输入路径此后不再需要:复用 wbuf 接结果(省一个 64 KiB 栈缓冲)。
    // FILE_NAME_NORMALIZED | VOLUME_NAME_DOS(两者都是 0):`\\?\C:\...` 或 `\\?\UNC\server\share\...`。
    const n = GetFinalPathNameByHandleW(handle, &wbuf, wbuf.len, 0);
    if (n == 0 or n >= wbuf.len) return null;
    return fromWide(stripWin32ExtendedPrefix(wbuf[0..n]), resolved_name[0..std.fs.max_path_bytes]);
}

/// `\\?\C:\x` → `C:\x`;`\\?\UNC\srv\share\x` → `\\srv\share\x`(原地改写一个分隔符,零拷贝)。
fn stripWin32ExtendedPrefix(final: []u16) []u16 {
    const ext = [_]u16{ '\\', '\\', '?', '\\' };
    if (!std.mem.startsWith(u16, final, &ext)) return final;
    const unc = [_]u16{ 'U', 'N', 'C', '\\' };
    if (std.mem.startsWith(u16, final[ext.len..], &unc)) {
        // `\\?\UNC\` 的 `C`(下标 6)改成 `\`,从它起就是 `\\srv\share\...`。
        final[ext.len + 2] = '\\';
        return final[ext.len + 2 ..];
    }
    return final[ext.len..];
}

pub const Win32VerbatimForm = enum { not_verbatim, drive, unc, unsupported };

pub const win32_max_plain_path_units = 259;

const verbatim_prefix = "\\\\?\\";
const verbatim_unc_marker = "UNC\\";
const verbatim_unc_plain_start = verbatim_prefix.len + verbatim_unc_marker.len - 2;

pub fn win32VerbatimForm(path: []const u8) Win32VerbatimForm {
    if (!std.mem.startsWith(u8, path, verbatim_prefix)) return .not_verbatim;
    const rest = path[verbatim_prefix.len..];
    if (rest.len >= 3 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':' and rest[2] == '\\') {
        if (!plainComponents(rest[3..], 0) or !withinPlainLimit(rest)) return .unsupported;
        return .drive;
    }
    if (rest.len >= verbatim_unc_marker.len and std.ascii.eqlIgnoreCase(rest[0..verbatim_unc_marker.len], verbatim_unc_marker)) {
        const tail = rest[verbatim_unc_marker.len..];
        if (std.mem.eql(u8, tail, "?") or std.mem.startsWith(u8, tail, "?\\")) return .unsupported;
        if (!plainComponents(tail, 2) or !withinPlainLimit(path[verbatim_unc_plain_start..])) return .unsupported;
        return .unc;
    }
    return .unsupported;
}

fn withinPlainLimit(plain: []const u8) bool {
    const units = std.unicode.calcUtf16LeLen(plain) catch return false;
    return units <= win32_max_plain_path_units;
}

pub fn stripWin32Verbatim(path: []u8) error{UnsupportedVerbatimPath}![]u8 {
    return switch (win32VerbatimForm(path)) {
        .not_verbatim => path,
        .drive => path[verbatim_prefix.len..],
        .unc => {
            path[verbatim_unc_plain_start] = '\\';
            return path[verbatim_unc_plain_start..];
        },
        .unsupported => error.UnsupportedVerbatimPath,
    };
}

pub fn plainWin32Path(allocator: std.mem.Allocator, path: []const u8) error{ OutOfMemory, UnsupportedVerbatimPath }![]u8 {
    return switch (win32VerbatimForm(path)) {
        .not_verbatim => allocator.dupe(u8, path),
        .drive => allocator.dupe(u8, path[verbatim_prefix.len..]),
        .unc => std.mem.concat(allocator, u8, &.{ "\\\\", path[verbatim_prefix.len + verbatim_unc_marker.len ..] }),
        .unsupported => error.UnsupportedVerbatimPath,
    };
}

fn plainComponents(tail: []const u8, min_count: usize) bool {
    if (tail.len == 0) return min_count == 0;
    var count: usize = 0;
    var components = std.mem.splitScalar(u8, tail, '\\');
    while (components.next()) |component| {
        if (component.len == 0 and components.peek() == null and count > 0) break;
        if (!plainComponent(component)) return false;
        count += 1;
    }
    return count >= min_count;
}

fn plainComponent(component: []const u8) bool {
    if (component.len == 0) return false;
    const last = component[component.len - 1];
    if (last == '.' or last == ' ') return false;
    if (std.mem.indexOfScalar(u8, component, '/') != null) return false;
    return !isWin32ReservedName(component);
}

const reserved_device_names = [_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" };
const reserved_numbered_devices = [_][]const u8{ "COM", "LPT" };
const reserved_device_suffixes = [_][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "\u{B9}", "\u{B2}", "\u{B3}" };

fn isWin32ReservedName(component: []const u8) bool {
    const stem_end = std.mem.indexOfAny(u8, component, ".:") orelse component.len;
    const stem = std.mem.trimEnd(u8, component[0..stem_end], " ");
    for (reserved_device_names) |name| if (std.ascii.eqlIgnoreCase(stem, name)) return true;
    for (reserved_numbered_devices) |device| {
        if (stem.len <= device.len or !std.ascii.eqlIgnoreCase(stem[0..device.len], device)) continue;
        for (reserved_device_suffixes) |suffix| if (std.mem.eql(u8, stem[device.len..], suffix)) return true;
    }
    return false;
}

extern "kernel32" fn CreateFileW(
    lpFileName: [*:0]const u16,
    dwDesiredAccess: u32,
    dwShareMode: u32,
    lpSecurityAttributes: ?*anyopaque,
    dwCreationDisposition: u32,
    dwFlagsAndAttributes: u32,
    hTemplateFile: ?std.os.windows.HANDLE,
) callconv(.winapi) std.os.windows.HANDLE;
extern "kernel32" fn GetFinalPathNameByHandleW(hFile: std.os.windows.HANDLE, lpszFilePath: [*]u16, cchFilePath: u32, dwFlags: u32) callconv(.winapi) u32;
const FILE_SHARE_READ: u32 = 0x1;
const FILE_SHARE_WRITE: u32 = 0x2;
const FILE_SHARE_DELETE: u32 = 0x4;
const OPEN_EXISTING: u32 = 3;
const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x0200_0000;
const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;

/// 原子重命名(**替换**已存在目标)。返回 0 成功、非 0 失败(Windows 失败原因在 GetLastError)。
///
/// POSIX = rename(2):本就原子替换,已打开旧文件的读者继续读旧内容。
/// Windows 先用 POSIX 语义的改名(SetFileInformationByHandle + FileRenameInfoEx,
/// REPLACE_IF_EXISTS | POSIX_SEMANTICS,Windows 10 1607+ 的 NTFS):目标名始终指向旧文件或新文件,
/// 不出现 delete-pending/找不到的窗口,目标被 `openReadShared` 读者(共享 DELETE)打开着也能替换。
/// 系统或文件系统不支持时退回 MoveFileExW + MOVEFILE_REPLACE_EXISTING——它在目标有任何打开句柄时
/// 都会失败(实测:即使读者共享 DELETE),调用方需按 isWindowsTransientFileError 重试。
pub fn renameReplace(from: [*:0]const u8, to: [*:0]const u8) c_int {
    return renameReplaceFlags(from, to, 0);
}

pub const ReplaceFileError = error{ InUse, AccessDenied, ReplaceFailed };

pub fn replaceFile(from: [*:0]const u8, to: [*:0]const u8) ReplaceFileError!void {
    if (renameReplaceFlags(from, to, FILE_RENAME_FLAG_IGNORE_READONLY_ATTRIBUTE) == 0) return;
    if (is_windows) {
        return windowsReplaceFailure(GetLastError());
    } else {
        if (lastErrnoIs(.BUSY) or lastErrnoIs(.TXTBSY)) return error.InUse;
        if (lastErrnoIs(.ACCES) or lastErrnoIs(.PERM) or lastErrnoIs(.ROFS)) return error.AccessDenied;
        return error.ReplaceFailed;
    }
}

fn windowsReplaceFailure(code: u32) ReplaceFileError {
    return switch (code) {
        ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION => error.InUse,
        ERROR_ACCESS_DENIED => error.AccessDenied,
        else => error.ReplaceFailed,
    };
}

const ERROR_ACCESS_DENIED: u32 = 5;
const ERROR_SHARING_VIOLATION: u32 = 32;
const FILE_RENAME_FLAG_IGNORE_READONLY_ATTRIBUTE: u32 = 0x40;

fn renameReplaceFlags(from: [*:0]const u8, to: [*:0]const u8, extra_flags: u32) c_int {
    if (is_windows) {
        var fbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const from_w = toWide(std.mem.span(from), &fbuf) catch return -1;
        // 目标名直接转进 FILE_RENAME_INFO 的 FileName 位置,回退路径也用这同一份 UTF-16。
        var rename_buf: WindowsRenameBuffer = undefined;
        const to_w = toWide(std.mem.span(to), rename_buf.nameBuffer()) catch return -1;
        switch (windowsPosixRenameReplace(from_w, &rename_buf, to_w.len, extra_flags)) {
            .replaced => return 0,
            .failed => return -1,
            .unsupported => {},
        }
        const MOVEFILE_REPLACE_EXISTING: u32 = 0x1;
        const MOVEFILE_WRITE_THROUGH: u32 = 0x8;
        return if (MoveFileExW(from_w.ptr, to_w.ptr, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != 0) 0 else -1;
    }
    return std.c.rename(from, to);
}
extern "kernel32" fn MoveFileExW(lpExistingFileName: [*:0]const u16, lpNewFileName: [*:0]const u16, dwFlags: u32) callconv(.winapi) c_int;
extern "kernel32" fn SetFileInformationByHandle(hFile: std.os.windows.HANDLE, FileInformationClass: u32, lpFileInformation: *anyopaque, dwBufferSize: u32) callconv(.winapi) c_int;

/// Win32 FILE_RENAME_INFO(Flags 与 ReplaceIfExists 共用的联合按 DWORD 取),后接最长的宽路径。
const WindowsRenameBuffer = extern struct {
    flags: u32,
    root_directory: ?std.os.windows.HANDLE,
    file_name_length: u32,
    file_name: [std.os.windows.PATH_MAX_WIDE + 1]u16,

    fn nameBuffer(self: *WindowsRenameBuffer) *[std.os.windows.PATH_MAX_WIDE + 1]u16 {
        return &self.file_name;
    }
};

const WindowsRenameResult = enum { replaced, failed, unsupported };

/// POSIX 语义改名(见 renameReplace)。`.unsupported` = 本系统/文件系统没有这个能力,调用方应退回
/// MoveFileExW;`.failed` 的原因留在 GetLastError(MoveFileExW 遇到同样情形也会失败,不再重试一遍)。
fn windowsPosixRenameReplace(from_w: [:0]const u16, rename_buf: *WindowsRenameBuffer, to_len: usize, extra_flags: u32) WindowsRenameResult {
    const win = std.os.windows;
    const DELETE: u32 = 0x0001_0000;
    const SYNCHRONIZE: u32 = 0x0010_0000;
    const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
    // 与 MoveFileExW 一致:改名的是链接本身而不是它指向的目标;BACKUP_SEMANTICS 才能打开目录。
    const handle = CreateFileW(from_w.ptr, DELETE | SYNCHRONIZE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, null);
    if (handle == win.INVALID_HANDLE_VALUE) return .failed;
    defer win.CloseHandle(handle);

    const FILE_RENAME_FLAG_REPLACE_IF_EXISTS: u32 = 0x1;
    const FILE_RENAME_FLAG_POSIX_SEMANTICS: u32 = 0x2;
    const FileRenameInfoEx: u32 = 22;
    rename_buf.flags = FILE_RENAME_FLAG_REPLACE_IF_EXISTS | FILE_RENAME_FLAG_POSIX_SEMANTICS | extra_flags;
    rename_buf.root_directory = null;
    rename_buf.file_name_length = @intCast(to_len * @sizeOf(u16));
    const size: u32 = @intCast(@offsetOf(WindowsRenameBuffer, "file_name") + (to_len + 1) * @sizeOf(u16));
    if (SetFileInformationByHandle(handle, FileRenameInfoEx, rename_buf, size) != 0) return .replaced;
    const ERROR_INVALID_FUNCTION: u32 = 1;
    const ERROR_NOT_SUPPORTED: u32 = 50;
    const ERROR_INVALID_PARAMETER: u32 = 87;
    const ERROR_CALL_NOT_IMPLEMENTED: u32 = 120;
    return switch (GetLastError()) {
        ERROR_INVALID_FUNCTION, ERROR_NOT_SUPPORTED, ERROR_INVALID_PARAMETER, ERROR_CALL_NOT_IMPLEMENTED => .unsupported,
        else => .failed,
    };
}

/// Whether the last Windows file operation failed transiently because another
/// handle is replacing/holding the path.  The CRT normally reports these as
/// EACCES/EAGAIN, while the underlying Win32 call may report sharing/access
/// denied (or a momentary not-found while a replace is delete-pending).
/// Callers choose whether a not-found result is retryable; absent paths must
/// remain fast, while an existing path may use a preflight presence check.
pub fn isWindowsTransientFileError(include_not_found: bool) bool {
    if (is_windows) {
        const win_code = GetLastError();
        const crt_code = std.c._errno().*;
        if (include_not_found and (win_code == 2 or win_code == 3 or crt_code == @intFromEnum(std.c.E.NOENT))) return true;
        if (win_code == 5 or win_code == 32 or win_code == 33) return true;
        return crt_code == @intFromEnum(std.c.E.ACCES) or
            crt_code == @intFromEnum(std.c.E.AGAIN) or
            crt_code == @intFromEnum(std.c.E.BUSY);
    } else {
        return false;
    }
}

/// Atomically install `from` at an absent `to` without ever replacing an
/// existing pathname. Content-addressed stores need this stronger primitive:
/// a verify-then-`renameReplace` sequence has a cross-process race in which a
/// newly published object can be overwritten after the verification.
///
/// POSIX has no portable rename-no-replace operation, so use the same-filesystem
/// `link(2)` primitive. The caller must unlink `from` after `.linked`; until it
/// does, readers see link_count=2 and security-sensitive CAS readers fail
/// closed. Windows `MoveFileExW` without REPLACE_EXISTING moves the source and
/// fails atomically when the destination already exists.
pub const InstallNoReplaceResult = enum {
    moved,
    linked,
    already_exists,
};

pub fn installNoReplace(
    from: [*:0]const u8,
    to: [*:0]const u8,
) error{InstallFailed}!InstallNoReplaceResult {
    if (is_windows) {
        var fbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        var tbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const from_w = toWide(std.mem.span(from), &fbuf) catch return error.InstallFailed;
        const to_w = toWide(std.mem.span(to), &tbuf) catch return error.InstallFailed;
        const MOVEFILE_WRITE_THROUGH: u32 = 0x8;
        if (MoveFileExW(from_w.ptr, to_w.ptr, MOVEFILE_WRITE_THROUGH) != 0)
            return .moved;
        const code = GetLastError();
        return switch (code) {
            80, // ERROR_FILE_EXISTS
            183, // ERROR_ALREADY_EXISTS
            => .already_exists,
            else => error.InstallFailed,
        };
    } else {
        if (posix_install.link(from, to) == 0) return .linked;
        const code = std.c._errno().*;
        if (code == @intFromEnum(std.c.E.EXIST)) return .already_exists;
        return error.InstallFailed;
    }
}

const posix_install = struct {
    extern "c" fn link(from: [*:0]const u8, to: [*:0]const u8) c_int;
};

pub const RenameNoReplaceError = error{ PathAlreadyExists, Unsupported, AccessDenied, RenameFailed };

pub const RenameDirError = error{
    PathAlreadyExists,
    RetryableSharingError,
    AccessDenied,
    Unsupported,
    RenameFailed,
};

pub fn renameDirNoReplace(from: [*:0]const u8, to: [*:0]const u8) RenameDirError!void {
    if (is_windows) {
        var fbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        var tbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const from_w = toWide(std.mem.span(from), &fbuf) catch return error.RenameFailed;
        const to_w = toWide(std.mem.span(to), &tbuf) catch return error.RenameFailed;
        const MOVEFILE_WRITE_THROUGH: u32 = 0x8;
        if (MoveFileExW(from_w.ptr, to_w.ptr, MOVEFILE_WRITE_THROUGH) != 0) return;
        return switch (GetLastError()) {
            80, 183 => error.PathAlreadyExists,
            ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION => error.RetryableSharingError,
            else => error.RenameFailed,
        };
    }
    return renameNoReplace(from, to) catch |err| switch (err) {
        error.PathAlreadyExists => error.PathAlreadyExists,
        error.AccessDenied => error.AccessDenied,
        error.Unsupported => error.Unsupported,
        error.RenameFailed => error.RenameFailed,
    };
}

pub fn renameNoReplace(from: [*:0]const u8, to: [*:0]const u8) RenameNoReplaceError!void {
    if (builtin.is_test and rename_no_replace_unsupported_for_test) return error.Unsupported;
    if (is_windows) {
        var fbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        var tbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const from_w = toWide(std.mem.span(from), &fbuf) catch return error.RenameFailed;
        const to_w = toWide(std.mem.span(to), &tbuf) catch return error.RenameFailed;
        const MOVEFILE_WRITE_THROUGH: u32 = 0x8;
        if (MoveFileExW(from_w.ptr, to_w.ptr, MOVEFILE_WRITE_THROUGH) != 0) return;
        return switch (GetLastError()) {
            80, 183 => error.PathAlreadyExists,
            5 => error.AccessDenied,
            else => error.RenameFailed,
        };
    }
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        return switch (linux.errno(linux.renameat2(linux.AT.FDCWD, from, linux.AT.FDCWD, to, .{ .NOREPLACE = true }))) {
            .SUCCESS => {},
            .EXIST, .NOTEMPTY => error.PathAlreadyExists,
            .INVAL, .NOSYS, .OPNOTSUPP => error.Unsupported,
            .ACCES, .PERM => error.AccessDenied,
            else => error.RenameFailed,
        };
    }
    if (builtin.os.tag.isDarwin()) {
        const RENAME_EXCL: c_uint = 0x4;
        if (darwin_rename.renamex_np(from, to, RENAME_EXCL) == 0) return;
        if (lastErrnoIs(.EXIST)) return error.PathAlreadyExists;
        if (lastErrnoIs(.OPNOTSUPP) or lastErrnoIs(.INVAL)) return error.Unsupported;
        if (lastErrnoIs(.ACCES) or lastErrnoIs(.PERM)) return error.AccessDenied;
        return error.RenameFailed;
    }
    return error.Unsupported;
}

pub var rename_no_replace_unsupported_for_test = false;

pub fn renameFresh(from: [*:0]const u8, to: [*:0]const u8) bool {
    renameNoReplace(from, to) catch |err| switch (err) {
        error.Unsupported => return renameReplace(from, to) == 0,
        else => return false,
    };
    return true;
}

pub fn renameNoOverwrite(from: [*:0]const u8, to: [*:0]const u8) bool {
    renameNoReplace(from, to) catch |err| switch (err) {
        error.Unsupported => return switch (pathKindNoFollow(to)) {
            .missing => renameReplace(from, to) == 0,
            .regular, .other => blk: {
                setErrno(.EXIST);
                break :blk false;
            },
            .unavailable => false,
        },
        else => return false,
    };
    return true;
}

const darwin_rename = struct {
    extern "c" fn renamex_np(from: [*:0]const u8, to: [*:0]const u8, flags: c_uint) c_int;
};

pub const CloneResult = union(enum) {
    cloned: Fd,
    already_exists,
    unsupported,
};

pub fn cloneFileNoReplace(src_fd: Fd, to: [*:0]const u8, mode: c_uint) CloneResult {
    if (builtin.os.tag.isDarwin()) {
        var src_stat: std.c.Stat = undefined;
        if (std.c.fstat(src_fd, &src_stat) != 0 or src_stat.flags != 0) return .unsupported;
        const at_fdcwd: c_int = -2;
        if (darwin_clone.fclonefileat(src_fd, at_fdcwd, to, 0) != 0) {
            return if (lastErrnoIs(.EXIST)) .already_exists else .unsupported;
        }
        const fd = open(to, .{ .ACCMODE = .RDWR, .NOFOLLOW = true }, 0);
        if (fd < 0) {
            unlinkPath(to) catch {};
            return .unsupported;
        }
        if (std.c.fchmod(fd, @intCast(mode)) != 0) {
            close(fd);
            unlinkPath(to) catch {};
            return .unsupported;
        }
        return .{ .cloned = fd };
    }
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const fd = open(to, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, mode);
        if (fd < 0) return if (lastErrnoIs(.EXIST)) .already_exists else .unsupported;
        const ficlone: u32 = 0x40049409;
        if (linux.errno(linux.ioctl(fd, ficlone, @intCast(src_fd))) == .SUCCESS) return .{ .cloned = fd };
        close(fd);
        unlinkPath(to) catch {};
        return .unsupported;
    }
    return .unsupported;
}

const darwin_clone = struct {
    extern "c" fn fclonefileat(src_fd: c_int, dst_dir_fd: c_int, dst: [*:0]const u8, flags: u32) c_int;
};

test "renameNoReplace moves a file or a directory to a free name and never onto an existing one" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const file_from = try std.fmt.allocPrintSentinel(allocator, "{s}/staged", .{root}, 0);
    defer allocator.free(file_from);
    const file_to = try std.fmt.allocPrintSentinel(allocator, "{s}/placed", .{root}, 0);
    defer allocator.free(file_to);
    const dir_from = try std.fmt.allocPrintSentinel(allocator, "{s}/staged-dir", .{root}, 0);
    defer allocator.free(dir_from);
    const dir_to = try std.fmt.allocPrintSentinel(allocator, "{s}/placed-dir", .{root}, 0);
    defer allocator.free(dir_to);

    try writeWholeFile(file_from, "new");
    try writeWholeFile(file_to, "kept");
    try std.testing.expectError(error.PathAlreadyExists, renameNoReplace(file_from.ptr, file_to.ptr));
    const kept = try tmp.dir.readFileAlloc(std.testing.io, "placed", allocator, .limited(64));
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("kept", kept);
    try std.testing.expect(exists(file_from.ptr));

    try std.testing.expectEqual(@as(c_int, 0), mkdir(dir_from.ptr, 0o700));
    try std.testing.expectEqual(@as(c_int, 0), mkdir(dir_to.ptr, 0o700));
    try std.testing.expectError(error.PathAlreadyExists, renameNoReplace(dir_from.ptr, dir_to.ptr));
    try std.testing.expect(exists(dir_from.ptr));

    try std.testing.expectEqual(@as(c_int, 0), rmdir(dir_to.ptr));
    try unlinkPath(file_to.ptr);
    try renameNoReplace(file_from.ptr, file_to.ptr);
    try renameNoReplace(dir_from.ptr, dir_to.ptr);
    try std.testing.expect(!exists(file_from.ptr));
    try std.testing.expect(exists(file_to.ptr));
    try std.testing.expect(exists(dir_to.ptr));
}

fn writeWholeFile(path: [:0]const u8, bytes: []const u8) !void {
    const fd = open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (fd < 0) return error.TestOpenFailed;
    defer close(fd);
    if (write(fd, bytes) != @as(isize, @intCast(bytes.len))) return error.TestWriteFailed;
}

test "openReadShared: a reader holding the file does not block renameReplace and keeps the old bytes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const target = try std.fmt.allocPrintSentinel(allocator, "{s}/config.json", .{root}, 0);
    defer allocator.free(target);
    const staged = try std.fmt.allocPrintSentinel(allocator, "{s}/config.json.tmp", .{root}, 0);
    defer allocator.free(staged);

    try writeWholeFile(target, "old-bytes");
    const reader = openReadShared(target.ptr);
    try std.testing.expect(reader >= 0);
    defer close(reader);

    // The writer replaces the file while the reader still holds it (the swarm
    // atomicWrite pattern); the open reader keeps the bytes it opened.
    try writeWholeFile(staged, "new-bytes");
    try std.testing.expectEqual(@as(c_int, 0), renameReplace(staged.ptr, target.ptr));
    var buf: [32]u8 = undefined;
    const n = read(reader, buf[0..]);
    try std.testing.expectEqualStrings("old-bytes", buf[0..@intCast(n)]);

    const fresh = openReadShared(target.ptr);
    try std.testing.expect(fresh >= 0);
    defer close(fresh);
    const m = read(fresh, buf[0..]);
    try std.testing.expectEqualStrings("new-bytes", buf[0..@intCast(m)]);

    // Missing paths fail with this call's errno, not a stale one.
    setErrno(.ACCES);
    const missing = try std.fmt.allocPrintSentinel(allocator, "{s}/absent.json", .{root}, 0);
    defer allocator.free(missing);
    try std.testing.expectEqual(@as(c_int, -1), openReadShared(missing.ptr));
    try std.testing.expect(lastErrnoIs(.NOENT));
}

test "openReadSharedNoFollow: a held reader does not block renameReplace, and a symbolic link is refused" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const target = try std.fmt.allocPrintSentinel(allocator, "{s}/current", .{root}, 0);
    defer allocator.free(target);
    const staged = try std.fmt.allocPrintSentinel(allocator, "{s}/current.tmp", .{root}, 0);
    defer allocator.free(staged);

    try writeWholeFile(target, "old-bytes");
    const reader = openReadSharedNoFollow(target.ptr);
    try std.testing.expect(reader >= 0);
    defer close(reader);
    try writeWholeFile(staged, "new-bytes");
    try std.testing.expectEqual(@as(c_int, 0), renameReplace(staged.ptr, target.ptr));
    var buf: [32]u8 = undefined;
    const n = read(reader, buf[0..]);
    try std.testing.expectEqualStrings("old-bytes", buf[0..@intCast(n)]);

    if (is_windows) return;
    const link = try std.fmt.allocPrintSentinel(allocator, "{s}/link", .{root}, 0);
    defer allocator.free(link);
    try tmp.dir.symLink(std.testing.io, target, "link", .{});
    try std.testing.expectEqual(@as(c_int, -1), openReadSharedNoFollow(link.ptr));
    try std.testing.expect(lastErrnoIs(.LOOP));
}

test "tryLockShared: shared holders admit each other and exclude an exclusive one, and unlock frees the lock before the file is closed" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const path = try std.fmt.allocPrintSentinel(a, "{s}/shared.lock", .{root}, 0);
    defer a.free(path);
    const writer = open(path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o600);
    try std.testing.expect(writer >= 0);
    defer close(writer);
    const first = openReadShared(path.ptr);
    try std.testing.expect(first >= 0);
    defer close(first);
    const second = openReadShared(path.ptr);
    try std.testing.expect(second >= 0);
    defer close(second);

    try tryLockShared(first);
    try tryLockShared(second);
    try std.testing.expectError(error.WouldBlock, tryLockExclusive(writer));
    unlock(first);
    try std.testing.expectError(error.WouldBlock, tryLockExclusive(writer));
    unlock(second);
    try tryLockExclusive(writer);
    try std.testing.expectError(error.WouldBlock, tryLockShared(first));
    unlock(writer);
    try tryLockShared(first);
}

test "tryLockExclusive: one open file holds the lock until it is closed" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/lease", .{root_buffer[0..root_len]}, 0);
    defer allocator.free(path);
    try writeWholeFile(path, "owner");

    const first = open(path.ptr, .{ .ACCMODE = .RDWR }, 0);
    try std.testing.expect(first >= 0);
    try tryLockExclusive(first);
    // A second open of the same file is a second holder, even in this process.
    const second = open(path.ptr, .{ .ACCMODE = .RDWR }, 0);
    try std.testing.expect(second >= 0);
    defer close(second);
    try std.testing.expectError(error.WouldBlock, tryLockExclusive(second));
    // The lock does not cover the content: the loser can still read the owner.
    var buf: [16]u8 = undefined;
    const n = read(second, buf[0..]);
    try std.testing.expectEqualStrings("owner", buf[0..@intCast(n)]);
    close(first);
    try tryLockExclusive(second);
}

test "fileInfo reports when a file was last written, on the wall clock" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const first = try std.fmt.allocPrintSentinel(allocator, "{s}/first", .{root_buffer[0..root_len]}, 0);
    defer allocator.free(first);
    const second = try std.fmt.allocPrintSentinel(allocator, "{s}/second", .{root_buffer[0..root_len]}, 0);
    defer allocator.free(second);
    try writeWholeFile(first, "a");
    try writeWholeFile(second, "b");
    const a = open(first.ptr, .{ .ACCMODE = .RDONLY }, 0);
    defer close(a);
    const b = open(second.ptr, .{ .ACCMODE = .RDONLY }, 0);
    defer close(b);
    const written_a = (try fileInfo(a)).modified_wall_ns;
    const written_b = (try fileInfo(b)).modified_wall_ns;
    // After 2020-09-13 (1.6e18 ns), and in the order the files were written.
    try std.testing.expect(written_a > 1_600_000_000 * std.time.ns_per_s);
    try std.testing.expect(written_b >= written_a);
}

test "statFd and statPath report the same write time for one file, to the nanosecond" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/stamped", .{root_buffer[0..root_len]}, 0);
    defer allocator.free(path);
    try writeWholeFile(path, "stamped contents");
    const fd = open(path.ptr, .{ .ACCMODE = .RDONLY }, 0);
    defer close(fd);
    const by_handle = try statFd(fd);
    const by_path = try statPath(path);
    try std.testing.expectEqual(by_path.mtime_ns, by_handle.mtime_ns);
    try std.testing.expectEqual(by_path.size, by_handle.size);
}

test "Windows: a plain open reader (no FILE_SHARE_DELETE) does block renameReplace" {
    // The control for the test above: this is the sharing conflict that made
    // swarm config readers starve while a writer replaced the file repeatedly.
    if (!is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const target = try std.fmt.allocPrintSentinel(allocator, "{s}/config.json", .{root}, 0);
    defer allocator.free(target);
    const staged = try std.fmt.allocPrintSentinel(allocator, "{s}/config.json.tmp", .{root}, 0);
    defer allocator.free(staged);

    try writeWholeFile(target, "old-bytes");
    const reader = open(target.ptr, .{ .ACCMODE = .RDONLY }, 0);
    try std.testing.expect(reader >= 0);
    try writeWholeFile(staged, "new-bytes");
    try std.testing.expect(renameReplace(staged.ptr, target.ptr) != 0);
    close(reader);
    try std.testing.expectEqual(@as(c_int, 0), renameReplace(staged.ptr, target.ptr));
}

test "Windows: replaceFile reports a target held without FILE_SHARE_DELETE as InUse" {
    if (!is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const target = try std.fmt.allocPrintSentinel(allocator, "{s}/metacodes.exe", .{root}, 0);
    defer allocator.free(target);
    const staged = try std.fmt.allocPrintSentinel(allocator, "{s}/metacodes.exe.new", .{root}, 0);
    defer allocator.free(staged);

    try writeWholeFile(target, "old-bytes");
    try writeWholeFile(staged, "new-bytes");
    const holder = open(target.ptr, .{ .ACCMODE = .RDONLY }, 0);
    try std.testing.expect(holder >= 0);
    try std.testing.expectError(error.InUse, replaceFile(staged.ptr, target.ptr));
    close(holder);
    try replaceFile(staged.ptr, target.ptr);
    const fresh = openReadShared(target.ptr);
    try std.testing.expect(fresh >= 0);
    defer close(fresh);
    var buf: [32]u8 = undefined;
    const n = read(fresh, buf[0..]);
    try std.testing.expectEqualStrings("new-bytes", buf[0..@intCast(n)]);
}

test "replaceFile: a sharing or lock violation is InUse and an access denial is AccessDenied" {
    try std.testing.expectEqual(error.InUse, windowsReplaceFailure(ERROR_SHARING_VIOLATION));
    try std.testing.expectEqual(error.InUse, windowsReplaceFailure(ERROR_LOCK_VIOLATION));
    try std.testing.expectEqual(error.AccessDenied, windowsReplaceFailure(ERROR_ACCESS_DENIED));
    try std.testing.expectEqual(error.ReplaceFailed, windowsReplaceFailure(2));
}

test "replaceFile replaces the target, and a directory it may not write is AccessDenied" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const root_z = try allocator.dupeZ(u8, root);
    defer allocator.free(root_z);
    const target = try std.fmt.allocPrintSentinel(allocator, "{s}/metacodes", .{root}, 0);
    defer allocator.free(target);
    const staged = try std.fmt.allocPrintSentinel(allocator, "{s}/metacodes.new", .{root}, 0);
    defer allocator.free(staged);

    try writeWholeFile(target, "old-bytes");
    try writeWholeFile(staged, "new-bytes");
    try std.testing.expectEqual(@as(c_int, 0), chmod(root_z.ptr, 0o500));
    defer _ = chmod(root_z.ptr, 0o700);
    try std.testing.expectError(error.AccessDenied, replaceFile(staged.ptr, target.ptr));
    try std.testing.expectEqual(@as(c_int, 0), chmod(root_z.ptr, 0o700));
    try replaceFile(staged.ptr, target.ptr);
    const fresh = openReadShared(target.ptr);
    try std.testing.expect(fresh >= 0);
    defer close(fresh);
    var buf: [32]u8 = undefined;
    const n = read(fresh, buf[0..]);
    try std.testing.expectEqualStrings("new-bytes", buf[0..@intCast(n)]);
}

test "installNoReplace preserves an existing destination and installs only when absent" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const source = try std.fmt.allocPrintSentinel(allocator, "{s}/source", .{root}, 0);
    defer allocator.free(source);
    const destination = try std.fmt.allocPrintSentinel(allocator, "{s}/destination", .{root}, 0);
    defer allocator.free(destination);

    for ([_]struct { path: [:0]const u8, bytes: []const u8 }{
        .{ .path = source, .bytes = "source-bytes" },
        .{ .path = destination, .bytes = "destination-bytes" },
    }) |fixture| {
        const fd = open(fixture.path.ptr, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .EXCL = true,
        }, 0o600);
        if (fd < 0) return error.TestFileOpenFailed;
        defer close(fd);
        if (write(fd, fixture.bytes) != fixture.bytes.len) return error.TestFileWriteFailed;
    }

    try std.testing.expectEqual(
        InstallNoReplaceResult.already_exists,
        try installNoReplace(source.ptr, destination.ptr),
    );
    var observed: ["destination-bytes".len]u8 = undefined;
    const existing_fd = open(destination.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (existing_fd < 0) return error.TestFileOpenFailed;
    const observed_count = read(existing_fd, &observed);
    close(existing_fd);
    try std.testing.expectEqual(@as(isize, observed.len), observed_count);
    try std.testing.expectEqualStrings("destination-bytes", &observed);
    try unlinkPath(destination.ptr);

    switch (try installNoReplace(source.ptr, destination.ptr)) {
        .linked => try unlinkPath(source.ptr),
        .moved => {},
        .already_exists => return error.UnexpectedDestination,
    }
    try std.testing.expect(!exists(source.ptr));
    try std.testing.expect(exists(destination.ptr));
    var installed: ["source-bytes".len]u8 = undefined;
    const installed_fd = open(destination.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (installed_fd < 0) return error.TestFileOpenFailed;
    const installed_count = read(installed_fd, &installed);
    close(installed_fd);
    try std.testing.expectEqual(@as(isize, installed.len), installed_count);
    try std.testing.expectEqualStrings("source-bytes", &installed);
}

/// 路径是否存在(文件**或目录**)。POSIX access(F_OK) / Windows GetFileAttributesW。
/// **勿用 open() 判存在**:Windows `_open` 打不开目录(返 -1),会把存在的目录误判成不存在。
pub fn exists(path: [*:0]const u8) bool {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return false;
        return windowsAttributes(wide) != null;
    }
    return std.c.access(path, std.c.F_OK) == 0;
}
extern "kernel32" fn GetFileAttributesW(lpFileName: [*:0]const u16) callconv(.winapi) u32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

pub const Presence = enum { present, absent, unknown };

pub fn presence(path: [*:0]const u8) Presence {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return .unknown;
        if (windowsAttributes(wide) != null) return .present;
        const code = GetLastError();
        return if (code == 2 or code == 3) .absent else .unknown;
    }
    if (std.c.access(path, std.c.F_OK) == 0) return .present;
    return if (lastErrnoIs(.NOENT) or lastErrnoIs(.NOTDIR)) .absent else .unknown;
}

pub const WriteAccess = enum { granted, denied, unknown };

pub const WriteUse = enum { add_entries, read_write_file };

pub fn writeAccess(path: [*:0]const u8, use: WriteUse) WriteAccess {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return .unknown;
        const wanted: u32 = switch (use) {
            .add_entries => FILE_ADD_FILE | FILE_ADD_SUBDIRECTORY,
            .read_write_file => GENERIC_READ_WRITE,
        };
        const flags: u32 = if (use == .add_entries) FILE_FLAG_BACKUP_SEMANTICS else 0;
        const handle = CreateFileW(wide.ptr, wanted, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, flags, null);
        if (handle != std.os.windows.INVALID_HANDLE_VALUE) {
            std.os.windows.CloseHandle(handle);
            return .granted;
        }
        return switch (GetLastError()) {
            5, 19 => .denied,
            else => .unknown,
        };
    }
    const wanted: c_uint = switch (use) {
        .add_entries => std.c.W_OK | std.c.X_OK,
        .read_write_file => std.c.R_OK | std.c.W_OK,
    };
    if (std.c.faccessat(std.c.AT.FDCWD, path, wanted, AT_EACCESS) == 0) return .granted;
    return if (lastErrnoIs(.ACCES) or lastErrnoIs(.PERM) or lastErrnoIs(.ROFS)) .denied else .unknown;
}
const AT_EACCESS: c_uint = if (builtin.os.tag == .linux) 0x200 else std.c.AT.EACCESS;
const FILE_ADD_FILE: u32 = 0x2;
const FILE_ADD_SUBDIRECTORY: u32 = 0x4;
const GENERIC_READ_WRITE: u32 = 0xC000_0000;

test "writeAccess tells a place that refuses writing from one that allows it and one it cannot judge, and leaves both alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.createDirPath(std.testing.io, "place");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "place/file", .data = "x" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrintZ(&dir_buf, "{s}/place", .{root});
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = try std.fmt.bufPrintZ(&file_buf, "{s}/place/file", .{root});
    var gone_buf: [std.fs.max_path_bytes]u8 = undefined;
    const gone = try std.fmt.bufPrintZ(&gone_buf, "{s}/place/gone", .{root});
    const before = try statNoFollow(file);
    try std.testing.expectEqual(WriteAccess.granted, writeAccess(dir, .add_entries));
    try std.testing.expectEqual(WriteAccess.granted, writeAccess(file, .read_write_file));
    try std.testing.expectEqual(WriteAccess.unknown, writeAccess(gone, .read_write_file));
    try std.testing.expectEqual(WriteAccess.unknown, writeAccess(gone, .add_entries));
    try std.testing.expectEqual(Presence.absent, presence(gone));
    try std.testing.expectEqual(before.modified_ns, (try statNoFollow(file)).modified_ns);
    if (is_windows or std.c.geteuid() == 0) return;
    try std.testing.expectEqual(@as(c_int, 0), chmod(file, 0o400));
    try std.testing.expectEqual(WriteAccess.denied, writeAccess(file, .read_write_file));
    try std.testing.expectEqual(@as(c_int, 0), chmod(dir, 0o500));
    defer _ = chmod(dir, 0o700);
    try std.testing.expectEqual(WriteAccess.denied, writeAccess(dir, .add_entries));
}

test "presence tells a path that is gone from one that cannot be looked up" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.createDirPath(std.testing.io, "guarded");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "guarded/file", .data = "x" });
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = try std.fmt.bufPrintZ(&file_buf, "{s}/guarded/file", .{root});
    var gone_buf: [std.fs.max_path_bytes]u8 = undefined;
    const gone = try std.fmt.bufPrintZ(&gone_buf, "{s}/guarded/gone", .{root});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrintZ(&dir_buf, "{s}/guarded", .{root});

    try std.testing.expectEqual(Presence.present, presence(file));
    try std.testing.expectEqual(Presence.present, presence(dir));
    try std.testing.expectEqual(Presence.absent, presence(gone));
    if (is_windows) return;
    if (std.c.geteuid() == 0) return;
    try std.testing.expectEqual(@as(c_int, 0), chmod(dir, 0));
    defer _ = chmod(dir, 0o700);
    try std.testing.expectEqual(Presence.unknown, presence(file));
    try std.testing.expectEqual(Presence.unknown, presence(gone));
}

/// 路径存在**且不是目录**(跟随 symlink)。PATH 查找用:POSIX 上可搜索目录的
/// `access(X_OK)` 也返 0,裸判会把一个叫 `zls` 的目录当成 server 二进制交给 spawn。
/// 跟随 symlink 是必须的——PATH 里的可执行文件常是软链(homebrew/npm/rustup 全这么装)。
pub fn isExistingNonDir(path: [*:0]const u8) bool {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return false;
        const attr = windowsAttributes(wide) orelse return false;
        return (attr & FILE_ATTRIBUTE_DIRECTORY) == 0;
    }
    const m = statMode(path, true) orelse return false;
    return (m & S_IFMT) != S_IFDIR;
}
const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;

/// 删除一个已解析的普通文件路径。控制面 lease 用它显式释放独占标记;失败必须由
/// 调用方处理,不能把"仍被占用"静默解释成成功。`NotFound` 单独报出(POSIX ENOENT / Win32
/// ERROR_FILE_NOT_FOUND、ERROR_PATH_NOT_FOUND):"已经不在"对幂等的清理是达成目的,对其它
/// 失败(EACCES、共享冲突)则不是——调用方不必事后再 `exists()` 猜一次。
pub fn unlinkPath(path: [*:0]const u8) error{ NotFound, UnlinkFailed }!void {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return error.UnlinkFailed;
        if (DeleteFileW(wide.ptr) == 0) {
            const code = GetLastError();
            return if (code == 2 or code == 3) error.NotFound else error.UnlinkFailed;
        }
        return;
    }
    if (std.c.unlink(path) != 0) {
        return if (lastErrnoIs(.NOENT)) error.NotFound else error.UnlinkFailed;
    }
}
extern "kernel32" fn DeleteFileW(lpFileName: [*:0]const u16) callconv(.winapi) c_int;

// ── 可移植 stat（文件类型探测）─────────────────────────────────────────────
// POSIX 文件类型位（S_IFMT 家族，macOS/Linux 值一致）。用字面量避开 `std.posix.S`
// （此 Zig 0.16 下 windows 时为 void，会硬编译错）。
const S_IFMT: u32 = 0o170000;
const S_IFSOCK: u32 = 0o140000;
const S_IFLNK: u32 = 0o120000;
const S_IFDIR: u32 = 0o040000;
const S_IFCHR: u32 = 0o020000;
const S_IFBLK: u32 = 0o060000;
const S_IFIFO: u32 = 0o010000;

pub fn isDirMode(mode: u32) bool {
    return (mode & S_IFMT) == S_IFDIR;
}

pub const SpecialFile = enum {
    character_device,
    block_device,
    fifo,
    socket,

    pub fn label(self: SpecialFile) []const u8 {
        return switch (self) {
            .character_device => "character device",
            .block_device => "block device",
            .fifo => "FIFO",
            .socket => "socket",
        };
    }
};

fn specialFileOfMode(mode: u32) ?SpecialFile {
    return switch (mode & S_IFMT) {
        S_IFCHR => .character_device,
        S_IFBLK => .block_device,
        S_IFIFO => .fifo,
        S_IFSOCK => .socket,
        else => null,
    };
}

const FILE_TYPE_CHAR: u32 = 0x0002;
const FILE_TYPE_PIPE: u32 = 0x0003;
extern "kernel32" fn GetFileType(hFile: std.os.windows.HANDLE) callconv(.winapi) u32;

pub fn specialFile(fd: Fd) ?SpecialFile {
    if (is_windows) {
        const raw = _get_osfhandle(fd);
        if (raw == -1) return null;
        return switch (GetFileType(@ptrFromInt(@as(usize, @bitCast(raw))))) {
            FILE_TYPE_CHAR => .character_device,
            FILE_TYPE_PIPE => .fifo,
            else => null,
        };
    }
    const info = fileInfo(fd) catch return null;
    return specialFileOfMode(info.mode);
}

pub fn specialFileAt(path_z: [*:0]const u8) ?SpecialFile {
    const mode = statMode(path_z, true) orelse return null;
    return specialFileOfMode(mode);
}

pub fn nonBlocking(flags: O) O {
    if (is_windows) return flags;
    var with = flags;
    with.NONBLOCK = true;
    return with;
}

pub const Opened = union(enum) { file: Fd, special: SpecialFile };

pub fn settleOpened(fd: Fd) Opened {
    if (specialFile(fd)) |kind| {
        close(fd);
        return .{ .special = kind };
    }
    if (!is_windows) {
        const current = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
        const nonblock: c_int = @bitCast(@as(u32, @bitCast(O{ .NONBLOCK = true })));
        if (current >= 0) _ = std.c.fcntl(fd, std.c.F.SETFL, current & ~nonblock);
    }
    return .{ .file = fd };
}

pub fn openForReading(path: []const u8) error{OpenFailed}!Opened {
    const fd = openZ(path, nonBlocking(.{ .ACCMODE = .RDONLY }), 0) catch |err| {
        const failed = lastErrno();
        defer if (errnoTag(failed)) |tag| setErrno(tag);
        var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (path.len >= pbuf.len) return err;
        @memcpy(pbuf[0..path.len], path);
        pbuf[path.len] = 0;
        if (specialFileAt(@ptrCast(&pbuf))) |kind| return .{ .special = kind };
        return err;
    };
    return settleOpened(fd);
}

test "openForReading names a device instead of opening it for reading, and opens a regular file" {
    const device = if (is_windows) "NUL" else "/dev/null";
    switch (try openForReading(device)) {
        .file => |fd| {
            close(fd);
            return error.TestExpectedSpecialFile;
        },
        .special => |kind| try std.testing.expectEqual(SpecialFile.character_device, kind),
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "plain.txt", .data = "body" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "plain.txt" });
    defer std.testing.allocator.free(path);
    const fd = switch (try openForReading(path)) {
        .file => |fd| fd,
        .special => return error.TestExpectedRegularFile,
    };
    defer close(fd);
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), try readZ(fd, &buf));
    if (!is_windows) {
        const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
        const nonblock: c_int = @bitCast(@as(u32, @bitCast(O{ .NONBLOCK = true })));
        try std.testing.expectEqual(@as(c_int, 0), flags & nonblock);
    }
}

test "openForReading returns at once for a FIFO that has no writer" {
    if (is_windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const path = try std.fs.path.joinZ(std.testing.allocator, &.{ root, "pipe" });
    defer std.testing.allocator.free(path);
    try std.testing.expectEqual(@as(c_int, 0), makeFifo(path.ptr, 0o600));
    try std.testing.expectEqual(Opened{ .special = .fifo }, try openForReading(path));
    try std.testing.expectEqual(@as(?SpecialFile, .fifo), specialFileAt(path.ptr));
}

test "openForReading names a socket that cannot be opened" {
    if (is_windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "s" });
    defer std.testing.allocator.free(path);
    var addr: std.c.sockaddr.un = .{ .family = std.c.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    if (path.len >= addr.path.len) return error.SkipZigTest;
    @memcpy(addr.path[0..path.len], path);
    const sock = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    try std.testing.expect(sock >= 0);
    defer close(sock);
    try std.testing.expectEqual(@as(c_int, 0), std.c.bind(sock, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)));
    try std.testing.expectEqual(Opened{ .special = .socket }, try openForReading(path));
}

/// Bounded lstat-style classification for pre-dispatch policy sensors. It
/// distinguishes a proven absence from lookup failure so a caller may allow
/// creation only for `.missing` while failing closed on ambiguous state.
pub const PathKind = enum {
    missing,
    regular,
    other,
    unavailable,
};

pub fn pathKindNoFollow(path_z: [*:0]const u8) PathKind {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path_z), &wbuf) catch return .unavailable;
        const attr = windowsAttributes(wide) orelse {
            const code = GetLastError();
            return if (code == 2 or code == 3) .missing else .unavailable;
        };
        // Symlinks/junctions (by reparse tag) and directories exist, but they
        // are not regular file targets and must never be confused with a safe
        // new-file creation. A cloud placeholder is a regular file.
        if ((attr & FILE_ATTRIBUTE_DIRECTORY) != 0 or windowsIsLink(wide)) return .other;
        return .regular;
    } else if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        const AT_FDCWD: i32 = -100;
        const rc = std.os.linux.statx(
            AT_FDCWD,
            path_z,
            0x100, // AT_SYMLINK_NOFOLLOW
            std.os.linux.STATX.BASIC_STATS,
            &stx,
        );
        const signed: isize = @bitCast(rc);
        if (signed < 0) {
            const code: c_int = @intCast(-signed);
            return if (code == @intFromEnum(std.c.E.NOENT) or
                code == @intFromEnum(std.c.E.NOTDIR)) .missing else .unavailable;
        }
        return if ((@as(u32, stx.mode) & S_IFMT) == S_IFREG) .regular else .other;
    } else {
        var st: std.c.Stat = undefined;
        if (std.c.fstatat(std.c.AT.FDCWD, path_z, &st, @as(u32, std.c.AT.SYMLINK_NOFOLLOW)) != 0) {
            const code = std.c._errno().*;
            return if (code == @intFromEnum(std.c.E.NOENT) or
                code == @intFromEnum(std.c.E.NOTDIR)) .missing else .unavailable;
        }
        return if ((@as(u32, @intCast(st.mode)) & S_IFMT) == S_IFREG) .regular else .other;
    }
}

pub fn readLink(path_z: [*:0]const u8, buffer: []u8) ?[]const u8 {
    if (is_windows) return null;
    const count = std.c.readlink(path_z, buffer.ptr, buffer.len);
    if (count < 0) return null;
    return buffer[0..@intCast(count)];
}

test "pathKindNoFollow distinguishes missing regular directory and symlink" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const regular = try std.fmt.allocPrintSentinel(allocator, "{s}/regular", .{root}, 0);
    defer allocator.free(regular);
    const missing = try std.fmt.allocPrintSentinel(allocator, "{s}/missing", .{root}, 0);
    defer allocator.free(missing);
    const root_z = try allocator.dupeZ(u8, root);
    defer allocator.free(root_z);
    const fd = open(regular.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    try std.testing.expect(fd >= 0);
    close(fd);
    try std.testing.expectEqual(PathKind.regular, pathKindNoFollow(regular.ptr));
    try std.testing.expectEqual(PathKind.missing, pathKindNoFollow(missing.ptr));
    try std.testing.expectEqual(PathKind.other, pathKindNoFollow(root_z.ptr));
    if (is_windows) {
        // Reparse-point coverage belongs to the native Windows gate.
    } else {
        const link = try std.fmt.allocPrintSentinel(allocator, "{s}/link", .{root}, 0);
        defer allocator.free(link);
        if (std.c.symlink(regular.ptr, link.ptr) != 0) return error.SymlinkFailed;
        defer unlinkPath(link.ptr) catch {};
        try std.testing.expectEqual(PathKind.other, pathKindNoFollow(link.ptr));
    }
}

/// 取 path 的 st_mode（含 S_IFMT 类型位），无法 stat 返 null。
/// follow=true 跟随 symlink（stat 语义），false 不跟随（lstat 语义）。
/// 跨平台:macOS/BSD `std.c.fstatat`（switch 自动处理 x86_64 的 $INODE64 桩）;Linux `statx`;
/// Windows 无 POSIX 文件类型（socket/symlink 语义不同）→ null。
/// **裁剪 std 背景**:此 Zig 0.16 的 `std.posix.Stat`/`std.c.Stat` 对 linux=void（改用 statx），
/// 故 `std.c.fstatat` 不能直用于 linux。分支同 read_state.zig statFd。
pub fn statMode(path_z: [*:0]const u8, follow: bool) ?u32 {
    if (is_windows) return null;
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        const AT_FDCWD: i32 = -100;
        const flags: u32 = if (follow) 0 else 0x100; // AT_SYMLINK_NOFOLLOW (linux)
        const rc = std.os.linux.statx(AT_FDCWD, path_z, flags, std.os.linux.STATX.BASIC_STATS, &stx);
        if (@as(isize, @bitCast(rc)) < 0) return null;
        return @intCast(stx.mode);
    }
    var st: std.c.Stat = undefined;
    const flags: u32 = if (follow) 0 else @as(u32, std.c.AT.SYMLINK_NOFOLLOW);
    if (std.c.fstatat(std.c.AT.FDCWD, path_z, &st, flags) != 0) return null;
    return @intCast(st.mode);
}

/// What one path names, observed **without following** a final symlink.
/// Built for change detection: two observations of the same path compare
/// equal only if nothing about the file's identity, size, or timestamps moved.
/// A field the platform cannot supply is zero on every observation, so it can
/// never make two observations differ (Windows: `changed_ns`, `device`, `inode`).
pub const PathStat = struct {
    pub const Kind = enum { regular, directory, symlink, other };

    kind: Kind,
    size: u64,
    /// Last data modification, nanoseconds since the Unix epoch.
    modified_ns: i128,
    /// POSIX status change (ctime): moves on every write and on metadata
    /// changes a tool may hide from `modified_ns` (restoring mtime with
    /// `touch -r`, `cp -p`). Zero on Windows.
    changed_ns: i128,
    device: u64,
    inode: u64,
    /// Creation time, nanoseconds since the Unix epoch. Windows only, where it
    /// stands in for the missing ctime; zero elsewhere.
    created_ns: i128 = 0,

    pub fn eql(a: PathStat, b: PathStat) bool {
        return a.kind == b.kind and a.size == b.size and a.modified_ns == b.modified_ns and
            a.changed_ns == b.changed_ns and a.device == b.device and a.inode == b.inode and
            a.created_ns == b.created_ns;
    }
};

pub const StatError = error{
    /// Nothing is at the path (or a directory along it is missing).
    NotFound,
    /// Something may be there but could not be observed: permission, a name
    /// the platform rejects, an unavailable syscall. Callers that must not
    /// mistake "could not look" for "absent" keep the two apart.
    Unavailable,
};

pub fn statNoFollowByHandle(path_z: [*:0]const u8) StatError!PathStat {
    if (!is_windows) return statNoFollow(path_z);
    var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
    const wide = toWide(std.mem.span(path_z), &wbuf) catch return error.Unavailable;
    const handle = CreateFileW(
        wide.ptr,
        FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        null,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | PIN_FLAG_OPEN_REPARSE_POINT,
        null,
    );
    if (handle == std.os.windows.INVALID_HANDLE_VALUE) {
        const code = GetLastError();
        return if (code == 2 or code == 3) error.NotFound else error.Unavailable;
    }
    defer std.os.windows.CloseHandle(handle);
    var info: BY_HANDLE_FILE_INFORMATION = undefined;
    if (GetFileInformationByHandle(handle, &info) == 0) return error.Unavailable;
    if ((info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) return statNoFollow(path_z);
    var basic: FileBasicInfo = undefined;
    const file_basic_info_class: u32 = 0;
    if (GetFileInformationByHandleEx(handle, file_basic_info_class, &basic, @sizeOf(FileBasicInfo)) == 0) return error.Unavailable;
    return .{
        .kind = if ((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) .directory else .regular,
        .size = (@as(u64, info.nFileSizeHigh) << 32) | info.nFileSizeLow,
        .modified_ns = (@as(i128, basic.last_write_time) - 116_444_736_000_000_000) * 100,
        .changed_ns = (@as(i128, basic.change_time) - 116_444_736_000_000_000) * 100,
        .device = info.dwVolumeSerialNumber,
        .inode = (@as(u64, info.nFileIndexHigh) << 32) | info.nFileIndexLow,
        .created_ns = (@as(i128, basic.creation_time) - 116_444_736_000_000_000) * 100,
    };
}

const FileBasicInfo = extern struct {
    creation_time: i64,
    last_access_time: i64,
    last_write_time: i64,
    change_time: i64,
    file_attributes: u32,
};

/// lstat-semantics observation of `path_z`. Windows reads the directory entry
/// itself (`FindFirstFileW`), which describes a link rather than its target.
pub fn statNoFollow(path_z: [*:0]const u8) StatError!PathStat {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path_z), &wbuf) catch return error.Unavailable;
        var data: WIN32_FIND_DATAW = undefined;
        const handle = FindFirstFileW(wide.ptr, &data);
        if (handle == std.os.windows.INVALID_HANDLE_VALUE) {
            const code = GetLastError();
            return if (code == 2 or code == 3 or code == ERROR_DIRECTORY) error.NotFound else error.Unavailable;
        }
        _ = FindClose(handle);
        const is_link = (data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 and
            (data.dwReserved0 == IO_REPARSE_TAG_SYMLINK or data.dwReserved0 == IO_REPARSE_TAG_MOUNT_POINT);
        const ticks = (@as(i128, data.ftLastWriteTime[1]) << 32) | data.ftLastWriteTime[0];
        const born = (@as(i128, data.ftCreationTime[1]) << 32) | data.ftCreationTime[0];
        return .{
            .kind = if (is_link)
                .symlink
            else if ((data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0)
                .directory
            else
                .regular,
            .size = (@as(u64, data.nFileSizeHigh) << 32) | data.nFileSizeLow,
            // FILETIME counts 100 ns ticks from 1601-01-01.
            .modified_ns = (ticks - 116_444_736_000_000_000) * 100,
            .changed_ns = 0,
            .device = 0,
            .inode = 0,
            .created_ns = (born - 116_444_736_000_000_000) * 100,
        };
    }
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        const AT_FDCWD: i32 = -100;
        const rc = std.os.linux.statx(AT_FDCWD, path_z, 0x100, std.os.linux.STATX.BASIC_STATS, &stx);
        const signed: isize = @bitCast(rc);
        if (signed < 0) {
            const code: c_int = @intCast(-signed);
            return if (code == @intFromEnum(std.c.E.NOENT) or code == @intFromEnum(std.c.E.NOTDIR))
                error.NotFound
            else
                error.Unavailable;
        }
        return .{
            .kind = posixKind(stx.mode),
            .size = stx.size,
            .modified_ns = @as(i128, stx.mtime.sec) * std.time.ns_per_s + stx.mtime.nsec,
            .changed_ns = @as(i128, stx.ctime.sec) * std.time.ns_per_s + stx.ctime.nsec,
            .device = (@as(u64, stx.dev_major) << 32) | @as(u64, stx.dev_minor),
            .inode = stx.ino,
        };
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstatat(std.c.AT.FDCWD, path_z, &st, @as(u32, std.c.AT.SYMLINK_NOFOLLOW)) != 0) {
        const code = std.c._errno().*;
        return if (code == @intFromEnum(std.c.E.NOENT) or code == @intFromEnum(std.c.E.NOTDIR))
            error.NotFound
        else
            error.Unavailable;
    }
    if (st.size < 0) return error.Unavailable;
    return .{
        .kind = posixKind(@intCast(st.mode)),
        .size = @intCast(st.size),
        .modified_ns = @as(i128, st.mtime().sec) * std.time.ns_per_s + st.mtime().nsec,
        .changed_ns = @as(i128, st.ctime().sec) * std.time.ns_per_s + st.ctime().nsec,
        .device = deviceNumber(st.dev),
        .inode = @intCast(st.ino),
    };
}

fn posixKind(mode: u32) PathStat.Kind {
    return switch (mode & S_IFMT) {
        S_IFREG => .regular,
        S_IFDIR => .directory,
        S_IFLNK => .symlink,
        else => .other,
    };
}

extern "kernel32" fn GetHandleInformation(handle: *anyopaque, flags: *u32) callconv(.winapi) c_int;
extern "c" fn _fileno(file: *std.c.FILE) c_int;

fn expectNotInheritable(fd: Fd) !void {
    const raw = _get_osfhandle(fd);
    try std.testing.expect(raw != -1);
    var flags: u32 = HANDLE_FLAG_INHERIT;
    try std.testing.expect(GetHandleInformation(@ptrFromInt(@as(usize, @bitCast(raw))), &flags) != 0);
    try std.testing.expectEqual(@as(u32, 0), flags & HANDLE_FLAG_INHERIT);
}

test "a file opened on Windows is not handed to programs started later, whichever way it is opened" {
    if (!is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const path = try std.fs.path.joinZ(a, &.{ root, "opened.txt" });
    defer a.free(path);
    for ([_]O{
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true },
        .{ .ACCMODE = .WRONLY, .APPEND = true },
        .{ .ACCMODE = .RDWR, .NOFOLLOW = true },
        .{ .ACCMODE = .RDONLY },
        .{ .ACCMODE = .RDONLY, .CLOEXEC = true },
    }, 0..) |flags, index| {
        errdefer std.debug.print("open {d}\n", .{index});
        const fd = try openZ(path, flags, 0o600);
        defer close(fd);
        try expectNotInheritable(fd);
    }
    for ([_][*:0]const u8{ "w", "r", "rb", "a+" }) |mode| {
        errdefer std.debug.print("fopen {s}\n", .{mode});
        const file = fopen(path.ptr, mode) orelse return error.OpenFailed;
        defer _ = std.c.fclose(file);
        try expectNotInheritable(_fileno(file));
    }
}

test "statNoFollow sees a rewrite and does not follow a symlink" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const file = try std.fmt.allocPrintSentinel(allocator, "{s}/f", .{root}, 0);
    defer allocator.free(file);
    const missing = try std.fmt.allocPrintSentinel(allocator, "{s}/missing", .{root}, 0);
    defer allocator.free(missing);

    try std.testing.expectError(error.NotFound, statNoFollow(missing.ptr));
    const fd = open(file.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    try std.testing.expect(fd >= 0);
    try std.testing.expect(writeAll(fd, "one"));
    close(fd);
    const first = try statNoFollow(file.ptr);
    try std.testing.expectEqual(PathStat.Kind.regular, first.kind);
    try std.testing.expectEqual(@as(u64, 3), first.size);
    try std.testing.expect(first.eql(try statNoFollow(file.ptr)));

    // A rewrite to a new length is visible on every platform. (A same-length
    // rewrite is visible only through timestamps, whose granularity is the
    // filesystem's — Linux stamps inodes from a coarse clock — so it is not
    // asserted back-to-back here.)
    const again = open(file.ptr, .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0);
    try std.testing.expect(again >= 0);
    try std.testing.expect(writeAll(again, "three"));
    close(again);
    const second = try statNoFollow(file.ptr);
    try std.testing.expectEqual(@as(u64, 5), second.size);
    try std.testing.expect(!first.eql(second));

    if (!is_windows) {
        const link = try std.fmt.allocPrintSentinel(allocator, "{s}/link", .{root}, 0);
        defer allocator.free(link);
        if (std.c.symlink(file.ptr, link.ptr) != 0) return error.SymlinkFailed;
        try std.testing.expectEqual(PathStat.Kind.symlink, (try statNoFollow(link.ptr)).kind);
    }
}

test "nothing is found below a regular file, whichever stat looks" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "file", .data = "one" });
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    for ([_][]const u8{ "file/below", "file/below/deeper" }) |below| {
        const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ root, below }, 0);
        defer allocator.free(path);
        errdefer std.debug.print("path below a file: {s}\n", .{below});
        try std.testing.expectError(error.NotFound, statNoFollow(path.ptr));
        try std.testing.expectError(error.NotFound, statNoFollowByHandle(path.ptr));
    }
}

/// path 是否 symlink（**不跟随**，lstat 语义；防 symlink 逃逸）。
/// Windows:symlink 或 junction(按 reparse tag,见 windowsIsLink;不跟随,等价 lstat 语义)。
pub fn isSymlink(path_z: [*:0]const u8) bool {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path_z), &wbuf) catch return false;
        return windowsIsLink(wide);
    }
    const m = statMode(path_z, false) orelse return false;
    return (m & S_IFMT) == S_IFLNK;
}

/// path 是否 unix domain socket（跟随 symlink）。Windows→false。
pub fn isSocket(path_z: [*:0]const u8) bool {
    const m = statMode(path_z, true) orelse return false;
    return (m & S_IFMT) == S_IFSOCK;
}

/// 关闭【文件】fd。禁用于 socket/pipe（见文件头边界说明）。
pub fn close(fd: c_int) void {
    if (is_windows) {
        _ = _close(fd);
    } else {
        _ = std.c.close(fd);
    }
}

pub const Whence = enum(c_int) { set = 0, cur = 1, end = 2 };

/// 定位，返回新偏移（<0=错误）。
pub fn lseek(fd: c_int, offset: i64, whence: Whence) i64 {
    if (is_windows) {
        // **_lseeki64 非 _lseek**:Win64 LLP64 下 `long` 是 32 位,_lseek 的 offset/返回值截到
        // ±2GB → 大后台 job 输出(>2GB)seek 到末尾时 @intCast(i64→i32) panic + total 静默截断。
        // _lseeki64 offset/返回是 __int64,无此限。
        return _lseeki64(fd, offset, @intFromEnum(whence));
    }
    return std.c.lseek(fd, @intCast(offset), @intFromEnum(whence));
}

// ============================================================================
// Tests（POSIX 可跑真实文件往返；Windows 走 CI 交叉编译验证编译）
// ============================================================================

test "open/write/lseek/read/close 文件往返" {
    // Windows CI（windows-latest）真跑：验证 MSVCRT _open+_O_BINARY / _read/_write/_lseek/_close。
    // 关键：含 '\n' 的 msg 若 _O_BINARY 缺失会被 CRLF 翻译撑长 → 长度断言红，正是运行时验证价值。
    const paths = @import("paths.zig");
    var pbuf: [512]u8 = undefined;
    const tmp = try std.fmt.bufPrintZ(&pbuf, "{s}/metacodes_pfs_test.txt", .{paths.tempDir()});
    defer _ = std.c.unlink(tmp.ptr);

    const fd = open(tmp.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o644);
    try std.testing.expect(fd >= 0);

    const msg = "hello\nplatform\nfs";
    try std.testing.expectEqual(@as(isize, msg.len), write(fd, msg));

    try std.testing.expectEqual(@as(i64, 0), lseek(fd, 0, .set));

    var buf: [64]u8 = undefined;
    const n = read(fd, buf[0..]);
    try std.testing.expectEqual(@as(isize, msg.len), n); // _O_BINARY：无 CRLF 膨胀，长度精确
    try std.testing.expectEqualStrings(msg, buf[0..@intCast(n)]);

    try setSize(fd, 5);
    try std.testing.expectEqual(@as(i64, 0), lseek(fd, 0, .set));
    const shortened = read(fd, buf[0..]);
    try std.testing.expectEqual(@as(isize, 5), shortened);
    try std.testing.expectEqualStrings("hello", buf[0..@intCast(shortened)]);
    close(fd);
}

test "windowsOflag 映射（编译期常量，两平台可跑）" {
    // 直接测翻译函数（不依赖 is_windows，纯算术）。
    const o = windowsOflag(.{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true });
    try std.testing.expect(o & _O_BINARY != 0); // 必带 binary
    try std.testing.expect(o & _O_WRONLY != 0);
    try std.testing.expect(o & _O_CREAT != 0);
    try std.testing.expect(o & _O_TRUNC != 0);
    try std.testing.expect(o & _O_APPEND == 0);
}

// ── #121 / #140 回归:UTF-8 路径与 symlink/junction 解析(Windows 原生 CI 真跑)──────────

const test_support = @import("test_support.zig");
const countEntriesNamed = test_support.countEntriesNamed;

test "UTF-8 paths reach the exact directory entry through mkdir/open (verified through std.Io and directory enumeration)" {
    // #121:Windows 窄字符 `_open`/`_mkdir` 用 ANSI 代码页解码 UTF-8 字节,`测试.txt` 会落成乱码名。
    // 用 std.Io(Windows 走 NT 宽字符 API,不经 CRT 窄路径)独立读回,再枚举目录断言"恰好一个条目且
    // 名字精确"——pfs 自己写自己读的往返证明不了任何事(两头都走错同一条路也能通过)。
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const root_z = try a.dupeZ(u8, root);
    defer a.free(root_z);
    const dir = try std.fmt.allocPrintSentinel(a, "{s}/测试目录", .{root}, 0);
    defer a.free(dir);
    const file = try std.fmt.allocPrintSentinel(a, "{s}/测试目录/测试.txt", .{root}, 0);
    defer a.free(file);

    try std.testing.expectEqual(@as(c_int, 0), mkdir(dir.ptr, 0o700));
    // 再建一次:同一个对象已存在 → EEXIST(宽字符 mkdir 看到的正是它自己建的那个目录)。
    try std.testing.expectEqual(@as(c_int, -1), mkdir(dir.ptr, 0o700));
    try std.testing.expect(lastErrnoIs(.EXIST));

    const fd = open(file.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    try std.testing.expect(fd >= 0);
    try std.testing.expectEqual(@as(isize, "exact\n".len), write(fd, "exact\n"));
    close(fd);

    // 独立通道 1:std.Io 按精确名读回内容。
    const bytes = try tmp.dir.readFileAlloc(io, "测试目录/测试.txt", a, .limited(64));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("exact\n", bytes);
    // 独立通道 2:两层目录各只有一个精确名的条目,没有乱码兄弟。
    try std.testing.expectEqual(@as(usize, 1), try countEntriesNamed(root_z.ptr, "测试目录"));
    try std.testing.expectEqual(@as(usize, 1), try countEntriesNamed(dir.ptr, "测试.txt"));
    // exists(宽字符)与 open 看到的是同一个对象:EXCL 再建必 EEXIST。
    try std.testing.expect(exists(file.ptr));
    try std.testing.expectEqual(@as(c_int, -1), open(file.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600));
    try std.testing.expect(lastErrnoIs(.EXIST));
    try unlinkPath(file.ptr);
    try std.testing.expect(!exists(file.ptr));
    // 已经不在:幂等清理靠这个变体区分"达成目的"与"删不掉"。
    try std.testing.expectError(error.NotFound, unlinkPath(file.ptr));
    // 目录本身也按精确名删除(宽字符 rmdir)。
    try std.testing.expectEqual(@as(c_int, 0), rmdir(dir.ptr));
    try std.testing.expect(!exists(dir.ptr));
}

test "chdir/getCwd/fopen/chmod take UTF-8 paths and report the cwd as UTF-8 (verified through std.Io)" {
    // #121 输入侧:窄字符 `_getcwd`/`getenv` 给出 ANSI 代码页字节,与本模块的宽字符入口互不相认。
    // 进 CJK 目录再读回 cwd,拿到的必须是 UTF-8 的精确名字;fopen/chmod 同样按精确名落到磁盘。
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "目录");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const dir = try std.fmt.allocPrintSentinel(a, "{s}/目录", .{root}, 0);
    defer a.free(dir);
    var expected_buf: [std.fs.max_path_bytes]u8 = undefined;
    const expected = expected_buf[0..try tmp.dir.realPathFile(io, "目录", &expected_buf)];

    var saved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const saved = getCwd(&saved_buf) orelse return error.TestUnexpectedResult;
    const saved_z = try a.dupeZ(u8, saved);
    defer a.free(saved_z);
    try std.testing.expectEqual(@as(c_int, 0), chdir(dir.ptr));
    defer _ = chdir(saved_z.ptr); // 其它用例依赖构建根 cwd(zig-out/bin/...)
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = getCwd(&cwd_buf) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(expected, cwd);

    // fopen:相对当前 cwd 的 CJK 文件名,std.Io 按精确名读回。
    const stream = fopen("文件.txt", "wb") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 5), std.c.fwrite("hello", 1, 5, stream));
    try std.testing.expectEqual(@as(c_int, 0), std.c.fclose(stream));
    const bytes = try tmp.dir.readFileAlloc(io, "目录/文件.txt", a, .limited(16));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("hello", bytes);
    // chmod:能找到精确名(窄字符 `_chmod` 对 UTF-8 字节报 ENOENT)。
    const file = try std.fmt.allocPrintSentinel(a, "{s}/文件.txt", .{expected}, 0);
    defer a.free(file);
    try std.testing.expectEqual(@as(c_int, 0), chmod(file.ptr, 0o600));
    try std.testing.expectEqual(@as(c_int, 0), chmod(file.ptr, 0o644)); // 恢复可写,cleanup 才能删
}

test "errno helpers: unnamed or negative values are reported as null, never converted unsafely" {
    setErrno(.NOENT);
    try std.testing.expect(lastErrnoIs(.NOENT));
    try std.testing.expectEqual(std.c.E.NOENT, errnoTag(lastErrno()).?);
    try std.testing.expectEqualStrings("NOENT", errnoName(lastErrno()));
    // 注入 CRT 可能给出但 `std.c.E` 没命名的值,以及负数:老写法 `@enumFromInt` 在 Debug/ReleaseSafe
    // 下会 panic(#121)。
    std.c._errno().* = -1;
    try std.testing.expect(errnoTag(lastErrno()) == null);
    try std.testing.expect(!lastErrnoIs(.NOENT));
    std.c._errno().* = 60_000;
    try std.testing.expect(errnoTag(lastErrno()) == null);
    try std.testing.expectEqualStrings("unnamed", errnoName(60_000));
    setErrno(.SUCCESS);
}

test "openZ rejects an over-long path before the CRT and still reports ENAMETOOLONG" {
    const long = [_]u8{'a'} ** (std.fs.max_path_bytes + 8);
    setErrno(.SUCCESS);
    try std.testing.expectError(error.OpenFailed, openZ(&long, .{ .ACCMODE = .RDONLY }, 0));
    try std.testing.expect(lastErrnoIs(.NAMETOOLONG));
}

test "open with NOFOLLOW refuses a symlink and reports ELOOP, not a stale errno" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "t" });
    try @import("test_support.zig").symlinkOrSkip(tmp.dir, io, "target.txt", "link.txt", .{});
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const link = try std.fmt.allocPrintSentinel(a, "{s}/link.txt", .{root}, 0);
    defer a.free(link);
    setErrno(.SUCCESS); // 清掉残留:断言拿到的必须是本次 open 写的 ELOOP
    try std.testing.expectEqual(@as(c_int, -1), open(link.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0));
    try std.testing.expect(lastErrnoIs(.LOOP));
    // 不带 NOFOLLOW 照常跟随。
    const fd = open(link.ptr, .{ .ACCMODE = .RDONLY }, 0);
    try std.testing.expect(fd >= 0);
    close(fd);
}

test "openWithoutLinks opens a plain path and refuses a link in any component" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/target.txt", .data = "keep" });
    try @import("test_support.zig").symlinkOrSkip(tmp.dir, io, "real", "dir_link", .{ .is_directory = true });
    try @import("test_support.zig").symlinkOrSkip(tmp.dir, io, "target.txt", "real/file_link.txt", .{});
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const sep = std.fs.path.sep_str;
    const created = try std.mem.concat(a, u8, &.{ root, sep, "real", sep, "new.txt" });
    defer a.free(created);
    const through_dir = try std.mem.concat(a, u8, &.{ root, sep, "dir_link", sep, "target.txt" });
    defer a.free(through_dir);
    const through_file = try std.mem.concat(a, u8, &.{ root, sep, "real", sep, "file_link.txt" });
    defer a.free(through_file);

    const fd = try openWithoutLinks(created, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try std.testing.expect(writeAll(fd, "new"));
    close(fd);
    try std.testing.expectError(error.PathChanged, openWithoutLinks(through_dir, .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0));
    try std.testing.expectError(error.PathChanged, openWithoutLinks(through_file, .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0));
    var keep_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("keep", try tmp.dir.readFile(io, "real/target.txt", &keep_buf));
}

test "sameWindowsPath reads a trailing dot or space the way Win32 opens the name" {
    try std.testing.expect(sameWindowsPath("C:\\some\\dir\\new.txt", "C:\\some\\dir\\new.txt."));
    try std.testing.expect(sameWindowsPath("C:\\some\\dir\\new.txt", "c:/some/dir/NEW.TXT . "));
    try std.testing.expect(sameWindowsPath("\\\\srv\\share\\a.txt", "\\\\srv\\share\\a.txt"));
    try std.testing.expect(!sameWindowsPath("C:\\some\\dirnew.txt", "C:\\some\\dir\\new.txt"));
    try std.testing.expect(!sameWindowsPath("C:\\other\\new.txt", "C:\\some\\new.txt"));
}

const FakeVolumeNames = struct {
    fn fetch(_: FakeVolumeNames, form: VolumeNameForm, out: []u8) ?[]const u8 {
        const reported: []const u8 = switch (form) {
            .dos => "\\\\?\\C:\\work\\a.txt",
            .guid => "\\\\?\\Volume{0a1b2c3d}\\work\\a.txt",
            .nt => "\\Device\\HarddiskVolume3\\work\\a.txt",
        };
        if (out.len < reported.len) return null;
        @memcpy(out[0..reported.len], reported);
        return out[0..reported.len];
    }
};

test "a final path falls back from the drive name to the volume GUID and then the device name" {
    defer volume_name_failures_for_test = .initEmpty();
    var out: [256]u8 = undefined;
    volume_name_failures_for_test = .initEmpty();
    try std.testing.expectEqualStrings("C:\\work\\a.txt", firstVolumeSpelling(FakeVolumeNames{}, &out).?);
    volume_name_failures_for_test = .initMany(&.{.dos});
    const guid = firstVolumeSpelling(FakeVolumeNames{}, &out).?;
    try std.testing.expectEqualStrings("\\\\?\\Volume{0a1b2c3d}\\work\\a.txt", guid);
    try std.testing.expectEqual(VolumeNameForm.guid, volumeNameForm(guid));
    volume_name_failures_for_test = .initMany(&.{ .dos, .guid });
    const device = firstVolumeSpelling(FakeVolumeNames{}, &out).?;
    try std.testing.expectEqualStrings("\\\\?\\GLOBALROOT\\Device\\HarddiskVolume3\\work\\a.txt", device);
    try std.testing.expectEqual(VolumeNameForm.nt, volumeNameForm(device));
    volume_name_failures_for_test = .initMany(&.{ .dos, .guid, .nt });
    try std.testing.expect(firstVolumeSpelling(FakeVolumeNames{}, &out) == null);
}

test "a reported final path keeps its own spelling for each volume name form" {
    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings("\\\\srv\\share\\a.txt", spellVolumeName(.dos, "\\\\?\\UNC\\srv\\share\\a.txt", &out).?);
    try std.testing.expectEqualStrings("C:\\", spellVolumeName(.dos, "\\\\?\\C:\\", &out).?);
    try std.testing.expect(spellVolumeName(.guid, "\\Device\\X\\a", &out) == null);
    try std.testing.expect(spellVolumeName(.nt, "C:\\a", &out) == null);
    try std.testing.expectEqual(VolumeNameForm.dos, volumeNameForm("C:\\work"));
    var in_place: [64]u8 = undefined;
    const reported = "\\Device\\HarddiskVolume3\\a";
    @memcpy(in_place[0..reported.len], reported);
    try std.testing.expectEqualStrings("\\\\?\\GLOBALROOT\\Device\\HarddiskVolume3\\a", spellVolumeName(.nt, in_place[0..reported.len], &in_place).?);
}

test "plainWin32Path gives a verbatim drive or UNC path its plain spelling on every platform" {
    const a = std.testing.allocator;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "\\\\?\\C:\\Users\\me\\state", "C:\\Users\\me\\state" },
        .{ "\\\\?\\c:\\", "c:\\" },
        .{ "\\\\?\\D:\\work\\", "D:\\work\\" },
        .{ "\\\\?\\C:\\用户\\状态", "C:\\用户\\状态" },
        .{ "\\\\?\\UNC\\srv\\share\\dir", "\\\\srv\\share\\dir" },
        .{ "\\\\?\\unc\\srv\\share", "\\\\srv\\share" },
        .{ "C:\\Users\\me", "C:\\Users\\me" },
        .{ "\\\\srv\\share\\x", "\\\\srv\\share\\x" },
        .{ "\\\\.\\C:\\x", "\\\\.\\C:\\x" },
        .{ "//?/C:/x", "//?/C:/x" },
        .{ "/home/me/state", "/home/me/state" },
        .{ "relative\\dir", "relative\\dir" },
        .{ "", "" },
    };
    for (cases) |case| {
        const plain = try plainWin32Path(a, case[0]);
        defer a.free(plain);
        try std.testing.expectEqualStrings(case[1], plain);
    }
}

test "plainWin32Path refuses a verbatim path whose plain spelling would name another path or none" {
    const refused = [_][]const u8{
        "\\\\?\\Volume{0b3d8a4e-0000-0000-0000-100000000000}\\state",
        "\\\\?\\GLOBALROOT\\Device\\HarddiskVolume1\\state",
        "\\\\?\\pipe\\name",
        "\\\\?\\C:",
        "\\\\?\\C:state",
        "\\\\?\\",
        "\\\\?\\UNC\\srv",
        "\\\\?\\UNC\\srv\\",
        "\\\\?\\UNC\\\\share",
        "\\\\?\\UNC\\?\\share",
        "\\\\?\\C:\\a\\..\\b",
        "\\\\?\\C:\\a\\.\\b",
        "\\\\?\\C:\\name.",
        "\\\\?\\C:\\name \\b",
        "\\\\?\\C:\\a\\\\b",
        "\\\\?\\C:\\\\a",
        "\\\\?\\C:\\a/b",
    };
    for (refused) |path| {
        try std.testing.expectEqual(Win32VerbatimForm.unsupported, win32VerbatimForm(path));
        try std.testing.expectError(error.UnsupportedVerbatimPath, plainWin32Path(std.testing.allocator, path));
    }
}

test "stripWin32Verbatim rewrites a UTF-8 verbatim path in place and refuses an unsupported one" {
    var drive = "\\\\?\\C:\\x\\y".*;
    try std.testing.expectEqualStrings("C:\\x\\y", try stripWin32Verbatim(&drive));
    var unc = "\\\\?\\UNC\\srv\\share\\x".*;
    try std.testing.expectEqualStrings("\\\\srv\\share\\x", try stripWin32Verbatim(&unc));
    var plain = "C:\\x".*;
    try std.testing.expectEqualStrings("C:\\x", try stripWin32Verbatim(&plain));
    var volume = "\\\\?\\Volume{1}\\x".*;
    try std.testing.expectError(error.UnsupportedVerbatimPath, stripWin32Verbatim(&volume));
    try std.testing.expectEqualStrings("\\\\?\\Volume{1}\\x", &volume);
}

test "plainWin32Path refuses a component Windows reads as a DOS device in any spelling" {
    const refused = [_][]const u8{
        "\\\\?\\C:\\NUL",
        "\\\\?\\C:\\nul.txt",
        "\\\\?\\C:\\state\\Con",
        "\\\\?\\C:\\prn.log\\x",
        "\\\\?\\C:\\aux.tar.gz",
        "\\\\?\\C:\\NUL .txt",
        "\\\\?\\C:\\CONIN$",
        "\\\\?\\C:\\conout$.x",
        "\\\\?\\C:\\nul:stream",
        "\\\\?\\C:\\COM1",
        "\\\\?\\C:\\com9.txt",
        "\\\\?\\C:\\COM0",
        "\\\\?\\C:\\Lpt5",
        "\\\\?\\C:\\LPT0.dat",
        "\\\\?\\C:\\COM\u{B9}",
        "\\\\?\\C:\\lpt\u{B2}.txt",
        "\\\\?\\C:\\COM\u{B3}",
        "\\\\?\\UNC\\NUL\\share",
        "\\\\?\\UNC\\srv\\aux",
    };
    for (refused) |path| {
        try std.testing.expectEqual(Win32VerbatimForm.unsupported, win32VerbatimForm(path));
        try std.testing.expectError(error.UnsupportedVerbatimPath, plainWin32Path(std.testing.allocator, path));
    }
    const kept = [_][]const u8{ "\\\\?\\C:\\NULL", "\\\\?\\C:\\console", "\\\\?\\C:\\COM10", "\\\\?\\C:\\LPT", "\\\\?\\C:\\xnul.txt", "\\\\?\\C:\\COM\u{B4}", "\\\\?\\C:\\.nul" };
    for (kept) |path| try std.testing.expectEqual(Win32VerbatimForm.drive, win32VerbatimForm(path));
}

test "plainWin32Path refuses a verbatim path whose plain spelling exceeds MAX_PATH" {
    const a = std.testing.allocator;
    const fits = try std.mem.concat(a, u8, &.{ "\\\\?\\C:\\", "a" ** (win32_max_plain_path_units - 3) });
    defer a.free(fits);
    const plain = try plainWin32Path(a, fits);
    defer a.free(plain);
    try std.testing.expectEqual(win32_max_plain_path_units, plain.len);
    const long = try std.mem.concat(a, u8, &.{ "\\\\?\\C:\\", "a" ** (win32_max_plain_path_units - 2) });
    defer a.free(long);
    try std.testing.expectError(error.UnsupportedVerbatimPath, plainWin32Path(a, long));
    const long_unc = try std.mem.concat(a, u8, &.{ "\\\\?\\UNC\\srv\\share\\", "b" ** (win32_max_plain_path_units - 11) });
    defer a.free(long_unc);
    try std.testing.expectError(error.UnsupportedVerbatimPath, plainWin32Path(a, long_unc));
    const wide = try std.mem.concat(a, u8, &.{ "\\\\?\\C:\\", "用" ** 200 });
    defer a.free(wide);
    const wide_plain = try plainWin32Path(a, wide);
    defer a.free(wide_plain);
    try std.testing.expectEqual(@as(usize, 3 + 200 * 3), wide_plain.len);
}

test "finalPath's prefix strip keeps its old behavior for every verbatim form" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "\\\\?\\C:\\x\\y", "C:\\x\\y" },
        .{ "\\\\?\\UNC\\srv\\share\\x", "\\\\srv\\share\\x" },
        .{ "\\\\?\\Volume{0b3d8a4e-0000-0000-0000-100000000000}\\state", "Volume{0b3d8a4e-0000-0000-0000-100000000000}\\state" },
        .{ "\\\\?\\C:\\NUL", "C:\\NUL" },
        .{ "C:\\x", "C:\\x" },
    };
    for (cases) |case| {
        var wide: [128]u16 = undefined;
        const len = try std.unicode.utf8ToUtf16Le(&wide, case[0]);
        var expected: [128]u16 = undefined;
        const expected_len = try std.unicode.utf8ToUtf16Le(&expected, case[1]);
        try std.testing.expectEqualSlices(u16, expected[0..expected_len], stripWin32ExtendedPrefix(wide[0..len]));
    }
}

test "finalPath follows a symlink to the physical path" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "prefix/bin");
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.writeFile(io, .{ .sub_path = "prefix/bin/target.txt", .data = "t" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    // 期望值来自 std(Windows 走 NT API + GetFinalPathNameByHandle),不是被测函数自己。
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buf[0..try tmp.dir.realPathFile(io, "prefix/bin/target.txt", &real_buf)];
    try test_support.symlinkOrSkip(tmp.dir, io, real, "elsewhere/target.txt", .{});
    const link = try std.fmt.allocPrintSentinel(a, "{s}/elsewhere/target.txt", .{root}, 0);
    defer a.free(link);
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = finalPath(link.ptr, &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(real, std.mem.span(resolved));
    // 不存在的路径 → null(与 POSIX realpath 一致),调用方自己决定退路。
    const ghost = try std.fmt.allocPrintSentinel(a, "{s}/elsewhere/missing.txt", .{root}, 0);
    defer a.free(ghost);
    try std.testing.expect(finalPath(ghost.ptr, &out) == null);
}

test "Windows: finalPath follows an NTFS junction (no privilege needed); realpath stays lexical but wide" {
    if (!is_windows) return error.SkipZigTest; // junction 是 Windows 独有的目录重解析点
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "prefix/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "prefix/bin/target.txt", .data = "t" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buf[0..try tmp.dir.realPathFile(io, "prefix/bin/target.txt", &real_buf)];
    const junction = try std.fmt.allocPrint(a, "{s}\\elsewhere_j", .{root});
    defer a.free(junction);
    const target = try std.fmt.allocPrint(a, "{s}\\prefix", .{root});
    defer a.free(target);
    try test_support.junction(a, junction, target);
    const through = try std.fmt.allocPrintSentinel(a, "{s}\\elsewhere_j\\bin\\target.txt", .{root}, 0);
    defer a.free(through);
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = finalPath(through.ptr, &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(real, std.mem.span(resolved));

    // realpath 是词法的:折叠 `..`,**不**解 junction(调用方拿它做前缀比较,物理化会对不上),
    // 不存在的叶子照样成功;宽字符版对 CJK 分量按 UTF-8 原样返回。
    const lexical_in = try std.fmt.allocPrintSentinel(a, "{s}\\elsewhere_j\\bin\\..\\bin\\缺失.txt", .{root}, 0);
    defer a.free(lexical_in);
    const lexical = std.mem.span(realpath(lexical_in.ptr, &out) orelse return error.TestUnexpectedResult);
    try std.testing.expect(std.mem.indexOf(u8, lexical, "..") == null);
    try std.testing.expect(std.mem.indexOf(u8, lexical, "elsewhere_j") != null);
    try std.testing.expect(std.mem.endsWith(u8, lexical, "\\bin\\缺失.txt"));
}

pub const DirRef = if (is_windows) void else Fd;

pub const FileRef = struct {
    dir: DirRef,
    path: []const u8,

    pub fn openAt(self: FileRef, flags: O, mode: c_uint) c_int {
        var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (is_windows) {
            const path_z = zeroTerminated(&buf, self.path) orelse return -1;
            var nofollow = flags;
            nofollow.NOFOLLOW = true;
            return open(path_z, nofollow, mode);
        } else {
            const name_z = zeroTerminated(&buf, std.fs.path.basename(self.path)) orelse return -1;
            var nofollow = flags;
            nofollow.NOFOLLOW = true;
            nofollow.CLOEXEC = true;
            return std.c.openat(self.dir, name_z, nofollow, mode);
        }
    }

    pub fn createAt(self: FileRef) c_int {
        if (is_windows) {
            var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
            const path_z = zeroTerminated(&buf, self.path) orelse return -1;
            return createSpoolFile(path_z);
        } else {
            return self.openAt(.{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        }
    }

    pub fn unlinkAt(self: FileRef) error{ NotFound, UnlinkFailed }!void {
        var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (is_windows) {
            const path_z = zeroTerminated(&buf, self.path) orelse return error.UnlinkFailed;
            return unlinkPath(path_z);
        } else {
            const name_z = zeroTerminated(&buf, std.fs.path.basename(self.path)) orelse return error.UnlinkFailed;
            if (std.c.unlinkat(self.dir, name_z, 0) != 0) {
                return if (lastErrnoIs(.NOENT)) error.NotFound else error.UnlinkFailed;
            }
        }
    }
};

fn zeroTerminated(buf: *[std.fs.max_path_bytes + 1]u8, bytes: []const u8) ?[*:0]const u8 {
    if (bytes.len >= buf.len or std.mem.indexOfScalar(u8, bytes, 0) != null) return null;
    @memcpy(buf[0..bytes.len], bytes);
    buf[bytes.len] = 0;
    return @ptrCast(buf);
}

pub const PinnedDir = struct {
    handle: if (is_windows) std.os.windows.HANDLE else Fd,

    pub fn ref(self: PinnedDir) DirRef {
        if (is_windows) {
            return {};
        } else {
            return self.handle;
        }
    }

    pub fn close(self: PinnedDir) void {
        if (is_windows) {
            std.os.windows.CloseHandle(self.handle);
        } else {
            _ = std.c.close(self.handle);
        }
    }

    pub fn ownedPrivately(self: PinnedDir, owner: u32) bool {
        if (is_windows) {
            return windowsPrivateDir(self.handle);
        } else {
            const info = fileInfo(self.handle) catch return false;
            return info.is_dir and info.uid == owner and (info.mode & 0o077) == 0;
        }
    }
};

pub const PrivateDirCreation = enum { created, exists, failed };

pub fn mkdirPrivate(path: [*:0]const u8) PrivateDirCreation {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return .failed;
        var descriptor: ?*anyopaque = null;
        if (ConvertStringSecurityDescriptorToSecurityDescriptorW(PRIVATE_DIR_SDDL, 1, &descriptor, null) == 0) return .failed;
        defer _ = LocalFree(descriptor);
        var attributes = std.os.windows.SECURITY_ATTRIBUTES{
            .nLength = @sizeOf(std.os.windows.SECURITY_ATTRIBUTES),
            .lpSecurityDescriptor = descriptor,
            .bInheritHandle = .FALSE,
        };
        if (CreateDirectoryW(wide.ptr, &attributes) != 0) return .created;
        const code = GetLastError();
        return if (code == ERROR_ALREADY_EXISTS or code == ERROR_FILE_EXISTS) .exists else .failed;
    } else {
        if (std.c.mkdir(path, 0o700) == 0) return .created;
        return if (lastErrnoIs(.EXIST)) .exists else .failed;
    }
}

pub fn pinDir(path: [*:0]const u8) error{PinFailed}!PinnedDir {
    if (is_windows) {
        var wbuf: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
        const wide = toWide(std.mem.span(path), &wbuf) catch return error.PinFailed;
        const handle = CreateFileW(
            wide.ptr,
            FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | READ_CONTROL,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            null,
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | PIN_FLAG_OPEN_REPARSE_POINT,
            null,
        );
        if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.PinFailed;
        var info: BY_HANDLE_FILE_INFORMATION = undefined;
        if (GetFileInformationByHandle(handle, &info) == 0 or
            (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0 or
            (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0)
        {
            std.os.windows.CloseHandle(handle);
            return error.PinFailed;
        }
        return .{ .handle = handle };
    } else {
        const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(std.c.mode_t, 0));
        if (fd < 0) return error.PinFailed;
        return .{ .handle = fd };
    }
}

fn windowsPrivateDir(handle: std.os.windows.HANDLE) bool {
    var owner: ?*anyopaque = null;
    var dacl: ?*ACL = null;
    var descriptor: ?*anyopaque = null;
    if (GetSecurityInfo(handle, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION, &owner, null, &dacl, null, &descriptor) != 0) return false;
    defer _ = LocalFree(descriptor);
    var control: u16 = 0;
    var revision: u32 = 0;
    if (GetSecurityDescriptorControl(descriptor, &control, &revision) == 0) return false;
    if ((control & SE_DACL_PROTECTED) == 0) return false;
    if (!sidIsTokenOwner(owner orelse return false)) return false;
    const acl = dacl orelse return false;
    var index: u32 = 0;
    while (index < acl.AceCount) : (index += 1) {
        var raw: ?*anyopaque = null;
        if (GetAce(acl, index, &raw) == 0) return false;
        const ace: *const ACCESS_ALLOWED_ACE = @ptrCast(@alignCast(raw orelse return false));
        if (ace.AceType != ACCESS_ALLOWED_ACE_TYPE) return false;
        const sid: *anyopaque = @ptrCast(@constCast(&ace.SidStart));
        if (IsWellKnownSid(sid, WinCreatorOwnerRightsSid) == 0 and
            IsWellKnownSid(sid, WinLocalSystemSid) == 0 and
            IsWellKnownSid(sid, WinBuiltinAdministratorsSid) == 0) return false;
    }
    return true;
}

fn sidIsTokenOwner(sid: *anyopaque) bool {
    var token: std.os.windows.HANDLE = undefined;
    if (OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token) == 0) return false;
    defer std.os.windows.CloseHandle(token);
    var buffer: [256]u8 align(@alignOf(TOKEN_OWNER)) = undefined;
    var needed: u32 = 0;
    if (GetTokenInformation(token, TokenOwner, &buffer, buffer.len, &needed) == 0) return false;
    const token_owner: *const TOKEN_OWNER = @ptrCast(&buffer);
    return EqualSid(sid, token_owner.Owner) != 0;
}

const PRIVATE_DIR_SDDL = std.unicode.utf8ToUtf16LeStringLiteral("D:P(A;OICI;FA;;;OW)(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)");
const ERROR_FILE_EXISTS: u32 = 80;
const ERROR_ALREADY_EXISTS: u32 = 183;
const FILE_LIST_DIRECTORY: u32 = 0x1;
const FILE_READ_ATTRIBUTES: u32 = 0x80;
const READ_CONTROL: u32 = 0x0002_0000;
const PIN_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
const SE_FILE_OBJECT: u32 = 1;
const OWNER_SECURITY_INFORMATION: u32 = 0x1;
const DACL_SECURITY_INFORMATION: u32 = 0x4;
const SE_DACL_PROTECTED: u16 = 0x1000;
const ACCESS_ALLOWED_ACE_TYPE: u8 = 0;
const TOKEN_QUERY: u32 = 0x8;
const TokenOwner: u32 = 4;
const WinLocalSystemSid: u32 = 22;
const WinBuiltinAdministratorsSid: u32 = 26;
const WinCreatorOwnerRightsSid: u32 = 71;

const BY_HANDLE_FILE_INFORMATION = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: [2]u32,
    ftLastAccessTime: [2]u32,
    ftLastWriteTime: [2]u32,
    dwVolumeSerialNumber: u32,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
    nNumberOfLinks: u32,
    nFileIndexHigh: u32,
    nFileIndexLow: u32,
};

const ACL = extern struct {
    AclRevision: u8,
    Sbz1: u8,
    AclSize: u16,
    AceCount: u16,
    Sbz2: u16,
};

const ACCESS_ALLOWED_ACE = extern struct {
    AceType: u8,
    AceFlags: u8,
    AceSize: u16,
    Mask: u32,
    SidStart: u32,
};

const TOKEN_OWNER = extern struct {
    Owner: *anyopaque,
};

extern "kernel32" fn GetFileInformationByHandle(handle: std.os.windows.HANDLE, info: *BY_HANDLE_FILE_INFORMATION) callconv(.winapi) c_int;
extern "kernel32" fn CreateDirectoryW(path: [*:0]const u16, attributes: ?*std.os.windows.SECURITY_ATTRIBUTES) callconv(.winapi) c_int;
extern "kernel32" fn LocalFree(memory: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) std.os.windows.HANDLE;
extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl: [*:0]const u16, revision: u32, descriptor: *?*anyopaque, size: ?*u32) callconv(.winapi) c_int;
extern "advapi32" fn GetSecurityInfo(handle: std.os.windows.HANDLE, object_type: u32, info: u32, owner: ?*?*anyopaque, group: ?*?*anyopaque, dacl: ?*?*ACL, sacl: ?*?*anyopaque, descriptor: *?*anyopaque) callconv(.winapi) u32;
extern "advapi32" fn GetSecurityDescriptorControl(descriptor: ?*anyopaque, control: *u16, revision: *u32) callconv(.winapi) c_int;
extern "advapi32" fn GetAce(acl: *ACL, index: u32, ace: *?*anyopaque) callconv(.winapi) c_int;
extern "advapi32" fn IsWellKnownSid(sid: *anyopaque, kind: u32) callconv(.winapi) c_int;
extern "advapi32" fn OpenProcessToken(process: std.os.windows.HANDLE, access: u32, token: *std.os.windows.HANDLE) callconv(.winapi) c_int;
extern "advapi32" fn GetTokenInformation(token: std.os.windows.HANDLE, class: u32, info: *anyopaque, length: u32, needed: *u32) callconv(.winapi) c_int;
extern "advapi32" fn EqualSid(a: *anyopaque, b: *anyopaque) callconv(.winapi) c_int;

test "freeBytesFromStatvfs and freeBytesFromTotals treat zero block size or zero total as unknown while reporting full disks" {
    try std.testing.expectEqual(@as(?u64, 200 * 4096), freeBytesFromStatvfs(200, 1000, 0, 4096));
    try std.testing.expectEqual(@as(?u64, 50 * 1024), freeBytesFromStatvfs(50, 1000, 1024, 4096));
    try std.testing.expectEqual(@as(?u64, null), freeBytesFromStatvfs(200, 1000, 0, 0));
    try std.testing.expectEqual(@as(?u64, null), freeBytesFromStatvfs(0, 0, 4096, 4096));
    try std.testing.expectEqual(@as(?u64, 0), freeBytesFromStatvfs(0, 1000, 4096, 4096));
    try std.testing.expectEqual(@as(?u64, 0), freeBytesFromStatvfs(0, 1000, 0, 4096));
    try std.testing.expectEqual(@as(?u64, null), freeBytesFromStatvfs(std.math.maxInt(u64), 1000, 4096, 4096));
    try std.testing.expectEqual(@as(?u64, null), freeBytesFromTotals(0, 0));
    try std.testing.expectEqual(@as(?u64, 0), freeBytesFromTotals(0, 4096));
    try std.testing.expectEqual(@as(?u64, 1234), freeBytesFromTotals(1234, 4096));
}

test "freeBytesFromFsStat handles signed glibc statfs, unsigned musl statfs, and darwin statvfs field types" {
    const GlibcStatfs = struct { f_bavail: u64, f_blocks: u64, f_frsize: i64, f_bsize: i64 };
    const MuslStatfs = struct { f_bavail: u64, f_blocks: u64, f_frsize: u64, f_bsize: u64 };
    const DarwinStatvfs = struct { f_bavail: u32, f_blocks: u32, f_frsize: u64, f_bsize: u64 };

    const glibc_ok: GlibcStatfs = .{ .f_bavail = 200, .f_blocks = 1000, .f_frsize = 0, .f_bsize = 4096 };
    const glibc_neg_frsize: GlibcStatfs = .{ .f_bavail = 200, .f_blocks = 1000, .f_frsize = -1, .f_bsize = 4096 };
    const glibc_neg_bsize: GlibcStatfs = .{ .f_bavail = 200, .f_blocks = 1000, .f_frsize = 4096, .f_bsize = -1 };
    const musl_ok: MuslStatfs = .{ .f_bavail = 50, .f_blocks = 1000, .f_frsize = 1024, .f_bsize = 4096 };
    const darwin_ok: DarwinStatvfs = .{ .f_bavail = 300, .f_blocks = 2000, .f_frsize = 4096, .f_bsize = 1048576 };

    try std.testing.expectEqual(@as(?u64, 200 * 4096), freeBytesFromFsStat(&glibc_ok));
    try std.testing.expectEqual(@as(?u64, null), freeBytesFromFsStat(&glibc_neg_frsize));
    try std.testing.expectEqual(@as(?u64, null), freeBytesFromFsStat(&glibc_neg_bsize));
    try std.testing.expectEqual(@as(?u64, 50 * 1024), freeBytesFromFsStat(&musl_ok));
    try std.testing.expectEqual(@as(?u64, 300 * 4096), freeBytesFromFsStat(&darwin_ok));
}
