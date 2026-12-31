//! W5 可移植路径/环境（跨平台移植 roadmap，tinykg node 8870）。
//!
//! POSIX 特有的路径/环境常量在 Windows 上不同：
//! - null 设备：`/dev/null` → `NUL`
//! - home：`$HOME` → `$USERPROFILE`（Windows 不设 HOME）
//! - 临时目录：`$TMPDIR` or `/tmp` → `$TEMP` / `$TMP`
//!
//! `std.c.getenv` 本身在 windows-gnu(MSVCRT getenv)可编译，故直接 getenv("HOME") 不是**编译**
//! 阻塞，但在 Windows 上返回 null（HOME 未设）= 运行时行为错误。本模块提供带正确回退的中立入口。

const std = @import("std");
const builtin = @import("builtin");

const sync = @import("sync.zig");

const is_windows = builtin.os.tag == .windows;

/// null 设备路径（丢弃写入的目标，如子进程 stderr 重定向）。
pub const null_device: [*:0]const u8 = if (is_windows) "NUL" else "/dev/null";

// shell 选择在 core/shell.zig(Windows 系统自带 PowerShell/cmd;Bash 工具装了 Git Bash 时用 Git Bash)。

fn envNonEmpty(name: [*:0]const u8) ?[]const u8 {
    const v = std.c.getenv(name) orelse return null;
    const s = std.mem.span(v);
    return if (s.len > 0) s else null;
}

// Windows 环境块是 UTF-16;窄字符 `getenv` 给的是按进程 ANSI 代码页转过的字节,中文用户名下
// (`C:\Users\张三`)不是 UTF-8——喂给 platform/fs 的宽字符入口会被当成非法 UTF-8 拒掉,而
// 从前的窄字符 `_open`/`_mkdir` 恰好用同一个代码页解回去,所以"看起来能用"。这里改从
// `GetEnvironmentVariableW` 读、转成 UTF-8 写进**每个公开函数自己的静态缓冲**(#121 输入侧)。
// 静态缓冲:homeDir/tempDir 的返回值被调用方长期持有(App 配置),不能借用栈;每次调用都重新
// 读环境(测试会 setEnv 后再调),并发调用会数据竞争,后续调用也会覆盖此前返回的切片。
var home_utf8: if (is_windows) [std.fs.max_path_bytes]u8 else void = undefined;
var userprofile_utf8: if (is_windows) [std.fs.max_path_bytes]u8 else void = undefined;
var home_resolved_utf8: if (is_windows) [std.fs.max_path_bytes]u8 else void = undefined;
var homedrive_utf8: if (is_windows) [std.fs.max_path_bytes]u8 else void = undefined;
var homepath_utf8: if (is_windows) [std.fs.max_path_bytes]u8 else void = undefined;
var temp_utf8: if (is_windows) [std.fs.max_path_bytes]u8 else void = undefined;
var state_home_utf8: if (is_windows) [std.fs.max_path_bytes]u8 else void = undefined;
var sessions_dir_utf8: if (is_windows) [std.fs.max_path_bytes]u8 else void = undefined;
var metask_home_utf8: if (is_windows) [std.fs.max_path_bytes]u8 else void = undefined;
var codex_home_utf8: if (is_windows) [std.fs.max_path_bytes]u8 else void = undefined;
var launcher_utf8: if (is_windows) [std.fs.max_path_bytes]u8 else void = undefined;
var invoked_command_utf8: if (is_windows) [256]u8 else void = undefined;
var git_bash_utf8: if (is_windows) [std.fs.max_path_bytes]u8 else void = undefined;
var rg_bin_utf8: if (is_windows) [std.fs.max_path_bytes + 1]u8 else void = undefined;

fn envNonEmptyZ(name: [*:0]const u8) ?[:0]const u8 {
    const v = std.c.getenv(name) orelse return null;
    const s = std.mem.span(v);
    return if (s.len > 0) s else null;
}

fn envNonEmptyWZ(name: [*:0]const u16, out: []u8) ?[:0]const u8 {
    if (out.len == 0) return null;
    const s = envNonEmptyW(name, out[0 .. out.len - 1]) orelse return null;
    out[s.len] = 0;
    return out[0..s.len :0];
}

const WIDE_ENV_FAST_CAP: usize = 512;
const WIDE_ENV_MAX_ATTEMPTS: usize = 4;

const WideEnvProbe = union(enum) {
    unset,
    empty,
    failed,
    read: usize,
    need: usize,
};

const WideEnvResult = union(enum) {
    unset,
    empty,
    too_long,
    failed,
    slice: WideEnvSlice,
};

const WideEnvSlice = struct {
    data: []const u16,
    owned: ?[]u16 = null,

    fn deinit(self: WideEnvSlice, gpa: std.mem.Allocator) void {
        if (self.owned) |buf| gpa.free(buf);
    }
};

fn readWideEnvWith(
    gpa: std.mem.Allocator,
    small: *[WIDE_ENV_FAST_CAP]u16,
    max_units: ?usize,
    ctx: anytype,
    comptime fetch: fn (@TypeOf(ctx), []u16) WideEnvProbe,
) error{OutOfMemory}!WideEnvResult {
    var need: usize = 0;
    switch (fetch(ctx, small[0..])) {
        .unset => return .unset,
        .empty => return .empty,
        .failed => return .failed,
        .read => |n| {
            if (max_units) |limit| if (n > limit) return .too_long;
            return .{ .slice = .{ .data = small[0..n] } };
        },
        .need => |req| need = req,
    }
    var attempt: usize = 0;
    while (attempt < WIDE_ENV_MAX_ATTEMPTS) : (attempt += 1) {
        if (need == 0) return .failed;
        const value_units = need - 1;
        if (max_units) |limit| if (value_units > limit) return .too_long;
        const heap_buf = try gpa.alloc(u16, need);
        switch (fetch(ctx, heap_buf)) {
            .unset => {
                gpa.free(heap_buf);
                return .unset;
            },
            .empty => {
                gpa.free(heap_buf);
                return .empty;
            },
            .failed => {
                gpa.free(heap_buf);
                return .failed;
            },
            .read => |n| {
                if (max_units) |limit| if (n > limit) {
                    gpa.free(heap_buf);
                    return .too_long;
                };
                return .{ .slice = .{ .data = heap_buf[0..n], .owned = heap_buf } };
            },
            .need => |next_req| {
                gpa.free(heap_buf);
                need = next_req;
            },
        }
    }
    return .failed;
}

fn win32FetchWideEnv(wname: [*:0]const u16, buf: []u16) WideEnvProbe {
    if (buf.len == 0 or buf.len > std.math.maxInt(u32)) return .failed;
    SetLastError(0);
    const n = GetEnvironmentVariableW(wname, buf.ptr, @intCast(buf.len));
    if (n == 0) {
        return switch (std.os.windows.GetLastError()) {
            .ENVVAR_NOT_FOUND => .unset,
            .SUCCESS => .empty,
            else => .failed,
        };
    }
    const count: usize = @intCast(n);
    if (count >= buf.len) return .{ .need = if (count == buf.len) count + 1 else count };
    return .{ .read = count };
}

fn encodeWideName(name: []const u8, wname: *[256:0]u16) ?[*:0]const u16 {
    if (name.len == 0 or name.len >= wname.len) return null;
    const wlen = std.unicode.utf8ToUtf16Le(wname, name) catch return null;
    if (wlen >= wname.len) return null;
    wname[wlen] = 0;
    return wname[0..wlen :0].ptr;
}

fn envNonEmptyW(name: [*:0]const u16, out: []u8) ?[]const u8 {
    var small: [WIDE_ENV_FAST_CAP]u16 = undefined;
    const res = readWideEnvWith(std.heap.page_allocator, &small, out.len, name, win32FetchWideEnv) catch return null;
    const wide = switch (res) {
        .slice => |s| s,
        else => return null,
    };
    defer wide.deinit(std.heap.page_allocator);
    const utf8_len = wideEnvUtf8Len(wide.data) orelse return null;
    if (utf8_len == 0 or utf8_len > out.len) return null;
    const len = std.unicode.utf16LeToUtf8(out[0..utf8_len], wide.data) catch return null;
    return if (len > 0) out[0..len] else null;
}
extern "kernel32" fn GetEnvironmentVariableW(lpName: [*:0]const u16, lpBuffer: [*]u16, nSize: u32) callconv(.winapi) u32;
extern "kernel32" fn SetLastError(dwErrCode: u32) callconv(.winapi) void;

pub fn windowsHomeFrom(home: ?[]const u8, userprofile: ?[]const u8, homedrive: ?[]const u8, homepath: ?[]const u8, out: []u8) ?[]const u8 {
    if (home) |raw| {
        const h = withoutVerbatim(raw, out);
        if (h.len > 0) {
            if (isWindowsNativeAbsolute(h)) return h;
            if (msysHomeToWindows(h, out)) |converted| return converted;
        }
    }
    if (userprofile) |raw| {
        const u = withoutVerbatim(raw, out);
        if (u.len > 0 and isWindowsNativeAbsolute(u)) return u;
    }
    const drive = homedrive orelse "";
    const path = homepath orelse "";
    if (drive.len == 0 or path.len == 0 or drive.len + path.len > out.len) return null;
    @memcpy(out[0..drive.len], drive);
    @memcpy(out[drive.len .. drive.len + path.len], path);
    const composed = out[0 .. drive.len + path.len];
    return if (isWindowsNativeAbsolute(composed)) composed else null;
}

fn isWindowsSeparator(c: u8) bool {
    return c == '/' or c == '\\';
}

fn withoutVerbatim(path: []const u8, out: []u8) []const u8 {
    const unc_prefix = "\\\\?\\UNC\\";
    if (std.mem.startsWith(u8, path, unc_prefix)) {
        const rest = path[unc_prefix.len..];
        if (out.len < rest.len + 2) return path[0..0];
        out[0] = '\\';
        out[1] = '\\';
        @memcpy(out[2 .. 2 + rest.len], rest);
        return out[0 .. 2 + rest.len];
    }
    if (std.mem.startsWith(u8, path, "\\\\?\\") and path.len >= 6 and path[5] == ':') return path[4..];
    return path;
}

fn wideEnvUtf8Len(w: []const u16) ?usize {
    var it = std.unicode.Utf16LeIterator.init(w);
    var len: usize = 0;
    while (it.nextCodepoint() catch return null) |cp| {
        len += std.unicode.utf8CodepointSequenceLength(cp) catch return null;
    }
    return len;
}

fn isWindowsNativeAbsolute(s: []const u8) bool {
    if (s.len >= 3 and std.ascii.isAlphabetic(s[0]) and s[1] == ':' and isWindowsSeparator(s[2])) return true;
    if (s.len < 2 or !isWindowsSeparator(s[0]) or s[1] != s[0]) return false;
    var parts = std.mem.tokenizeAny(u8, s[2..], "/\\");
    return parts.next() != null and parts.next() != null;
}

