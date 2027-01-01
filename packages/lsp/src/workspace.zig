//! LSP workspace 门(对齐 hermes workspace.py):git worktree 检测 + per-server nearest_root。
//!
//! **门策略**:cwd 不在 git 仓 → 整个 LSP 子系统不启动(hermes 模式,避免在临时目录/无项目上下文
//! 里瞎跑 language server)。找 workspace root = 从 start 向上 walk ≤64 层找 `.git`(文件**或**目录
//! ——worktree 的 .git 是文件)。路径规范化**不解析 symlink**(保守,避免跨 symlink 误判归属)。
const std = @import("std");
const pfs = @import("platform").fs;
const util_path = @import("metacodes-base").util.path;

pub const PathStyle = util_path.PathStyle;
pub const ExistsProbe = *const fn (ctx: ?*anyopaque, path_z: [*:0]const u8) bool;

fn realExistsProbe(_: ?*anyopaque, path_z: [*:0]const u8) bool {
    return exists(path_z);
}

pub fn findGitWorktreeWith(
    style: PathStyle,
    probe: ExistsProbe,
    probe_ctx: ?*anyopaque,
    start: []const u8,
    out_buf: []u8,
) ?[]const u8 {
    var fold_buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir = util_path.foldPathLexicalFor(style, start, &fold_buf) orelse return null;
    var level: usize = 0;
    while (level < MAX_WALK) : (level += 1) {
        var gbuf: [std.fs.max_path_bytes + 8]u8 = undefined;
        const gpath = util_path.joinChildFor(style, dir, ".git", &gbuf) orelse return null;
        if (probe(probe_ctx, gpath.ptr)) {
            if (dir.len > out_buf.len) return null;
            @memcpy(out_buf[0..dir.len], dir);
            return out_buf[0..dir.len];
        }
        dir = util_path.dirnameFor(style, dir) orelse break;
    }
    return null;
}

pub fn resolveWorkspaceForFileWith(
    style: PathStyle,
    probe: ExistsProbe,
    probe_ctx: ?*anyopaque,
    file_path: []const u8,
    cwd: ?[]const u8,
    out_buf: []u8,
) Resolved {
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const folded_file = util_path.foldPathLexicalFor(style, file_path, &file_buf) orelse
        return .{ .root = null, .gated_in = false };
    if (cwd) |c| {
        var cwd_git_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (findGitWorktreeWith(style, probe, probe_ctx, c, &cwd_git_buf)) |cwd_root| {
            if (isInsideWorkspaceFor(style, folded_file, cwd_root)) {
                if (cwd_root.len <= out_buf.len) {
                    @memcpy(out_buf[0..cwd_root.len], cwd_root);
                    return .{ .root = out_buf[0..cwd_root.len], .gated_in = true };
                }
            }
        }
    }
    if (findGitWorktreeWith(style, probe, probe_ctx, util_path.dirnameFor(style, folded_file) orelse folded_file, out_buf)) |root| {
        if (isInsideWorkspaceFor(style, folded_file, root)) {
            return .{ .root = root, .gated_in = true };
        }
    }
    return .{ .root = null, .gated_in = false };
}

pub fn isInsideWorkspaceFor(style: PathStyle, path: []const u8, root: []const u8) bool {
    return util_path.isWithinFor(style, path, root);
}

