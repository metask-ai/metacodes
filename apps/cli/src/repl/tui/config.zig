//! <state_root>/config.json 的 TUI 相关读写。
//!
//! 现在管 3 个字段:
//! - `theme`("auto"/"dark"/"light"/"mono"):启动时 session_theme 调 loadTheme(state_root),返回 ?Variant,
//!   null = 文件不存在/无 theme 字段;/theme 命令调 saveTheme(state_root, variant),原子读改写
//!   (保留其他字段)。
//! - `startupAnimation`(bool,缺省开):REPL 启动 banner 前读 loadStartupAnimation,只读不写。
//! - `mouse`(bool,缺省关):启动时 copy_select 读 loadMouse,true 才开鼠标上报,只读不写。
//!
//! 容错:文件不存在 → 写时自建;JSON 解析失败 → 读返 null / 写直接覆盖为 {"theme":"X"}。

const std = @import("std");
const pfs = @import("platform").fs;
const theme_mod = @import("theme.zig");
const theme_config = @import("../../app/theme_config.zig");

pub const loadTheme = theme_config.loadTheme;
pub const saveTheme = theme_config.saveTheme;
const loadObject = theme_config.loadObject;

/// 读 `startupAnimation`。null = 文件/字段不存在或不是 bool(调用方按默认开处理)。
pub fn loadStartupAnimation(alloc: std.mem.Allocator, state_root: []const u8) ?bool {
    var parsed = loadObject(alloc, state_root) orelse return null;
    defer parsed.deinit();
    const v = parsed.value.object.get("startupAnimation") orelse return null;
    return if (v == .bool) v.bool else null;
}

pub fn loadMouse(alloc: std.mem.Allocator, state_root: []const u8) ?bool {
    var parsed = loadObject(alloc, state_root) orelse return null;
    defer parsed.deinit();
    const v = parsed.value.object.get("mouse") orelse return null;
    return if (v == .bool) v.bool else null;
}

fn writeFile(path: []const u8, bytes: []const u8) !void {
    var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len + 1 > pbuf.len) return error.PathTooLong;
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    const fd = pfs.open(@ptrCast(&pbuf), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.WriteFailed;
    defer _ = pfs.close(fd);

    var written: usize = 0;
    while (written < bytes.len) {
        const n = pfs.write(fd, bytes[written..][0 .. bytes.len - written]); // no EINTR: regular file
        if (n < 0) return error.WriteFailed;
        if (n == 0) break;
        written += @intCast(n);
    }
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "loadMouse: unset is null, a bool is read, anything else counts as unset, and /theme keeps it" {
    var dir_buf: [512]u8 = undefined;
    const dir = @import("metacodes-base").util.fs.testing.perPidDir(&dir_buf, "cc-zig-mouse");
    _ = pfs.mkdir(dir.ptr, 0o755);
    var path_buf: [256]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/config.json", .{dir}) catch unreachable;
    defer {
        var p1_buf: [256]u8 = undefined;
        const p1 = std.fmt.bufPrint(&p1_buf, "{s}\x00", .{path}) catch unreachable;
        pfs.unlinkPath(@ptrCast(p1.ptr)) catch {};
        _ = pfs.rmdir(dir.ptr);
    }

    try testing.expect(loadMouse(testing.allocator, dir) == null);
    try writeFile(path, "{\"mouse\":false}");
    try testing.expectEqual(@as(?bool, false), loadMouse(testing.allocator, dir));
    try saveTheme(testing.allocator, dir, .light);
    try testing.expectEqual(@as(?bool, false), loadMouse(testing.allocator, dir));
    try writeFile(path, "{\"mouse\":true}");
    try testing.expectEqual(@as(?bool, true), loadMouse(testing.allocator, dir));
    try writeFile(path, "{\"mouse\":\"off\"}");
    try testing.expect(loadMouse(testing.allocator, dir) == null);
}

test "loadStartupAnimation: 缺省 null、读 bool、非 bool 视为未设、/theme 写回不丢字段" {
    var dir_buf: [512]u8 = undefined;
    const dir = @import("metacodes-base").util.fs.testing.perPidDir(&dir_buf, "cc-zig-anim");
    _ = pfs.mkdir(dir.ptr, 0o755);
    var path_buf: [256]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/config.json", .{dir}) catch unreachable;
    defer {
        var p1_buf: [256]u8 = undefined;
        const p1 = std.fmt.bufPrint(&p1_buf, "{s}\x00", .{path}) catch unreachable;
        pfs.unlinkPath(@ptrCast(p1.ptr)) catch {};
        _ = pfs.rmdir(dir.ptr);
    }

    try testing.expect(loadStartupAnimation(testing.allocator, dir) == null);

    try writeFile(path, "{\"startupAnimation\":false}");
    try testing.expectEqual(@as(?bool, false), loadStartupAnimation(testing.allocator, dir));

    // /theme rewrites the file; the animation choice must survive it.
    try saveTheme(testing.allocator, dir, .light);
    try testing.expectEqual(@as(?bool, false), loadStartupAnimation(testing.allocator, dir));
    try testing.expectEqual(theme_mod.Variant.light, loadTheme(testing.allocator, dir).?);

    try writeFile(path, "{\"startupAnimation\":\"no\"}");
    try testing.expect(loadStartupAnimation(testing.allocator, dir) == null);

    try writeFile(path, "[true]");
    try testing.expect(loadStartupAnimation(testing.allocator, dir) == null);
}