fn msysHomeToWindows(s: []const u8, out: []u8) ?[]const u8 {
    if (s.len == 0 or s[0] != '/') return null;
    var rest: []const u8 = undefined;
    var letter: u8 = undefined;
    if (std.mem.startsWith(u8, s, "/cygdrive/")) {
        const after = s["/cygdrive/".len..];
        if (after.len == 0 or !std.ascii.isAlphabetic(after[0])) return null;
        if (after.len > 1 and after[1] != '/') return null;
        letter = after[0];
        rest = if (after.len > 1) after[2..] else after[1..];
    } else {
        if (s.len < 2 or !std.ascii.isAlphabetic(s[1])) return null;
        if (s.len > 2 and s[2] != '/') return null;
        letter = s[1];
        rest = if (s.len > 2) s[3..] else s[2..];
    }
    const len = 3 + rest.len;
    if (len > out.len) return null;
    out[0] = std.ascii.toUpper(letter);
    out[1] = ':';
    out[2] = '\\';
    for (rest, 0..) |c, i| out[3 + i] = if (c == '/') '\\' else c;
    return out[0..len];
}

/// 用户 home 目录。POSIX=$HOME;Windows=windowsHomeFrom($HOME, $USERPROFILE, $HOMEDRIVE, $HOMEPATH),UTF-8。
/// 返回 null=均未设(调用方决定 error.NoHome / 兜底)。
pub fn homeDir() ?[]const u8 {
    if (is_windows) {
        const home = envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral("HOME"), &home_utf8);
        const profile = envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral("USERPROFILE"), &userprofile_utf8);
        const drive = envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral("HOMEDRIVE"), &homedrive_utf8);
        const path = envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral("HOMEPATH"), &homepath_utf8);
        return windowsHomeFrom(home, profile, drive, path, &home_resolved_utf8);
    }
    return envNonEmpty("HOME");
}

/// `METACODES_HOME`(util/state_root.zig 的状态根覆盖),UTF-8;空值=未设。
pub fn metacodesHomeEnv() ?[]const u8 {
    if (is_windows) return envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral("METACODES_HOME"), &state_home_utf8);
    return envNonEmpty("METACODES_HOME");
}

pub fn metacodesSessionsDirEnv() ?[]const u8 {
    if (is_windows) return envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral("METACODES_SESSIONS_DIR"), &sessions_dir_utf8);
    return envNonEmpty("METACODES_SESSIONS_DIR");
}

pub fn metaskHomeEnv() ?[]const u8 {
    if (is_windows) return envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral("METASK_HOME"), &metask_home_utf8);
    return envNonEmpty("METASK_HOME");
}

/// `CODEX_HOME`(Codex CLI 的配置根,缺省 `~/.codex`),UTF-8;空值=未设。只用于读取
/// Codex 的 skills / config.toml 做兼容,metacodes 自己的状态不放在这里。
pub fn codexHomeEnv() ?[]const u8 {
    if (is_windows) return envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral("CODEX_HOME"), &codex_home_utf8);
    return envNonEmpty("CODEX_HOME");
}

/// `METACODES_BWRAP`: the bubblewrap executable the Linux sandbox uses
/// instead of `/usr/bin/bwrap` / `/bin/bwrap` (sandbox/bwrap.zig); empty =
/// unset. Linux only: no other platform has the backend.
pub fn bwrapEnv() ?[]const u8 {
    if (builtin.os.tag != .linux) return null;
    return envNonEmpty("METACODES_BWRAP");
}

/// The variable the launcher `metacodes install` writes sets to its own path
/// (`$0`) before it execs the installed executable (app/install.zig
/// `launcherBody`), so messages can name the command the user ran (#482).
pub const launcher_env_name = "METACODES_LAUNCHER";

/// `METACODES_LAUNCHER`, UTF-8; empty = unset. Believe it only through
/// app/invocation.zig, which checks the launcher it names.
pub fn launcherEnv() ?[]const u8 {
    if (is_windows) return envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral(launcher_env_name), &launcher_utf8);
    return envNonEmpty(launcher_env_name);
}

pub fn envOwned(gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?[]u8 {
    if (is_windows) {
        var wname: [256:0]u16 = undefined;
        const wname_ptr = encodeWideName(name, &wname) orelse return null;
        var small: [WIDE_ENV_FAST_CAP]u16 = undefined;
        const wide = switch (try readWideEnvWith(gpa, &small, null, wname_ptr, win32FetchWideEnv)) {
            .slice => |s| s,
            else => return null,
        };
        defer wide.deinit(gpa);
        if (wideEnvUtf8Len(wide.data) == null) return null;
        const value = std.unicode.utf16LeToUtf8Alloc(gpa, wide.data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (value.len == 0) {
            gpa.free(value);
            return null;
        }
        return value;
    }
    var zname: [256:0]u8 = undefined;
    if (name.len >= zname.len) return null;
    @memcpy(zname[0..name.len], name);
    zname[name.len] = 0;
    const raw = std.c.getenv(zname[0..name.len :0].ptr) orelse return null;
    const value = std.mem.span(raw);
    if (value.len == 0) return null;
    return try gpa.dupe(u8, value);
}

pub fn envOwnedZ(gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?[:0]u8 {
    if (is_windows) {
        var wname: [256:0]u16 = undefined;
        const wname_ptr = encodeWideName(name, &wname) orelse return null;
        var small: [WIDE_ENV_FAST_CAP]u16 = undefined;
        const wide = switch (try readWideEnvWith(gpa, &small, null, wname_ptr, win32FetchWideEnv)) {
            .slice => |s| s,
            else => return null,
        };
        defer wide.deinit(gpa);
        if (wideEnvUtf8Len(wide.data) == null) return null;
        const value = std.unicode.utf16LeToUtf8AllocZ(gpa, wide.data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (value.len == 0) {
            gpa.free(value);
            return null;
        }
        return value;
    }
    var zname: [256:0]u8 = undefined;
    if (name.len >= zname.len) return null;
    @memcpy(zname[0..name.len], name);
    zname[name.len] = 0;
    const raw = std.c.getenv(zname[0..name.len :0].ptr) orelse return null;
    const value = std.mem.span(raw);
    if (value.len == 0) return null;
    return try gpa.dupeZ(u8, value);
}

pub fn envUtf8(gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?[:0]u8 {
    if (is_windows) {
        var wname: [256:0]u16 = undefined;
        const wname_ptr = encodeWideName(name, &wname) orelse return null;
        var small: [WIDE_ENV_FAST_CAP]u16 = undefined;
        const wide = switch (try readWideEnvWith(gpa, &small, null, wname_ptr, win32FetchWideEnv)) {
            .empty => return try gpa.dupeZ(u8, ""),
            .slice => |s| s,
            else => return null,
        };
        defer wide.deinit(gpa);
        if (wideEnvUtf8Len(wide.data) == null) return null;
        return std.unicode.utf16LeToUtf8AllocZ(gpa, wide.data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }
    var zname: [256:0]u8 = undefined;
    if (name.len >= zname.len) return null;
    @memcpy(zname[0..name.len], name);
    zname[name.len] = 0;
    const raw = std.c.getenv(zname[0..name.len :0].ptr) orelse return null;
    return try gpa.dupeZ(u8, std.mem.span(raw));
}

pub const InternedEnv = union(enum) {
    unset,
    value: []const u8,
    table_full: ?[]const u8,
};

pub fn EnvInternTable(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const Entry = struct { name: []const u8, value: []const u8 };

        mutex: sync.Mutex = .{},
        arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
        entries: [capacity]Entry = undefined,
        count: usize = 0,
        latest: [capacity]Entry = undefined,
        latest_count: usize = 0,

        pub fn intern(self: *Self, name: []const u8, value: []const u8) InternedEnv {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.entries[0..self.count]) |kept| {
                if (std.mem.eql(u8, kept.name, name) and std.mem.eql(u8, kept.value, value)) return self.answerLocked(kept);
            }
            if (self.count == capacity) return .{ .table_full = self.latestLocked(name) };
            const arena = self.arena.allocator();
            const kept: Entry = .{
                .name = arena.dupe(u8, name) catch return .{ .table_full = self.latestLocked(name) },
                .value = arena.dupe(u8, value) catch return .{ .table_full = self.latestLocked(name) },
            };
            self.entries[self.count] = kept;
            self.count += 1;
            return self.answerLocked(kept);
        }

        pub fn unstored(self: *Self, name: []const u8) InternedEnv {
            self.mutex.lock();
            defer self.mutex.unlock();
            return .{ .table_full = self.latestLocked(name) };
        }

        fn answerLocked(self: *Self, kept: Entry) InternedEnv {
            for (self.latest[0..self.latest_count]) |*slot| {
                if (std.mem.eql(u8, slot.name, kept.name)) {
                    slot.value = kept.value;
                    return .{ .value = kept.value };
                }
            }
            self.latest[self.latest_count] = kept;
            self.latest_count += 1;
            return .{ .value = kept.value };
        }

        fn latestLocked(self: *const Self, name: []const u8) ?[]const u8 {
            for (self.latest[0..self.latest_count]) |slot| {
                if (std.mem.eql(u8, slot.name, name)) return slot.value;
            }
            return null;
        }
    };
}

pub const ENV_INTERN_CAPACITY = 256;
var env_intern_table: EnvInternTable(ENV_INTERN_CAPACITY) = .{};

pub fn envInterned(name: []const u8) InternedEnv {
    return envInternedIn(ENV_INTERN_CAPACITY, &env_intern_table, name);
}

fn envInternedIn(comptime capacity: usize, table: *EnvInternTable(capacity), name: []const u8) InternedEnv {
    if (is_windows) {
        var wname: [256:0]u16 = undefined;
        const wname_ptr = encodeWideName(name, &wname) orelse return .unset;
        var small_w: [WIDE_ENV_FAST_CAP]u16 = undefined;
        const res = readWideEnvWith(std.heap.page_allocator, &small_w, null, wname_ptr, win32FetchWideEnv) catch return table.unstored(name);
        const wide = switch (res) {
            .empty => return table.intern(name, ""),
            .slice => |s| s,
            else => return .unset,
        };
        defer wide.deinit(std.heap.page_allocator);
        const utf8_len = wideEnvUtf8Len(wide.data) orelse return .unset;
        var small: [4096]u8 = undefined;
        const on_heap = utf8_len > small.len;
        const utf8 = if (on_heap)
            std.heap.page_allocator.alloc(u8, utf8_len) catch return table.unstored(name)
        else
            small[0..utf8_len];
        defer if (on_heap) std.heap.page_allocator.free(utf8);
        const len = std.unicode.utf16LeToUtf8(utf8, wide.data) catch return .unset;
        return table.intern(name, utf8[0..len]);
    }
    var zname: [256:0]u8 = undefined;
    if (name.len >= zname.len) return .unset;
    @memcpy(zname[0..name.len], name);
    zname[name.len] = 0;
    const raw = std.c.getenv(zname[0..name.len :0].ptr) orelse return .unset;
    return table.intern(name, std.mem.span(raw));
}

pub const RawEnvValue = union(enum) {
    unset,
    empty,
    value: []const u8,
    too_long,
};

pub fn envRaw(name: []const u8, out: []u8) RawEnvValue {
    if (is_windows) {
        var wname: [256:0]u16 = undefined;
        if (name.len >= wname.len) return .too_long;
        const wlen = std.unicode.utf8ToUtf16Le(&wname, name) catch return .too_long;
        if (wlen >= wname.len) return .too_long;
        wname[wlen] = 0;
        var small: [WIDE_ENV_FAST_CAP]u16 = undefined;
        const res = readWideEnvWith(std.heap.page_allocator, &small, out.len, wname[0..wlen :0].ptr, win32FetchWideEnv) catch return .too_long;
        const wide = switch (res) {
            .unset => return .unset,
            .empty => return .empty,
            .too_long, .failed => return .too_long,
            .slice => |s| s,
        };
        defer wide.deinit(std.heap.page_allocator);
        const utf8_len = wideEnvUtf8Len(wide.data) orelse return .too_long;
        if (utf8_len == 0) return .empty;
        if (utf8_len > out.len) return .too_long;
        const len = std.unicode.utf16LeToUtf8(out[0..utf8_len], wide.data) catch return .too_long;
        return if (len == 0) .empty else .{ .value = out[0..len] };
    }
    var zname: [256:0]u8 = undefined;
    if (name.len >= zname.len) return .too_long;
    @memcpy(zname[0..name.len], name);
    zname[name.len] = 0;
    const raw = std.c.getenv(zname[0..name.len :0].ptr) orelse return .unset;
    const s = std.mem.span(raw);
    if (s.len == 0) return .empty;
    if (s.len > out.len) return .too_long;
    @memcpy(out[0..s.len], s);
    return .{ .value = out[0..s.len] };
}

pub fn envIsPresent(name: []const u8) bool {
    if (is_windows) {
        var wname: [256:0]u16 = undefined;
        if (name.len >= wname.len) return true;
        const wlen = std.unicode.utf8ToUtf16Le(&wname, name) catch return true;
        if (wlen >= wname.len) return true;
        wname[wlen] = 0;
        var tiny: [1]u16 = undefined;
        SetLastError(0);
        const n = GetEnvironmentVariableW(&wname, &tiny, tiny.len);
        return !(n == 0 and std.os.windows.GetLastError() == .ENVVAR_NOT_FOUND);
    }
    var zname: [256:0]u8 = undefined;
    if (name.len >= zname.len) return true;
    @memcpy(zname[0..name.len], name);
    zname[name.len] = 0;
    return std.c.getenv(zname[0..name.len :0].ptr) != null;
}

pub fn envIsSet(name: []const u8) bool {
    if (is_windows) {
        var wname: [256:0]u16 = undefined;
        const wname_ptr = encodeWideName(name, &wname) orelse return false;
        var tiny: [2]u16 = undefined;
        SetLastError(0);
        const n = GetEnvironmentVariableW(wname_ptr, &tiny, tiny.len);
        if (n == 0) return false;
        if (n == 1) {
            const len = wideEnvUtf8Len(tiny[0..1]) orelse return false;
            return len > 0;
        }
        var small: [WIDE_ENV_FAST_CAP]u16 = undefined;
        const res = readWideEnvWith(std.heap.page_allocator, &small, null, wname_ptr, win32FetchWideEnv) catch return false;
        const wide = switch (res) {
            .slice => |s| s,
            else => return false,
        };
        defer wide.deinit(std.heap.page_allocator);
        const len = wideEnvUtf8Len(wide.data) orelse return false;
        return len > 0;
    }
    var zname: [256:0]u8 = undefined;
    if (name.len >= zname.len) return false;
    @memcpy(zname[0..name.len], name);
    zname[name.len] = 0;
    const raw = std.c.getenv(zname[0..name.len :0].ptr) orelse return false;
    return raw[0] != 0;
}

pub const invoked_command_env_name = "METACODES_INVOKED_COMMAND";

pub fn invokedCommandEnv() ?[]const u8 {
    if (is_windows) return envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral(invoked_command_env_name), &invoked_command_utf8);
    return envNonEmpty(invoked_command_env_name);
}

pub const git_bash_env_name = "METACODES_GIT_BASH_PATH";

pub fn gitBashEnv() ?[]const u8 {
    if (!is_windows) return null;
    return envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral(git_bash_env_name), &git_bash_utf8);
}

pub fn leanKernelPathEnv(out: []u8) ?[]const u8 {
    if (is_windows) return envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral("METACODES_LEAN_KERNEL_PATH"), out);
    return envNonEmpty("METACODES_LEAN_KERNEL_PATH");
}

pub fn legacyKernelEnvSet() ?[]const u8 {
    const names = [_][]const u8{
        "METACODES_FORMAL_KERNEL_PATH",
        "METACODES_FORMAL_KERNEL_SHA256",
        "METACODES_FORMAL_KERNEL_TIMEOUT_MS",
        "METACODES_PROJECT_KERNEL_PATH",
        "METACODES_PROJECT_KERNEL_SHA256",
        "METACODES_PROJECT_KERNEL_TIMEOUT_MS",
    };
    var buf: [256]u8 = undefined;
    inline for (names) |name| {
        switch (envRaw(name, &buf)) {
            .unset, .empty => {},
            .value, .too_long => return name,
        }
    }
    return null;
}

pub fn formalKernelPathEnv(out: []u8) ?[]const u8 {
    if (is_windows) return envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral("METACODES_FORMAL_KERNEL_PATH"), out);
    return envNonEmpty("METACODES_FORMAL_KERNEL_PATH");
}