pub fn nearestRootWith(
    style: PathStyle,
    probe: ExistsProbe,
    probe_ctx: ?*anyopaque,
    start: []const u8,
    markers: []const []const u8,
    excludes: []const []const u8,
    ceiling: ?[]const u8,
    out_buf: []u8,
) ?[]const u8 {
    var fold_buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir = util_path.foldPathLexicalFor(style, start, &fold_buf) orelse return null;
    var level: usize = 0;
    while (level < MAX_WALK) : (level += 1) {
        for (excludes) |ex| {
            var buf: [std.fs.max_path_bytes + 8]u8 = undefined;
            const p = util_path.joinChildFor(style, dir, ex, &buf) orelse continue;
            if (probe(probe_ctx, p.ptr)) return null;
        }
        for (markers) |mk| {
            var buf: [std.fs.max_path_bytes + 8]u8 = undefined;
            const p = util_path.joinChildFor(style, dir, mk, &buf) orelse continue;
            if (probe(probe_ctx, p.ptr)) {
                if (dir.len <= out_buf.len) {
                    @memcpy(out_buf[0..dir.len], dir);
                    return out_buf[0..dir.len];
                }
                return null;
            }
        }
        if (ceiling) |c| {
            if (util_path.samePathFor(style, dir, c)) break;
        }
        dir = util_path.dirnameFor(style, dir) orelse break;
    }
    return null;
}

const MAX_WALK = 64;

/// 文件/目录是否存在(F_OK)。path 须 null 结尾。
fn exists(path_z: [*:0]const u8) bool {
    return pfs.exists(path_z); // 宽字符(#121):CJK 项目目录下窄字符 access 找不到 .git
}

pub fn findGitWorktree(start: []const u8, out_buf: []u8) ?[]const u8 {
    return findGitWorktreeWith(util_path.host_style, realExistsProbe, null, start, out_buf);
}

pub const Resolved = struct { root: ?[]const u8, gated_in: bool };

pub fn resolveWorkspaceForFile(file_path: []const u8, cwd: ?[]const u8, out_buf: []u8) Resolved {
    return resolveWorkspaceForFileWith(util_path.host_style, realExistsProbe, null, file_path, cwd, out_buf);
}

pub fn isInsideWorkspace(path: []const u8, root: []const u8) bool {
    return isInsideWorkspaceFor(util_path.host_style, path, root);
}

pub fn nearestRoot(
    start: []const u8,
    markers: []const []const u8,
    excludes: []const []const u8,
    ceiling: ?[]const u8,
    out_buf: []u8,
) ?[]const u8 {
    return nearestRootWith(util_path.host_style, realExistsProbe, null, start, markers, excludes, ceiling, out_buf);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "isInsideWorkspace: 边界正确(不误配前缀)" {
    try testing.expect(isInsideWorkspace("/proj/src/x.zig", "/proj"));
    try testing.expect(isInsideWorkspace("/proj", "/proj"));
    try testing.expect(isInsideWorkspace("/proj/a", "/proj/"));
    try testing.expect(!isInsideWorkspace("/project/x", "/proj")); // /project 不属于 /proj
    try testing.expect(!isInsideWorkspace("/other/x", "/proj"));
    try testing.expect(isInsideWorkspace("/anything", "/")); // root 含一切
}

fn mkd(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return;
    _ = pfs.mkdir(z.ptr, 0o755);
}
fn touch(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return;
    const fd = pfs.open(z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fd >= 0) _ = pfs.close(fd);
}

test "findGitWorktree + nearestRoot: 真临时目录树(std.c FS)" {
    const a = testing.allocator;
    // 建 /tmp/cc_ws_test_<pid>/repo/{.git, pkg/sub, pkg/package.json}
    var base_buf: [512]u8 = undefined;
    const base = try a.dupe(u8, @import("metacodes-base").util.fs.testing.perPidDir(&base_buf, "cc-zig-ws-test"));
    defer a.free(base);
    const repo = try std.fmt.allocPrint(a, "{s}/repo", .{base});
    defer a.free(repo);
    const pkg = try std.fmt.allocPrint(a, "{s}/pkg", .{repo});
    defer a.free(pkg);
    const sub = try std.fmt.allocPrint(a, "{s}/sub", .{pkg});
    defer a.free(sub);
    const gitdir = try std.fmt.allocPrint(a, "{s}/.git", .{repo});
    defer a.free(gitdir);
    mkd(base);
    mkd(repo);
    mkd(gitdir);
    mkd(pkg);
    mkd(sub);
    const pkgjson = try std.fmt.allocPrint(a, "{s}/package.json", .{pkg});
    defer a.free(pkgjson);
    touch(pkgjson);

    // findGitWorktree(sub) → repo
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const found = findGitWorktree(sub, &buf);
    try testing.expect(found != null);
    try testing.expectEqualStrings(repo, found.?);

    // nearestRoot(sub, ["package.json"], [], repo) → pkg
    var buf2: [std.fs.max_path_bytes]u8 = undefined;
    const nr = nearestRoot(sub, &.{"package.json"}, &.{}, repo, &buf2);
    try testing.expect(nr != null);
    try testing.expectEqualStrings(pkg, nr.?);

    // exclude 命中 → null(pkg 下放 deno.json 当 exclude)
    const deno = try std.fmt.allocPrint(a, "{s}/deno.json", .{pkg});
    defer a.free(deno);
    touch(deno);
    var buf3: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expect(nearestRoot(sub, &.{"package.json"}, &.{"deno.json"}, repo, &buf3) == null);
    // /tmp 测试目录留存无碍(临时);不做递归清理(std.c 递归 rmdir 繁琐)。
}

test "resolveWorkspaceForFile: 无 git → root=null,gated_in=false" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    // /tmp 通常不在 git 仓(若在则此测试跳过语义)——用一个几乎不可能在 git 的路径。
    const r = resolveWorkspaceForFile("/nonexistent_xyz/file.py", "/nonexistent_xyz", &buf);
    try testing.expect(r.root == null);
    try testing.expect(!r.gated_in);
}