pub fn projectKernelPathEnv(out: []u8) ?[]const u8 {
    if (is_windows) return envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral("METACODES_PROJECT_KERNEL_PATH"), out);
    return envNonEmpty("METACODES_PROJECT_KERNEL_PATH");
}

pub fn rgBinEnv() ?[:0]const u8 {
    if (is_windows) return envNonEmptyWZ(std.unicode.utf8ToUtf16LeStringLiteral("RG_BIN"), &rg_bin_utf8);
    return envNonEmptyZ("RG_BIN");
}

/// 当前进程完整环境,`KEY=VALUE` UTF-8 串(arena 持有)。MCP stdio server 的子进程环境由此
/// 构造(Claude Code 语义:继承;Codex 语义:按 allowlist 挑选)。Windows 从
/// `GetEnvironmentStringsW` 读(UTF-16 → UTF-8),不走按 ANSI 代码页转码的窄 `environ`。
pub fn environment(arena: std.mem.Allocator) error{OutOfMemory}![]const [:0]const u8 {
    var out: std.ArrayList([:0]const u8) = .empty;
    if (is_windows) {
        const block = GetEnvironmentStringsW() orelse return out.toOwnedSlice(arena);
        defer _ = FreeEnvironmentStringsW(block);
        var index: usize = 0;
        while (block[index] != 0) {
            const start = index;
            while (block[index] != 0) index += 1;
            const utf8 = std.unicode.utf16LeToUtf8AllocZ(arena, block[start..index]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (utf8) |entry| try out.append(arena, entry);
            index += 1;
        }
        return out.toOwnedSlice(arena);
    }
    var cursor: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    while (cursor[0]) |entry| : (cursor += 1) {
        try out.append(arena, try arena.dupeZ(u8, std.mem.span(entry)));
    }
    return out.toOwnedSlice(arena);
}

extern "kernel32" fn GetEnvironmentStringsW() callconv(.winapi) ?[*]u16;
extern "kernel32" fn FreeEnvironmentStringsW(block: [*]u16) callconv(.winapi) c_int;

/// 临时目录。POSIX=$TMPDIR or /tmp;Windows=$TEMP or $TMP or C:\Windows\Temp,UTF-8。
pub fn tempDir() []const u8 {
    if (is_windows) {
        return envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral("TEMP"), &temp_utf8) orelse
            envNonEmptyW(std.unicode.utf8ToUtf16LeStringLiteral("TMP"), &temp_utf8) orelse
            "C:\\Windows\\Temp";
    }
    return envNonEmpty("TMPDIR") orelse "/tmp";
}

test "homeDir 在 POSIX 返回 $HOME（测试环境设了 HOME）" {
    if (is_windows) return;
    // CI/本地测试环境 HOME 一般有值；若无则跳过断言（不制造假失败）。
    if (homeDir()) |h| {
        try std.testing.expect(h.len > 0);
    }
}

// 进程环境变量写入(主要测试用:设/清一个 env 再验行为)。POSIX setenv/unsetenv;
// Windows msvcrt _putenv_s(name,value)(空 value = 删除)。
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn _putenv_s(name: [*:0]const u8, value: [*:0]const u8) c_int;

pub fn setEnv(name: [*:0]const u8, value: [*:0]const u8) void {
    if (is_windows) {
        _ = _putenv_s(name, value);
    } else {
        _ = setenv(name, value, 1);
    }
}

pub fn unsetEnv(name: [*:0]const u8) void {
    _ = unsetEnvChecked(name);
}

/// 删除一个环境变量并报告 libc/MSVCRT 是否接受了操作。
///
/// 凭证等安全边界不能沿用 `unsetEnv` 的 best-effort 语义：若删除失败，调用方必须
/// fail closed，而不是继续启动会继承父环境的工具子进程。
fn win32DeleteWideEnv(wname: [*:0]const u16) bool {
    SetLastError(0);
    return SetEnvironmentVariableW(wname, null) != 0 or std.os.windows.GetLastError() == .ENVVAR_NOT_FOUND;
}

pub fn unsetEnvChecked(name: [*:0]const u8) bool {
    const slice = std.mem.span(name);
    if (slice.len == 0 or std.mem.indexOfScalar(u8, slice, '=') != null) return false;
    if (is_windows) {
        var wname: [256:0]u16 = undefined;
        const wname_ptr = encodeWideName(slice, &wname) orelse return false;
        const wide_ok = win32DeleteWideEnv(wname_ptr);
        const crt_ok = _putenv_s(name, "") == 0;
        return wide_ok and crt_ok;
    } else {
        return unsetenv(name) == 0;
    }
}