const FakeWalkFs = struct {
    existing: []const []const u8,
    probed: std.ArrayList([]u8),
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator, existing: []const []const u8) FakeWalkFs {
        return .{ .existing = existing, .probed = .empty, .allocator = allocator };
    }

    fn deinit(self: *FakeWalkFs) void {
        for (self.probed.items) |p| self.allocator.free(p);
        self.probed.deinit(self.allocator);
    }

    fn probe(ctx: ?*anyopaque, path_z: [*:0]const u8) bool {
        const self: *FakeWalkFs = @ptrCast(@alignCast(ctx orelse return false));
        const path = std.mem.span(path_z);
        if (self.allocator.dupe(u8, path)) |owned| {
            self.probed.append(self.allocator, owned) catch self.allocator.free(owned);
        } else |_| {}
        for (self.existing) |item| {
            if (std.ascii.eqlIgnoreCase(item, path)) return true;
        }
        return false;
    }
};

test "isInsideWorkspaceFor: Windows drive, case, mixed slashes, and boundaries" {
    try testing.expect(isInsideWorkspaceFor(.windows, "C:\\proj\\src\\a.zig", "C:\\proj"));
    try testing.expect(isInsideWorkspaceFor(.windows, "C:/proj\\src/a.zig", "C:\\proj"));
    try testing.expect(isInsideWorkspaceFor(.windows, "c:\\PROJ\\src\\a.zig", "C:\\proj"));
    try testing.expect(isInsideWorkspaceFor(.windows, "C:\\a.zig", "C:\\"));
    try testing.expect(isInsideWorkspaceFor(.windows, "C:\\", "C:\\"));
    try testing.expect(!isInsideWorkspaceFor(.windows, "C:\\project\\a.zig", "C:\\proj"));
    try testing.expect(!isInsideWorkspaceFor(.windows, "D:\\proj\\a.zig", "C:\\proj"));
    try testing.expect(!isInsideWorkspaceFor(.windows, "C:\\proj\\Ä\\a.zig", "C:\\proj\\ä"));
    try testing.expect(isInsideWorkspaceFor(.windows, "C:\\proj\\中\\a.zig", "c:/PROJ/中"));
}