/// 测试 seam(仅测试构建存在;生产构建为 void,不可误用):把 `selfExePath` 观测到的
/// **被调用路径**替换成任意值,用来在进程内复现"经别处 symlink 启动"——macOS 的
/// `_NSGetExecutablePath` 返回的就是 symlink 自身,而 zig 测试二进制永远从真路径起。
/// 串行 test runner 内设置后必须 defer 复位为 null。
pub var test_self_exe_override: if (builtin.is_test) ?[]const u8 else void =
    if (builtin.is_test) null else {};

/// 本进程可执行文件的**被调用路径**(**不依赖 argv[0]**,PATH 裸名启动也可靠)。写进 buf,
/// 返回 slice;失败/不支持平台 → null。macOS `_NSGetExecutablePath` / Linux `/proc/self/exe` /
/// Windows `GetModuleFileNameW`。
///
/// **不解 symlink**:`ln -s <prefix>/bin/metacodes ~/bin/metacodes` 安装后,macOS 返回的是
/// `~/bin/metacodes`(Linux 的 /proc/self/exe 已由内核解好)。凡是要从自身位置推导相邻
/// 产物(bin/rg、libexec/metacodes/<kernel>、vendor/tinykg)的,必须用 `selfExeRealPath`;
/// 本函数只给"再次执行自己"这类不关心物理位置的消费方(swarm teammate fork-exec)。
pub fn selfExePath(buf: []u8) ?[]const u8 {
    if (comptime builtin.is_test) {
        if (test_self_exe_override) |forced| {
            if (forced.len >= buf.len) return null;
            @memcpy(buf[0..forced.len], forced);
            return buf[0..forced.len];
        }
    }
    switch (builtin.os.tag) {
        .macos, .ios => {
            var size: u32 = @intCast(buf.len);
            if (_NSGetExecutablePath(buf.ptr, &size) != 0) return null;
            const len = std.mem.indexOfScalar(u8, buf[0..@min(buf.len, size + 1)], 0) orelse return null;
            return buf[0..len];
        },
        .linux => {
            const n = std.c.readlink("/proc/self/exe", buf.ptr, buf.len);
            if (n <= 0) return null;
            // 恰好塞满 = 可能被截断(readlink 不补 NUL 也不报错)→ 拒绝,勿返回截断路径。
            if (@as(usize, @intCast(n)) >= buf.len) return null;
            return buf[0..@intCast(n)];
        },
        .windows => {
            var wbuf: [4096]u16 = undefined;
            const n = GetModuleFileNameW(null, &wbuf, wbuf.len);
            if (n == 0 or n >= wbuf.len) return null;
            // utf16LeToUtf8 不做输出边界检查(见 platform/dir.zig 同款注释):先保证最坏 3x 放得下。
            if (buf.len < @as(usize, n) * 3) return null;
            const len = std.unicode.utf16LeToUtf8(buf, wbuf[0..n]) catch return null;
            return buf[0..len];
        },
        else => return null,
    }
}
extern "c" fn _NSGetExecutablePath(buf: [*]u8, size: *u32) c_int;

/// 本进程可执行文件的**物理路径**:`selfExePath` 再经 `fs.finalPath` 解 symlink/junction 与 `.`/`..`
/// (Windows 走 CreateFileW + GetFinalPathNameByHandleW,#140;`fs.realpath` 在 Windows 是词法的,解不开)。
/// 相邻产物定位(toolchain 的 rg / Lean kernel、KgClient 的 vendored tinykg)的唯一入口——
/// 三处解析器共用此函数,不再各自决定要不要解 symlink(2026-09-21 实测:经 ~/bin symlink
/// 启动的 release 布局,rg 与两个 kernel 落到 ~/bin 找不到,只有已 realpath 的 tinykg 命中)。
///
/// 被调用路径必须是**绝对路径**,否则直接返回 null、连 realpath 都不做:相对路径在进程 chdir
/// 之后(swarm `--teammate` 进 worktree)会被按新 cwd 解释——POSIX realpath 失败、Windows
/// `_fullpath` 则"成功"地补全成一个错误的绝对路径——相邻查找就可能捡到别的目录里的 rg /
/// kernel,那比 unresolved 更糟(Codex review 2026-09-21;Windows CI 抓到 `_fullpath` 那一半)。
/// 三个 OS 的 selfExePath 生产实现都返回绝对路径,这条只防测试注入与未来的实现漂移。
///
/// finalPath 失败(路径被删、权限)时**回退到被调用路径**而不是返回 null:退化成旧行为,不让
/// 一次解析故障把所有相邻产物变成 unresolved。selfExePath 本身失败也返回 null。
/// 写进 buf,返回 slice。
pub fn selfExeRealPath(buf: []u8) ?[]const u8 {
    var invoked: [std.fs.max_path_bytes + 1]u8 = undefined;
    const invoked_slice = selfExePath(invoked[0 .. invoked.len - 1]) orelse return null;
    if (!std.fs.path.isAbsolute(invoked_slice)) return null;
    invoked[invoked_slice.len] = 0;
    var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved: []const u8 = if (@import("fs.zig").finalPath(invoked[0..invoked_slice.len :0], &resolved_buf)) |r|
        std.mem.span(r)
    else
        invoked_slice;
    if (resolved.len >= buf.len) return null;
    @memcpy(buf[0..resolved.len], resolved);
    return buf[0..resolved.len];
}
extern "kernel32" fn GetModuleFileNameW(hModule: ?*anyopaque, lpFilename: [*]u16, nSize: u32) callconv(.winapi) u32;

pub fn selfLibraryRealPath(buf: []u8) ?[]const u8 {
    if (comptime !(builtin.output_mode == .Lib and builtin.link_mode == .dynamic)) return null;
    var loaded: [std.fs.max_path_bytes + 1]u8 = undefined;
    const loaded_slice = selfLibraryPath(loaded[0 .. loaded.len - 1]) orelse return null;
    if (!std.fs.path.isAbsolute(loaded_slice)) return null;
    loaded[loaded_slice.len] = 0;
    var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved: []const u8 = if (@import("fs.zig").finalPath(loaded[0..loaded_slice.len :0], &resolved_buf)) |r|
        std.mem.span(r)
    else
        loaded_slice;
    if (resolved.len >= buf.len) return null;
    @memcpy(buf[0..resolved.len], resolved);
    return buf[0..resolved.len];
}

fn selfLibraryPath(buf: []u8) ?[]const u8 {
    const anchor: *const anyopaque = @ptrCast(&selfLibraryPath);
    if (is_windows) {
        var module: ?*anyopaque = null;
        if (GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, anchor, &module) == 0) return null;
        var wbuf: [4096]u16 = undefined;
        const n = GetModuleFileNameW(module, &wbuf, wbuf.len);
        if (n == 0 or n >= wbuf.len) return null;
        if (buf.len < @as(usize, n) * 3) return null;
        const len = std.unicode.utf16LeToUtf8(buf, wbuf[0..n]) catch return null;
        return buf[0..len];
    }
    if (builtin.os.tag == .linux) return mappedPathContaining(@intFromPtr(anchor), buf);
    if (comptime !builtin.os.tag.isDarwin()) return null;
    var info: std.c.dl_info = undefined;
    if (std.c.dladdr(anchor, &info) == 0) return null;
    const name = std.mem.span(info.fname);
    if (name.len >= buf.len) return null;
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

fn mappedPathContaining(address: usize, buf: []u8) ?[]const u8 {
    const pfs = @import("fs.zig");
    const fd = pfs.openZ("/proc/self/maps", .{ .ACCMODE = .RDONLY }, 0) catch return null;
    defer pfs.close(fd);
    var chunk: [2 * std.fs.max_path_bytes]u8 = undefined;
    var filled: usize = 0;
    while (true) {
        const n = pfs.readZ(fd, chunk[filled..]) catch return null;
        filled += n;
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, chunk[0..filled], start, '\n')) |end| : (start = end + 1) {
            if (mapsLinePath(chunk[start..end], address)) |path| return copyPath(path, buf);
        }
        if (n == 0) return if (mapsLinePath(chunk[start..filled], address)) |path| copyPath(path, buf) else null;
        if (start == 0 and filled == chunk.len) return null;
        std.mem.copyForwards(u8, chunk[0 .. filled - start], chunk[start..filled]);
        filled -= start;
    }
}

fn copyPath(path: []const u8, buf: []u8) ?[]const u8 {
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    return buf[0..path.len];
}

fn mapsLinePath(line: []const u8, address: usize) ?[]const u8 {
    var fields = std.mem.tokenizeAny(u8, line, " \t");
    const range = fields.next() orelse return null;
    const dash = std.mem.indexOfScalar(u8, range, '-') orelse return null;
    const low = std.fmt.parseInt(usize, range[0..dash], 16) catch return null;
    const high = std.fmt.parseInt(usize, range[dash + 1 ..], 16) catch return null;
    if (address < low or address >= high) return null;
    for (0..4) |_| _ = fields.next() orelse return null;
    const path = std.mem.trimStart(u8, fields.rest(), " \t");
    return if (std.mem.startsWith(u8, path, "/")) path else null;
}

test "a /proc/self/maps line names the mapped file only for an address inside its range" {
    const line = "7f2c00001000-7f2c00005000 r-xp 00001000 08:01 1234       /opt/sdk/my lib/libmetask_agentcore.so";
    try std.testing.expectEqualStrings("/opt/sdk/my lib/libmetask_agentcore.so", mapsLinePath(line, 0x7f2c00001000).?);
    try std.testing.expectEqualStrings("/opt/sdk/my lib/libmetask_agentcore.so", mapsLinePath(line, 0x7f2c00004fff).?);
    try std.testing.expect(mapsLinePath(line, 0x7f2c00005000) == null);
    try std.testing.expect(mapsLinePath(line, 0x7f2c00000fff) == null);
    try std.testing.expect(mapsLinePath("7f2c00001000-7f2c00005000 rw-p 00000000 00:00 0 ", 0x7f2c00002000) == null);
    try std.testing.expect(mapsLinePath("7ffd1000-7ffd2000 rw-p 00000000 00:00 0                          [stack]", 0x7ffd1500) == null);
}
const GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT: u32 = 0x2;
const GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS: u32 = 0x4;
extern "kernel32" fn GetModuleHandleExW(dwFlags: u32, lpModuleName: *const anyopaque, phModule: *?*anyopaque) callconv(.winapi) c_int;

/// 当前用户 id。POSIX getuid;Windows 无 uid 概念 → 用 GetCurrentProcessId 做进程私有目录
/// 区分符(job 落盘目录仅需一个每进程/每用户稳定隔离前缀,非安全边界)。
pub fn uid() u32 {
    if (is_windows) return GetCurrentProcessId();
    return std.c.getuid();
}
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

pub fn hashCwd(cwd: []const u8) [16]u8 {
    const h = std.hash.XxHash64.hash(0, cwd);
    var out: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{x:0>16}", .{h}) catch unreachable;
    return out;
}

pub const CwdHashes = struct {
    canonical: [16]u8,
    legacy: [2][16]u8 = @splat(@splat(0)),
    legacy_len: usize = 0,

    pub fn legacySlice(self: *const CwdHashes) []const [16]u8 {
        return self.legacy[0..self.legacy_len];
    }

    fn addLegacy(self: *CwdHashes, h: [16]u8) void {
        if (std.mem.eql(u8, &h, &self.canonical)) return;
        for (self.legacy[0..self.legacy_len]) |existing| {
            if (std.mem.eql(u8, &existing, &h)) return;
        }
        if (self.legacy_len < self.legacy.len) {
            self.legacy[self.legacy_len] = h;
            self.legacy_len += 1;
        }
    }
};

pub fn canonicalSessionCwd(allocator: std.mem.Allocator, raw_cwd: []const u8) error{ InvalidCwd, OutOfMemory }![]u8 {
    if (raw_cwd.len == 0 or raw_cwd.len >= std.fs.max_path_bytes) return error.InvalidCwd;
    if (std.mem.indexOfScalar(u8, raw_cwd, 0) != null) return error.InvalidCwd;
    if (!std.fs.path.isAbsolute(raw_cwd)) return error.InvalidCwd;
    var path_z: [std.fs.max_path_bytes + 1]u8 = undefined;
    @memcpy(path_z[0..raw_cwd.len], raw_cwd);
    path_z[raw_cwd.len] = 0;
    var resolved_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const resolved_ptr = @import("fs.zig").finalPath(path_z[0..raw_cwd.len :0].ptr, &resolved_buf) orelse return error.InvalidCwd;
    return normalizeCanonicalSessionCwd(allocator, std.mem.span(resolved_ptr), is_windows);
}

pub fn normalizeCanonicalSessionCwd(allocator: std.mem.Allocator, resolved: []const u8, windows_style: bool) error{ InvalidCwd, OutOfMemory }![]u8 {
    if (resolved.len == 0) return error.InvalidCwd;
    var buf = if (windows_style)
        @import("fs.zig").plainWin32Path(allocator, resolved) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnsupportedVerbatimPath => error.InvalidCwd,
        }
    else
        try allocator.dupe(u8, resolved);
    errdefer allocator.free(buf);
    if (!windows_style) {
        if (buf.len > 1 and buf[buf.len - 1] == '/') {
            var end = buf.len;
            while (end > 1 and buf[end - 1] == '/') end -= 1;
            buf = try allocator.realloc(buf, end);
        }
        return buf;
    }

    for (buf) |*ch| {
        if (ch.* == '\\') ch.* = '/';
    }
    if (buf.len >= 2 and std.ascii.isAlphabetic(buf[0]) and buf[1] == ':') {
        buf[0] = std.ascii.toUpper(buf[0]);
    }
    if (buf.len > 3 and buf[buf.len - 1] == '/') {
        var end = buf.len;
        while (end > 3 and buf[end - 1] == '/') end -= 1;
        buf = try allocator.realloc(buf, end);
    }
    return buf;
}

pub fn sessionCwdHash(allocator: std.mem.Allocator, raw_cwd: []const u8) error{OutOfMemory}![16]u8 {
    if (canonicalSessionCwd(allocator, raw_cwd)) |canon| {
        defer allocator.free(canon);
        return hashCwd(canon);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidCwd => {},
    }
    if (normalizeCanonicalSessionCwd(allocator, raw_cwd, is_windows)) |norm| {
        defer allocator.free(norm);
        return hashCwd(norm);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidCwd => return hashCwd(raw_cwd),
    }
}

pub fn sessionCwdHashesForStyle(
    allocator: std.mem.Allocator,
    raw_cwd: []const u8,
    resolved_cwd: ?[]const u8,
    windows_style: bool,
) error{OutOfMemory}!CwdHashes {
    const canon_owned = if (resolved_cwd) |resolved|
        normalizeCanonicalSessionCwd(allocator, resolved, windows_style) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCwd => null,
        }
    else
        normalizeCanonicalSessionCwd(allocator, raw_cwd, windows_style) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCwd => null,
        };
    defer if (canon_owned) |c| allocator.free(c);

    const canonical_hash = if (canon_owned) |c| hashCwd(c) else hashCwd(raw_cwd);
    var out: CwdHashes = .{ .canonical = canonical_hash };
    if (raw_cwd.len > 0) {
        out.addLegacy(hashCwd(raw_cwd));
    }
    if (resolved_cwd) |resolved| {
        if (resolved.len > 0) out.addLegacy(hashCwd(resolved));
    }
    if (windows_style) {
        if (canon_owned) |c| {
            const backslash = try allocator.dupe(u8, c);
            defer allocator.free(backslash);
            for (backslash) |*ch| {
                if (ch.* == '/') ch.* = '\\';
            }
            out.addLegacy(hashCwd(backslash));
        }
    }
    return out;
}

pub fn sessionCwdHashes(allocator: std.mem.Allocator, raw_cwd: []const u8) error{OutOfMemory}!CwdHashes {
    const canon_opt: ?[]u8 = canonicalSessionCwd(allocator, raw_cwd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidCwd => null,
    };
    defer if (canon_opt) |c| allocator.free(c);
    if (canon_opt) |canon| {
        var out: CwdHashes = .{ .canonical = hashCwd(canon) };
        if (raw_cwd.len > 0) out.addLegacy(hashCwd(raw_cwd));
        if (is_windows) {
            const backslash = try allocator.dupe(u8, canon);
            defer allocator.free(backslash);
            for (backslash) |*ch| {
                if (ch.* == '/') ch.* = '\\';
            }
            out.addLegacy(hashCwd(backslash));
        }
        return out;
    }
    return sessionCwdHashesForStyle(allocator, raw_cwd, null, is_windows);
}

test "null_device 平台正确" {
    const nd = std.mem.span(null_device);
    if (is_windows) {
        try std.testing.expectEqualStrings("NUL", nd);
    } else {
        try std.testing.expectEqualStrings("/dev/null", nd);
    }
}

test "tempDir 非空" {
    try std.testing.expect(tempDir().len > 0);
}

test "Windows: homeDir/tempDir come back as UTF-8 for a CJK environment value" {
    // #121 输入侧:环境值经 SetEnvironmentVariableW 以 UTF-16 写入(绕开窄字符 _putenv 的
    // 代码页转换),读回必须是 UTF-8 的精确字节,而不是 ANSI 代码页字节。
    if (!is_windows) return error.SkipZigTest;
    const name_w = std.unicode.utf8ToUtf16LeStringLiteral("HOME");
    var saved: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
    const saved_len = GetEnvironmentVariableW(name_w, &saved, saved.len);
    if (saved_len < saved.len) saved[saved_len] = 0;
    defer _ = SetEnvironmentVariableW(name_w, if (saved_len == 0) null else @ptrCast(&saved));

    const value = "C:\\Users\\张三";
    try std.testing.expect(SetEnvironmentVariableW(name_w, std.unicode.utf8ToUtf16LeStringLiteral(value)) != 0);
    try std.testing.expectEqualStrings(value, homeDir().?);

    const temp_w = std.unicode.utf8ToUtf16LeStringLiteral("TEMP");
    var saved_temp: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
    const saved_temp_len = GetEnvironmentVariableW(temp_w, &saved_temp, saved_temp.len);
    if (saved_temp_len < saved_temp.len) saved_temp[saved_temp_len] = 0;
    defer _ = SetEnvironmentVariableW(temp_w, if (saved_temp_len == 0) null else @ptrCast(&saved_temp));
    try std.testing.expect(SetEnvironmentVariableW(temp_w, std.unicode.utf8ToUtf16LeStringLiteral("C:\\Users\\张三\\临时")) != 0);
    try std.testing.expectEqualStrings("C:\\Users\\张三\\临时", tempDir());
}
extern "kernel32" fn SetEnvironmentVariableW(lpName: [*:0]const u16, lpValue: ?[*:0]const u16) callconv(.winapi) c_int;

test "selfExeRealPath resolves a symlinked invocation to the physical executable" {
    // Windows 也跑:realpath 现在经句柄解析 symlink/junction(#140)。runner 没有 symlink 特权时
    // 由 symlinkOrSkip 标成 skip;junction 形态由下一个用例覆盖(不需特权)。
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "prefix/bin");
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.writeFile(io, .{ .sub_path = "prefix/bin/metacodes", .data = "#!/bin/sh\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    // 物理路径的期望值来自 std(Windows 走 NT 宽字符 API + GetFinalPathNameByHandle),不是被测函数自己。
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buf[0..try tmp.dir.realPathFile(io, "prefix/bin/metacodes", &real_buf)];
    try @import("test_support.zig").symlinkOrSkip(tmp.dir, io, real, "elsewhere/metacodes", .{});
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "{s}/elsewhere/metacodes", .{root});

    test_self_exe_override = link;
    defer test_self_exe_override = null;
    var raw_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(link, selfExePath(&raw_buf).?);
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(real, selfExeRealPath(&out).?);
}