test "isInsideWorkspaceFor: Windows UNC share root and verbatim prefix alignment" {
    try testing.expect(isInsideWorkspaceFor(.windows, "\\\\srv\\share\\proj\\a.zig", "\\\\srv\\share"));
    try testing.expect(isInsideWorkspaceFor(.windows, "//SRV/Share/proj/a.zig", "\\\\srv\\share\\"));
    try testing.expect(!isInsideWorkspaceFor(.windows, "\\\\srv\\share2\\a.zig", "\\\\srv\\share"));
    try testing.expect(isInsideWorkspaceFor(.windows, "\\\\?\\C:\\proj\\a.zig", "C:\\proj"));
    try testing.expect(isInsideWorkspaceFor(.windows, "C:\\proj\\a.zig", "\\\\?\\C:\\proj"));
    try testing.expect(isInsideWorkspaceFor(.windows, "//?/c:/proj/a.zig", "C:\\proj"));
    try testing.expect(isInsideWorkspaceFor(.windows, "\\\\?\\UNC\\srv\\share\\proj\\a.zig", "\\\\srv\\share"));
    try testing.expect(isInsideWorkspaceFor(.windows, "\\\\srv\\share\\proj\\a.zig", "\\\\?\\UNC\\SRV\\Share"));
    try testing.expect(!isInsideWorkspaceFor(.windows, "\\\\srv\\share\\a.zig", "\\\\srv"));
}

test "findGitWorktreeWith: Windows drive root, UNC share root, and verbatim prefix stop safely" {
    const a = testing.allocator;
    var buf: [512]u8 = undefined;

    var fs1 = FakeWalkFs.init(a, &.{"C:\\MyProj\\.git"});
    defer fs1.deinit();
    const found1 = findGitWorktreeWith(.windows, FakeWalkFs.probe, &fs1, "C:\\MyProj\\Sub\\Leaf", &buf) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("C:\\MyProj", found1);

    var fs2 = FakeWalkFs.init(a, &.{});
    defer fs2.deinit();
    try testing.expect(findGitWorktreeWith(.windows, FakeWalkFs.probe, &fs2, "C:\\a\\b", &buf) == null);
    try testing.expectEqual(@as(usize, 3), fs2.probed.items.len);
    try testing.expectEqualStrings("C:\\a\\b\\.git", fs2.probed.items[0]);
    try testing.expectEqualStrings("C:\\a\\.git", fs2.probed.items[1]);
    try testing.expectEqualStrings("C:\\.git", fs2.probed.items[2]);

    var fs3 = FakeWalkFs.init(a, &.{});
    defer fs3.deinit();
    try testing.expect(findGitWorktreeWith(.windows, FakeWalkFs.probe, &fs3, "\\\\srv\\share\\sub", &buf) == null);
    try testing.expectEqual(@as(usize, 2), fs3.probed.items.len);
    try testing.expectEqualStrings("\\\\srv\\share\\sub\\.git", fs3.probed.items[0]);
    try testing.expectEqualStrings("\\\\srv\\share\\.git", fs3.probed.items[1]);

    var fs4 = FakeWalkFs.init(a, &.{});
    defer fs4.deinit();
    try testing.expect(findGitWorktreeWith(.windows, FakeWalkFs.probe, &fs4, "\\\\?\\C:\\sub", &buf) == null);
    try testing.expectEqual(@as(usize, 2), fs4.probed.items.len);
    try testing.expectEqualStrings("\\\\?\\C:\\sub\\.git", fs4.probed.items[0]);
    try testing.expectEqualStrings("\\\\?\\C:\\.git", fs4.probed.items[1]);

    var fs5 = FakeWalkFs.init(a, &.{});
    defer fs5.deinit();
    try testing.expect(findGitWorktreeWith(.windows, FakeWalkFs.probe, &fs5, "\\\\?\\UNC\\srv\\share\\sub", &buf) == null);
    try testing.expectEqual(@as(usize, 2), fs5.probed.items.len);
    try testing.expectEqualStrings("\\\\?\\UNC\\srv\\share\\sub\\.git", fs5.probed.items[0]);
    try testing.expectEqualStrings("\\\\?\\UNC\\srv\\share\\.git", fs5.probed.items[1]);
}