test "selfExeRealPath resolves an invocation through an NTFS junction to the physical executable" {
    // #140 的常见安装形态:`mklink /J`(目录挂载点,不需要特权)。`_fullpath` 是纯词法的,解不开它。
    if (!is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "prefix/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "prefix/bin/metacodes.exe", .data = "MZ" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buf[0..try tmp.dir.realPathFile(io, "prefix/bin/metacodes.exe", &real_buf)];
    const junction = try std.fmt.allocPrint(a, "{s}\\elsewhere_j", .{root});
    defer a.free(junction);
    const target = try std.fmt.allocPrint(a, "{s}\\prefix", .{root});
    defer a.free(target);
    try @import("test_support.zig").junction(a, junction, target);
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const link = try std.fmt.bufPrint(&link_buf, "{s}\\elsewhere_j\\bin\\metacodes.exe", .{root});

    test_self_exe_override = link;
    defer test_self_exe_override = null;
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = selfExeRealPath(&out).?;
    try std.testing.expectEqualStrings(real, resolved);
    try std.testing.expect(std.mem.indexOf(u8, resolved, "elsewhere_j") == null);
}

test "selfExeRealPath falls back to the invoked path when realpath fails" {
    // 被调用路径已不存在(安装被删/权限)→ finalPath 失败 → 退回原值,而不是 null。
    const ghost = if (is_windows) "C:\\definitely-missing-metacodes-xyzzy\\bin\\metacodes.exe" else "/definitely-missing-metacodes-xyzzy/bin/metacodes";
    test_self_exe_override = ghost;
    defer test_self_exe_override = null;
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(ghost, selfExeRealPath(&out).?);
}

test "selfExeRealPath refuses a relative invoked path before consulting realpath" {
    // 相对路径 = 会随 cwd 漂移的基准 → null。**不能**靠解析失败来拒:Windows 词法 `_wfullpath`
    // 对相对路径会成功补全(CI 2026-09-21 实证),所以先看 isAbsolute。存在的相对路径也一样拒。
    const ghost = if (is_windows) "bin\\definitely-missing-metacodes-xyzzy.exe" else "bin/definitely-missing-metacodes-xyzzy";
    test_self_exe_override = ghost;
    defer test_self_exe_override = null;
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(selfExeRealPath(&out) == null);
    // 存在的相对路径(build.zig 在仓库根;测试 cwd = 构建根)同样拒绝,证明拒的是"相对",不是"缺席"。
    test_self_exe_override = "build.zig";
    try std.testing.expect(selfExeRealPath(&out) == null);
}

test "selfExeRealPath of the real test binary is an existing absolute path" {
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const p = selfExeRealPath(&out) orelse return error.SkipZigTest;
    try std.testing.expect(std.fs.path.isAbsolute(p));
    var z: [std.fs.max_path_bytes + 1]u8 = undefined;
    @memcpy(z[0..p.len], p);
    z[p.len] = 0;
    try std.testing.expect(@import("fs.zig").exists(z[0..p.len :0]));
}

test "W-P1-08 windowsHomeFrom: native paths as is, MSYS drive forms converted, else USERPROFILE, else HOME" {
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const profile = "C:\\profile";
    try std.testing.expectEqualStrings("C:\\home\\a", windowsHomeFrom("C:\\home\\a", profile, null, null, &out).?);
    try std.testing.expectEqualStrings("c:\\home\\a", windowsHomeFrom("c:\\home\\a", profile, null, null, &out).?);
    try std.testing.expectEqualStrings("c:/home/a", windowsHomeFrom("c:/home/a", profile, null, null, &out).?);
    try std.testing.expectEqualStrings("\\\\srv\\share\\a", windowsHomeFrom("\\\\srv\\share\\a", profile, null, null, &out).?);
    try std.testing.expectEqualStrings("//srv/share/a", windowsHomeFrom("//srv/share/a", profile, null, null, &out).?);
    try std.testing.expectEqualStrings("C:\\home\\a", windowsHomeFrom("/c/home/a", profile, null, null, &out).?);
    try std.testing.expectEqualStrings("C:\\home\\a", windowsHomeFrom("/C/home/a", profile, null, null, &out).?);
    try std.testing.expectEqualStrings("C:\\", windowsHomeFrom("/c", profile, null, null, &out).?);
    try std.testing.expectEqualStrings("C:\\", windowsHomeFrom("/c/", profile, null, null, &out).?);
    try std.testing.expectEqualStrings("D:\\", windowsHomeFrom("/d", profile, null, null, &out).?);
    try std.testing.expectEqualStrings("E:\\x", windowsHomeFrom("/cygdrive/e/x", profile, null, null, &out).?);
    try std.testing.expectEqualStrings("C:\\", windowsHomeFrom("/cygdrive/c", profile, null, null, &out).?);
    try std.testing.expectEqualStrings("C:\\home\\a", windowsHomeFrom("/cygdrive/c/home/a", profile, null, null, &out).?);
    try std.testing.expectEqualStrings(profile, windowsHomeFrom("/cygdrive/1", profile, null, null, &out).?);
    try std.testing.expectEqualStrings(profile, windowsHomeFrom("/home/a", profile, null, null, &out).?);
    try std.testing.expectEqualStrings(profile, windowsHomeFrom("/ab/c", profile, null, null, &out).?);
    try std.testing.expectEqualStrings(profile, windowsHomeFrom("relative\\path", profile, null, null, &out).?);
    try std.testing.expectEqualStrings(profile, windowsHomeFrom("", profile, null, null, &out).?);
    try std.testing.expectEqualStrings(profile, windowsHomeFrom(null, profile, null, null, &out).?);
    try std.testing.expectEqualStrings("C:\\home\\a", windowsHomeFrom("/c/home/a", "", null, null, &out).?);
}

test "W-P1-08 windowsHomeFrom: /home/a without USERPROFILE is an error unless HOMEDRIVE+HOMEPATH complete it" {
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(windowsHomeFrom("/home/a", null, null, null, &out) == null);
    try std.testing.expectEqualStrings("C:\\Users\\u", windowsHomeFrom("/home/a", null, "C:", "\\Users\\u", &out).?);
}

test "W-P1-08 windowsHomeFrom: a relative HOME without USERPROFILE is an error unless HOMEDRIVE+HOMEPATH complete it" {
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(windowsHomeFrom("relative\\path", null, null, null, &out) == null);
    try std.testing.expectEqualStrings("C:\\Users\\u", windowsHomeFrom("relative\\path", "", "C:", "\\Users\\u", &out).?);
}

test "W-P1-08 windowsHomeFrom: a relative USERPROFILE is not used; HOMEDRIVE+HOMEPATH or null" {
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("C:\\Users\\u", windowsHomeFrom(null, "relative\\profile", "C:", "\\Users\\u", &out).?);
    try std.testing.expect(windowsHomeFrom(null, "relative\\profile", null, null, &out) == null);
    try std.testing.expect(windowsHomeFrom("relative\\home", "relative\\profile", null, null, &out) == null);
    try std.testing.expectEqualStrings("C:\\profile\\u", windowsHomeFrom(null, "C:\\profile\\u", null, null, &out).?);
}

test "W-P1-08 windowsHomeFrom: without USERPROFILE, HOMEDRIVE+HOMEPATH must form a native path, else null" {
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("C:\\Users\\u", windowsHomeFrom(null, null, "C:", "\\Users\\u", &out).?);
    try std.testing.expect(windowsHomeFrom(null, null, "C:", "Users\\u", &out) == null);
    try std.testing.expect(windowsHomeFrom("", null, null, "\\Users\\u", &out) == null);
    try std.testing.expect(windowsHomeFrom("", "", "", "", &out) == null);
}

pub const ENV_NAME_MAX = 255;
pub const ENV_VALUE_MAX = 1023;

pub fn setEnvUtf8Alloc(gpa: std.mem.Allocator, name: []const u8, value: ?[]const u8) !void {
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "=\x00") != null) return error.InvalidName;
    if (value) |v| {
        if (std.mem.indexOfScalar(u8, v, 0) != null) return error.InvalidValue;
    }
    if (!is_windows) {
        const zname = try gpa.dupeZ(u8, name);
        defer gpa.free(zname);
        if (value) |v| {
            const zvalue = try gpa.dupeZ(u8, v);
            defer gpa.free(zvalue);
            if (setenv(zname.ptr, zvalue.ptr, 1) != 0) return error.SetEnvFailed;
        } else {
            if (unsetenv(zname.ptr) != 0) return error.SetEnvFailed;
        }
        return;
    }
    const wname = try std.unicode.utf8ToUtf16LeAllocZ(gpa, name);
    defer gpa.free(wname);
    if (value) |v| {
        const wval = try std.unicode.utf8ToUtf16LeAllocZ(gpa, v);
        defer gpa.free(wval);
        if (SetEnvironmentVariableW(wname.ptr, wval.ptr) == 0) return error.SetEnvFailed;
    } else {
        const zname = try gpa.dupeZ(u8, name);
        defer gpa.free(zname);
        const wide_ok = win32DeleteWideEnv(wname.ptr);
        const crt_ok = _putenv_s(zname.ptr, "") == 0;
        if (!wide_ok or !crt_ok) return error.SetEnvFailed;
    }
}

pub fn setEnvUtf8(name: []const u8, value: ?[]const u8) !void {
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "=\x00") != null) return error.InvalidName;
    if (name.len > ENV_NAME_MAX) return error.NameTooLong;
    if (value) |v| {
        if (std.mem.indexOfScalar(u8, v, 0) != null) return error.InvalidValue;
        if (v.len > ENV_VALUE_MAX) return error.ValueTooLong;
    }
    var zname: [ENV_NAME_MAX:0]u8 = undefined;
    @memcpy(zname[0..name.len], name);
    zname[name.len] = 0;
    if (!is_windows) {
        if (value) |v| {
            var zvalue: [ENV_VALUE_MAX:0]u8 = undefined;
            @memcpy(zvalue[0..v.len], v);
            zvalue[v.len] = 0;
            if (setenv(zname[0..name.len :0].ptr, zvalue[0..v.len :0].ptr, 1) != 0) return error.SetEnvFailed;
        } else {
            if (!unsetEnvChecked(zname[0..name.len :0].ptr)) return error.SetEnvFailed;
        }
        return;
    }
    var wname: [ENV_NAME_MAX:0]u16 = undefined;
    const wn = try std.unicode.utf8ToUtf16Le(&wname, name);
    wname[wn] = 0;
    if (value) |v| {
        var wval: [ENV_VALUE_MAX:0]u16 = undefined;
        const wv = try std.unicode.utf8ToUtf16Le(&wval, v);
        wval[wv] = 0;
        if (SetEnvironmentVariableW(&wname, &wval) == 0) return error.SetEnvFailed;
    } else {
        const wide_ok = win32DeleteWideEnv(&wname);
        const crt_ok = _putenv_s(zname[0..name.len :0].ptr, "") == 0;
        if (!wide_ok or !crt_ok) return error.SetEnvFailed;
    }
}

test "W-P0-05 envOwnedZ: a set variable comes back as UTF-8, an empty or unset one as null" {
    try setEnvUtf8("METACODES_TEST_ENV_OWNED", "C:\\Users\\张三\\auth.json");
    const got = (try envOwnedZ(std.testing.allocator, "METACODES_TEST_ENV_OWNED")).?;
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("C:\\Users\\张三\\auth.json", got);
    try setEnvUtf8("METACODES_TEST_ENV_OWNED", "");
    try std.testing.expect((try envOwnedZ(std.testing.allocator, "METACODES_TEST_ENV_OWNED")) == null);
    try setEnvUtf8("METACODES_TEST_ENV_OWNED", null);
    try std.testing.expect((try envOwnedZ(std.testing.allocator, "METACODES_TEST_ENV_OWNED")) == null);
}

test "envIsSet: an empty variable is unset, a set non-empty one is set" {
    try setEnvUtf8("METACODES_TEST_ENV_SET", "");
    try std.testing.expect(!envIsSet("METACODES_TEST_ENV_SET"));
    try setEnvUtf8("METACODES_TEST_ENV_SET", "C:\\x.json");
    try std.testing.expect(envIsSet("METACODES_TEST_ENV_SET"));
    try setEnvUtf8("METACODES_TEST_ENV_SET", null);
    try std.testing.expect(!envIsSet("METACODES_TEST_ENV_SET"));
}