test "nearestRootWith: Windows ceiling matches across case, mixed slashes, and verbatim prefix" {
    const a = testing.allocator;
    var buf: [512]u8 = undefined;

    var fs1 = FakeWalkFs.init(a, &.{"C:\\package.json"});
    defer fs1.deinit();
    try testing.expect(nearestRootWith(.windows, FakeWalkFs.probe, &fs1, "C:/Proj\\src\\sub", &.{"package.json"}, &.{}, "\\\\?\\c:\\proj", &buf) == null);

    var fs2 = FakeWalkFs.init(a, &.{"C:/Proj\\pkg\\package.json"});
    defer fs2.deinit();
    const found = nearestRootWith(.windows, FakeWalkFs.probe, &fs2, "C:/Proj\\pkg\\src", &.{"package.json"}, &.{}, "\\\\?\\c:\\proj", &buf) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("C:/Proj\\pkg", found);
}

test "resolveWorkspaceForFileWith: Windows mixed-slash file inside backslash cwd worktree" {
    const a = testing.allocator;
    var buf: [512]u8 = undefined;
    var fs = FakeWalkFs.init(a, &.{"C:\\MyProj\\.git"});
    defer fs.deinit();
    const res = resolveWorkspaceForFileWith(.windows, FakeWalkFs.probe, &fs, "C:/MyProj/src/main.zig", "C:\\MyProj\\src", &buf);
    try testing.expect(res.gated_in);
    try testing.expectEqualStrings("C:\\MyProj", res.root orelse return error.TestUnexpectedResult);
}

test "resolveWorkspaceForFileWith: dotdot escape cannot fall back into repo on POSIX (intentional POSIX change) or Windows" {
    const a = testing.allocator;
    var buf: [512]u8 = undefined;

    var win_fs = FakeWalkFs.init(a, &.{"C:\\Repo\\.git"});
    defer win_fs.deinit();
    const win_escape = resolveWorkspaceForFileWith(.windows, FakeWalkFs.probe, &win_fs, "C:\\Repo\\..\\outside\\a.zig", "C:\\Repo", &buf);
    try testing.expect(!win_escape.gated_in);
    try testing.expect(win_escape.root == null);

    const win_verb_escape = resolveWorkspaceForFileWith(.windows, FakeWalkFs.probe, &win_fs, "\\\\?\\C:\\Repo\\..\\outside\\a.zig", "C:\\Repo", &buf);
    try testing.expect(!win_verb_escape.gated_in);

    const win_inside = resolveWorkspaceForFileWith(.windows, FakeWalkFs.probe, &win_fs, "C:\\Repo\\a\\..\\b.zig", "C:\\Repo", &buf);
    try testing.expect(win_inside.gated_in);
    try testing.expectEqualStrings("C:\\Repo", win_inside.root orelse return error.TestUnexpectedResult);

    const win_drive_rel = resolveWorkspaceForFileWith(.windows, FakeWalkFs.probe, &win_fs, "C:foo\\a.zig", "C:\\Repo", &buf);
    try testing.expect(!win_drive_rel.gated_in);

    var posix_fs = FakeWalkFs.init(a, &.{"/repo/.git"});
    defer posix_fs.deinit();
    const posix_escape = resolveWorkspaceForFileWith(.posix, FakeWalkFs.probe, &posix_fs, "/repo/../outside/a.zig", "/repo", &buf);
    try testing.expect(!posix_escape.gated_in);
    try testing.expect(posix_escape.root == null);

    const posix_inside = resolveWorkspaceForFileWith(.posix, FakeWalkFs.probe, &posix_fs, "/repo/a/../b.zig", "/repo", &buf);
    try testing.expect(posix_inside.gated_in);
    try testing.expectEqualStrings("/repo", posix_inside.root orelse return error.TestUnexpectedResult);
}