test "envRaw and envIsPresent distinguish unset, empty, value, and too_long" {
    const name = "METACODES_TEST_ENV_RAW";
    defer setEnvUtf8(name, null) catch {};
    var buf: [4]u8 = undefined;
    try setEnvUtf8(name, null);
    try std.testing.expectEqual(RawEnvValue.unset, envRaw(name, &buf));
    try std.testing.expect(!envIsPresent(name));
    try setEnvUtf8(name, "");
    try std.testing.expectEqual(RawEnvValue.empty, envRaw(name, &buf));
    try std.testing.expect(envIsPresent(name));
    try setEnvUtf8(name, "abcd");
    switch (envRaw(name, &buf)) {
        .value => |v| try std.testing.expectEqualStrings("abcd", v),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(envIsPresent(name));
    try setEnvUtf8(name, "abcde");
    try std.testing.expectEqual(RawEnvValue.too_long, envRaw(name, &buf));
    try std.testing.expect(envIsPresent(name));
    if (is_windows) {
        const wname = std.unicode.utf8ToUtf16LeStringLiteral(name);
        const bad = [_:0]u16{0xD800};
        try std.testing.expect(SetEnvironmentVariableW(wname, &bad) != 0);
        try std.testing.expectEqual(RawEnvValue.too_long, envRaw(name, &buf));
        try std.testing.expect(envIsPresent(name));
    }
}

test "envUtf8 returns an owned UTF-8 copy, an empty value as empty and an unset one as null" {
    const a = std.testing.allocator;
    const name = "METACODES_TEST_ENV_UTF8";
    defer setEnvUtf8(name, null) catch {};
    try setEnvUtf8(name, null);
    try std.testing.expect((try envUtf8(a, name)) == null);
    try setEnvUtf8(name, "");
    const empty = (try envUtf8(a, name)).?;
    defer a.free(empty);
    try std.testing.expectEqualStrings("", empty);
    const sample = if (is_windows) "C:\\Users\\张三\\任务 一" else "/home/张三/任务 一";
    try setEnvUtf8(name, sample);
    const first = (try envUtf8(a, name)).?;
    defer a.free(first);
    try std.testing.expectEqualStrings(sample, first);
    try std.testing.expectEqual(@as(u8, 0), first.ptr[first.len]);
    try setEnvUtf8(name, "第二个值");
    const second = (try envUtf8(a, name)).?;
    defer a.free(second);
    try std.testing.expectEqualStrings(sample, first);
    try std.testing.expectEqualStrings("第二个值", second);
    try std.testing.expect((try envUtf8(a, "N" ** 256)) == null);
    if (is_windows) {
        const wname = std.unicode.utf8ToUtf16LeStringLiteral(name);
        const bad = [_:0]u16{0xD800};
        try std.testing.expect(SetEnvironmentVariableW(wname, &bad) != 0);
        try std.testing.expect((try envUtf8(a, name)) == null);
    }
}

test "envUtf8 sees a value set through SetEnvironmentVariableW that the CRT copy does not" {
    if (!is_windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const name = "METACODES_TEST_ENV_UTF8_WIDE";
    defer setEnvUtf8(name, null) catch {};
    try std.testing.expect(SetEnvironmentVariableW(
        std.unicode.utf8ToUtf16LeStringLiteral(name),
        std.unicode.utf8ToUtf16LeStringLiteral("C:\\Users\\张三\\caps.json"),
    ) != 0);
    try std.testing.expect(std.c.getenv(name) == null);
    const got = (try envUtf8(a, name)).?;
    defer a.free(got);
    try std.testing.expectEqualStrings("C:\\Users\\张三\\caps.json", got);
}

test "envInterned keeps each value once and its slice stays valid after the variable changes" {
    const name = "METACODES_TEST_ENV_INTERNED";
    defer setEnvUtf8(name, null) catch {};
    var table: EnvInternTable(4) = .{};
    defer table.arena.deinit();
    try setEnvUtf8(name, null);
    try std.testing.expectEqual(InternedEnv.unset, envInternedIn(4, &table, name));
    try setEnvUtf8(name, "");
    try std.testing.expectEqualStrings("", envInternedIn(4, &table, name).value);
    const sample = if (is_windows) "C:\\Users\\张三\\站点" else "http://127.0.0.1:1/张三";
    try setEnvUtf8(name, sample);
    const first = envInternedIn(4, &table, name).value;
    try std.testing.expectEqualStrings(sample, first);
    try setEnvUtf8(name, "http://127.0.0.1:2");
    const second = envInternedIn(4, &table, name).value;
    try std.testing.expectEqualStrings(sample, first);
    try std.testing.expectEqualStrings("http://127.0.0.1:2", second);
    try setEnvUtf8(name, sample);
    try std.testing.expectEqual(first.ptr, envInternedIn(4, &table, name).value.ptr);
    try std.testing.expectEqual(@as(usize, 3), table.count);
}

test "envInterned answers table_full with the variable's own last value once the table is full" {
    var table: EnvInternTable(4) = .{};
    defer table.arena.deinit();
    try std.testing.expect(table.unstored("SITE").table_full == null);
    const site = table.intern("SITE", "http://127.0.0.1:10").value;
    const gateway = table.intern("GATEWAY", "http://127.0.0.1:20").value;
    _ = table.intern("OPENROUTER", "http://127.0.0.1:30").value;
    const site_again = table.intern("SITE", "http://127.0.0.1:11").value;
    try std.testing.expectEqual(@as(usize, 4), table.count);
    try std.testing.expectEqualStrings("http://127.0.0.1:11", table.intern("SITE", "http://127.0.0.1:12").table_full.?);
    try std.testing.expectEqual(site_again.ptr, table.intern("SITE", "http://127.0.0.1:13").table_full.?.ptr);
    try std.testing.expectEqual(gateway.ptr, table.intern("GATEWAY", "http://127.0.0.1:21").table_full.?.ptr);
    try std.testing.expectEqualStrings("http://127.0.0.1:30", table.intern("OPENROUTER", "http://127.0.0.1:31").table_full.?);
    try std.testing.expect(table.intern("OTHER", "http://127.0.0.1:40").table_full == null);
    try std.testing.expectEqual(site.ptr, table.intern("SITE", "http://127.0.0.1:10").value.ptr);
    try std.testing.expectEqualStrings("http://127.0.0.1:10", table.intern("SITE", "http://127.0.0.1:14").table_full.?);
    try std.testing.expectEqualStrings("http://127.0.0.1:20", table.unstored("GATEWAY").table_full.?);
}

test "envInterned keeps three variables apart when they alternate until the table is full" {
    var table: EnvInternTable(8) = .{};
    defer table.arena.deinit();
    const names = [_][]const u8{ "METASK_SITE_URL", "METASK_GATEWAY_URL", "METACODES_OPENROUTER_URL" };
    var last: [names.len][]const u8 = undefined;
    var round: usize = 0;
    while (round < 12) : (round += 1) {
        for (names, 0..) |name, index| {
            var buf: [48]u8 = undefined;
            const value = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}", .{1000 * (index + 1) + round});
            switch (table.intern(name, value)) {
                .value => |kept| {
                    try std.testing.expectEqualStrings(value, kept);
                    last[index] = kept;
                },
                .table_full => |kept| try std.testing.expectEqualStrings(last[index], kept.?),
                .unset => return error.TestUnexpectedResult,
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 8), table.count);
    try std.testing.expectEqualStrings("http://127.0.0.1:1002", last[0]);
    try std.testing.expectEqualStrings("http://127.0.0.1:2002", last[1]);
    try std.testing.expectEqualStrings("http://127.0.0.1:3001", last[2]);
}

test "envInterned from several threads hands every thread a stable copy of the same value" {
    const Worker = struct {
        fn run(table: *EnvInternTable(64), out: *[]const u8) void {
            var round: usize = 0;
            while (round < 200) : (round += 1) {
                var buf: [32]u8 = undefined;
                const v = std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}", .{round % 8}) catch unreachable;
                const got = table.intern("SITE", v).value;
                if (!std.mem.eql(u8, got, v)) return;
                if (round % 8 == 0) out.* = got;
            }
        }
    };
    var table: EnvInternTable(64) = .{};
    defer table.arena.deinit();
    var outs: [4][]const u8 = .{ "", "", "", "" };
    var threads: [4]std.Thread = undefined;
    for (&threads, &outs) |*t, *o| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &table, o });
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, 8), table.count);
    for (outs) |o| {
        try std.testing.expectEqualStrings("http://127.0.0.1:0", o);
        try std.testing.expectEqual(outs[0].ptr, o.ptr);
    }
}

test "W-P1-08 windowsHomeFrom: a verbatim prefix is stripped before the checks, as the TUI does" {
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("C:\\home\\a", windowsHomeFrom("\\\\?\\C:\\home\\a", null, null, null, &out).?);
    try std.testing.expectEqualStrings("\\\\srv\\share\\a", windowsHomeFrom("\\\\?\\UNC\\srv\\share\\a", null, null, null, &out).?);
    try std.testing.expectEqualStrings("C:\\profile", windowsHomeFrom(null, "\\\\?\\C:\\profile", null, null, &out).?);
}

test "W-P1-08 windowsHomeFrom: UNC paths with extra or repeated separators are absolute, as in the TUI" {
    var out: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("\\\\\\srv\\share\\a", windowsHomeFrom("\\\\\\srv\\share\\a", null, null, null, &out).?);
    try std.testing.expectEqualStrings("\\\\srv\\\\share", windowsHomeFrom("\\\\srv\\\\share", null, null, null, &out).?);
    try std.testing.expectEqualStrings("//srv//share", windowsHomeFrom("//srv//share", null, null, null, &out).?);
}

test "W-P0-05 wideEnvUtf8Len: an empty value is unset and an invalid UTF-16 value is not a value" {
    try std.testing.expectEqual(@as(?usize, 0), wideEnvUtf8Len(&[_]u16{}));
    try std.testing.expectEqual(@as(?usize, 1), wideEnvUtf8Len(&[_]u16{'a'}));
    try std.testing.expect(wideEnvUtf8Len(&[_]u16{0xD800}) == null);
}

test "W-P0-05 setEnvUtf8: a name of 256 bytes or a value of 1024 bytes is refused on every platform; 1023 bytes is accepted" {
    try std.testing.expectError(error.NameTooLong, setEnvUtf8("N" ** 256, "x"));
    try std.testing.expectError(error.ValueTooLong, setEnvUtf8("METACODES_TEST_ENV_LIMIT", "v" ** 1024));
    try setEnvUtf8("METACODES_TEST_ENV_LIMIT", "v" ** 1023);
    try setEnvUtf8("METACODES_TEST_ENV_LIMIT", null);
}

test "kernel and rg path env helpers treat empty as unset" {
    const a = std.testing.allocator;
    const cases = [_]struct {
        name: []const u8,
        get: *const fn ([]u8) ?[]const u8,
    }{
        .{ .name = "METACODES_LEAN_KERNEL_PATH", .get = leanKernelPathEnv },
        .{ .name = "METACODES_FORMAL_KERNEL_PATH", .get = formalKernelPathEnv },
        .{ .name = "METACODES_PROJECT_KERNEL_PATH", .get = projectKernelPathEnv },
    };
    var buf1: [std.fs.max_path_bytes]u8 = undefined;
    var buf2: [std.fs.max_path_bytes]u8 = undefined;
    for (cases) |c| {
        const saved = try envOwnedZ(a, c.name);
        defer {
            defer if (saved) |v| a.free(v);
            setEnvUtf8(c.name, saved) catch {};
        }
        try setEnvUtf8(c.name, "");
        try std.testing.expect(c.get(&buf1) == null);
        try setEnvUtf8(c.name, "C:\\Users\\张三\\kernel");
        const first = c.get(&buf1).?;
        try std.testing.expectEqualStrings("C:\\Users\\张三\\kernel", first);
        if (is_windows) {
            try setEnvUtf8(c.name, "C:\\Users\\张三\\other");
            const second = c.get(&buf2).?;
            try std.testing.expectEqualStrings("C:\\Users\\张三\\kernel", first);
            try std.testing.expectEqualStrings("C:\\Users\\张三\\other", second);
        }
        try setEnvUtf8(c.name, null);
        try std.testing.expect(c.get(&buf1) == null);
    }
    const saved_rg = try envOwnedZ(a, "RG_BIN");
    defer {
        defer if (saved_rg) |v| a.free(v);
        setEnvUtf8("RG_BIN", saved_rg) catch {};
    }
    try setEnvUtf8("RG_BIN", "");
    try std.testing.expect(rgBinEnv() == null);
    try setEnvUtf8("RG_BIN", "C:\\Users\\张三\\rg.exe");
    try std.testing.expectEqualStrings("C:\\Users\\张三\\rg.exe", rgBinEnv().?);
    try std.testing.expectEqualStrings("C:\\Users\\张三\\rg.exe", std.mem.span(rgBinEnv().?.ptr));
    try setEnvUtf8("RG_BIN", null);
    try std.testing.expect(rgBinEnv() == null);
}

test "metaskHomeEnv returns UTF-8 for a CJK value and treats empty as unset" {
    const a = std.testing.allocator;
    const saved = try envOwnedZ(a, "METASK_HOME");
    defer {
        defer if (saved) |v| a.free(v);
        setEnvUtf8("METASK_HOME", saved) catch {};
    }
    try setEnvUtf8("METASK_HOME", "");
    try std.testing.expect(metaskHomeEnv() == null);
    const sample = if (is_windows) "C:\\Users\\张三\\.metask" else "/home/张三/.metask";
    try setEnvUtf8("METASK_HOME", sample);
    try std.testing.expectEqualStrings(sample, metaskHomeEnv().?);
    try setEnvUtf8("METASK_HOME", null);
    try std.testing.expect(metaskHomeEnv() == null);
}

test "two-phase env readers return an overlong multi-byte UTF-8 value intact" {
    const a = std.testing.allocator;
    const name = "METACODES_TEST_ENV_OVERLONG";
    const wname = std.unicode.utf8ToUtf16LeStringLiteral(name);
    const expected = "甲乙丙丁-0123456789-" ** 260;

    if (is_windows) {
        const wval = try std.unicode.utf8ToUtf16LeAllocZ(a, expected);
        defer a.free(wval);
        try std.testing.expect(SetEnvironmentVariableW(wname, wval.ptr) != 0);
    } else {
        const val_z = try a.dupeZ(u8, expected);
        defer a.free(val_z);
        try std.testing.expectEqual(@as(c_int, 0), setenv(name, val_z.ptr, 1));
    }
    defer {
        if (is_windows) {
            _ = SetEnvironmentVariableW(wname, null);
        } else {
            _ = unsetenv(name);
        }
    }

    const got_utf8 = (try envUtf8(a, name)) orelse return error.TestUnexpectedResult;
    defer a.free(got_utf8);
    try std.testing.expect(std.mem.eql(u8, got_utf8, expected));

    const got_owned = (try envOwned(a, name)) orelse return error.TestUnexpectedResult;
    defer a.free(got_owned);
    try std.testing.expect(std.mem.eql(u8, got_owned, expected));

    const got_owned_z = (try envOwnedZ(a, name)) orelse return error.TestUnexpectedResult;
    defer a.free(got_owned_z);
    try std.testing.expect(std.mem.eql(u8, got_owned_z, expected));

    try std.testing.expect(envIsSet(name));

    var tiny_buf: [64]u8 = undefined;
    try std.testing.expectEqual(RawEnvValue.too_long, envRaw(name, &tiny_buf));

    const large_buf = try a.alloc(u8, expected.len);
    defer a.free(large_buf);
    switch (envRaw(name, large_buf)) {
        .value => |v| try std.testing.expect(std.mem.eql(u8, v, expected)),
        else => return error.TestUnexpectedResult,
    }
}

test "readWideEnvWith handles overlong UTF-16 and retries when value grows between reads" {
    const a = std.testing.allocator;
    const expected = "中文值-0123456-" ** 100;
    const wide_expected = try std.unicode.utf8ToUtf16LeAlloc(a, expected);
    defer a.free(wide_expected);
    try std.testing.expectEqual(@as(usize, 1200), wide_expected.len);

    const GrowingMock = struct {
        calls: usize = 0,
        final_wide: []const u16,

        fn fetch(self: *@This(), buf: []u16) WideEnvProbe {
            const call = self.calls;
            self.calls += 1;
            if (call == 0) {
                if (buf.len <= 600) return .{ .need = 601 };
                return .failed;
            }
            if (call == 1) {
                if (buf.len < self.final_wide.len + 1) return .{ .need = self.final_wide.len + 1 };
                return .failed;
            }
            if (buf.len < self.final_wide.len + 1) return .{ .need = self.final_wide.len + 1 };
            @memcpy(buf[0..self.final_wide.len], self.final_wide);
            return .{ .read = self.final_wide.len };
        }
    };

    var mock: GrowingMock = .{ .final_wide = wide_expected };
    var small: [WIDE_ENV_FAST_CAP]u16 = undefined;
    const res = try readWideEnvWith(a, &small, null, &mock, GrowingMock.fetch);
    const wide = switch (res) {
        .slice => |s| s,
        else => return error.TestUnexpectedResult,
    };
    defer wide.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), mock.calls);
    try std.testing.expect(wide.owned != null);
    try std.testing.expectEqual(wide_expected.len, wide.data.len);
    const decoded = try std.unicode.utf16LeToUtf8Alloc(a, wide.data);
    defer a.free(decoded);
    try std.testing.expect(std.mem.eql(u8, decoded, expected));

    var bounded_mock: GrowingMock = .{ .final_wide = wide_expected };
    const bounded = try readWideEnvWith(std.testing.failing_allocator, &small, 256, &bounded_mock, GrowingMock.fetch);
    try std.testing.expect(bounded == .too_long);
    try std.testing.expectEqual(@as(usize, 1), bounded_mock.calls);
}

test "setEnvUtf8 rejects invalid names and values and checks unset across PEB and CRT" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidName, setEnvUtf8("", "x"));
    try std.testing.expectError(error.InvalidName, setEnvUtf8("BAD=NAME", "x"));
    try std.testing.expectError(error.InvalidName, setEnvUtf8("BAD\x00NAME", "x"));
    try std.testing.expectError(error.InvalidValue, setEnvUtf8("METACODES_TEST_ENV_NUL", "a\x00b"));
    try std.testing.expect(!unsetEnvChecked(""));
    try std.testing.expect(!unsetEnvChecked("BAD=NAME"));

    const name = "METACODES_TEST_ENV_UNSET_SYNC";
    defer setEnvUtf8(name, null) catch {};
    try setEnvUtf8(name, "中文-值");
    try std.testing.expect(envIsSet(name));
    try std.testing.expect(unsetEnvChecked(name));
    try std.testing.expect(!envIsPresent(name));
    try std.testing.expect((try envUtf8(a, name)) == null);
    if (is_windows) try std.testing.expect(std.c.getenv(name) == null);

    setEnv(name, "crt-value");
    try std.testing.expect(envIsPresent(name));
    if (is_windows) try std.testing.expect(std.c.getenv(name) != null);
    try setEnvUtf8(name, null);
    try std.testing.expect(!envIsPresent(name));
    try std.testing.expect((try envUtf8(a, name)) == null);
    if (is_windows) try std.testing.expect(std.c.getenv(name) == null);

    setEnv(name, "crt-value-2");
    if (is_windows) try std.testing.expect(std.c.getenv(name) != null);
    try std.testing.expect(unsetEnvChecked(name));
    try std.testing.expect(!envIsPresent(name));
    if (is_windows) try std.testing.expect(std.c.getenv(name) == null);

    try std.testing.expect(unsetEnvChecked(name));
    try setEnvUtf8(name, null);

    try setEnvUtf8(name, "");
    try std.testing.expect(envIsPresent(name));
    try std.testing.expect(!envIsSet(name));
    const empty = (try envUtf8(a, name)) orelse return error.TestUnexpectedResult;
    defer a.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expect(unsetEnvChecked(name));
    try std.testing.expect(!envIsPresent(name));
    if (is_windows) try std.testing.expect(std.c.getenv(name) == null);
}

test "setEnvUtf8Alloc: round-trips values longer than 1023 bytes and clears on null" {
    const a = std.testing.allocator;
    const name = "METACODES_TEST_ENV_ALLOC_LONG";
    defer setEnvUtf8Alloc(a, name, null) catch {};
    const long_val = "A" ** 2500;
    try std.testing.expectError(error.ValueTooLong, setEnvUtf8(name, long_val));
    try setEnvUtf8Alloc(a, name, long_val);
    const got = (try envOwned(a, name)) orelse return error.TestUnexpectedResult;
    defer a.free(got);
    try std.testing.expectEqualStrings(long_val, got);
    try setEnvUtf8Alloc(a, name, null);
    try std.testing.expect((try envOwned(a, name)) == null);
    try std.testing.expectError(error.InvalidName, setEnvUtf8Alloc(a, "", "x"));
    try std.testing.expectError(error.InvalidName, setEnvUtf8Alloc(a, "BAD=NAME", "x"));
    try std.testing.expectError(error.InvalidName, setEnvUtf8Alloc(a, "BAD\x00NAME", "x"));
    try std.testing.expectError(error.InvalidValue, setEnvUtf8Alloc(a, name, "a\x00b"));
}
