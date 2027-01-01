const std = @import("std");
const host_windows = @import("builtin").os.tag == .windows;

const git_repository_keys = [_][]const u8{
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_COMMON_DIR",
};

pub fn scrubTestGitMap(arena: std.mem.Allocator, io: std.Io, env: *std.process.Environ.Map) !void {
    const path = env.get("PATH") orelse "";
    const shim = env.get("METAFS_GIT_SHIM_DIR");
    const git = env.get("METAFS_GIT_SHIM_REAL_GIT");
    const real_dir = if (git) |exe| realGitDirectory(io, exe) else null;
    const clean = try testGitPath(arena, host_windows, path, shim, real_dir);
    if (!std.mem.eql(u8, path, clean)) try env.put("PATH", clean);

    for (git_repository_keys) |key| _ = env.swapRemove(key);
    var i = env.count();
    while (i > 0) {
        i -= 1;
        const key = env.keys()[i];
        const prefix = "METAFS_GIT_SHIM_";
        const is_shim = if (host_windows) std.ascii.startsWithIgnoreCase(key, prefix) else std.mem.startsWith(u8, key, prefix);
        if (is_shim) _ = env.swapRemove(key);
    }
}

fn realGitDirectory(io: std.Io, exe: []const u8) ?[]const u8 {
    if (!std.fs.path.isAbsolute(exe) or std.mem.indexOfScalar(u8, exe, std.fs.path.delimiter) != null) return null;
    const name = std.fs.path.basename(exe);
    if (host_windows) {
        if (!std.ascii.eqlIgnoreCase(name, "git.exe")) return null;
    } else {
        if (!std.mem.eql(u8, name, "git")) return null;
        std.Io.Dir.accessAbsolute(io, exe, .{ .execute = true }) catch return null;
    }
    const stat = std.Io.Dir.cwd().statFile(io, exe, .{}) catch return null;
    return if (stat.kind == .file) std.fs.path.dirname(exe) else null;
}

fn gitPathKey(arena: std.mem.Allocator, comptime win: bool, raw: []const u8) ![]const u8 {
    const dir = if (win) std.mem.trim(u8, raw, "\"") else raw;
    const trimmed = std.mem.trimEnd(u8, dir, if (win) "/\\" else "/");
    if (trimmed.len == 0) return dir;
    if (!win) return trimmed;
    const key = try std.ascii.allocLowerString(arena, trimmed);
    for (key) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    }
    return key;
}

fn isGitShimDir(dir: []const u8, shim: []const u8) bool {
    return (shim.len != 0 and std.mem.eql(u8, dir, shim)) or
        std.mem.indexOf(u8, dir, "/.metafs/shims") != null or
        std.mem.indexOf(u8, dir, "\\.metafs\\shims") != null;
}

fn testGitPath(arena: std.mem.Allocator, comptime win: bool, path: []const u8, shim: ?[]const u8, real_dir: ?[]const u8) ![]const u8 {
    if (shim == null and real_dir == null and std.ascii.findIgnoreCase(path, ".metafs") == null) return path;
    const delimiter = if (win) std.fs.path.delimiter_windows else std.fs.path.delimiter_posix;
    const shim_key = try gitPathKey(arena, win, shim orelse "");
    const real_key = try gitPathKey(arena, win, real_dir orelse "");
    var missing_dir = if (isGitShimDir(real_key, shim_key)) null else real_dir;
    if (path.len == 0) return missing_dir orelse "";

    var dirs: std.ArrayList([]const u8) = .empty;
    var entries = std.mem.splitScalar(u8, path, delimiter);
    while (entries.next()) |entry| {
        const key = try gitPathKey(arena, win, entry);
        if (isGitShimDir(key, shim_key)) continue;
        if (std.mem.eql(u8, key, real_key)) missing_dir = null;
        try dirs.append(arena, entry);
    }
    if (missing_dir) |dir| try dirs.append(arena, dir);
    return std.mem.join(arena, &.{delimiter}, dirs.items);
}

test "keep unrelated environment and path entries but remove Git repository and shim state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(arena.allocator());
    for (git_repository_keys) |key| try env.put(key, "external");
    try env.put("METAFS_GIT_SHIM_DIR", "/readonly");
    try env.put("METAFS_GIT_SHIM_REAL_GIT", "/missing/git");
    try env.put("METAFS_GIT_SHIM_EXTRA", "external");
    try env.put("GIT_AUTHOR_NAME", "tester");
    try env.put("HOME", "/home/test");
    try env.put("PATH", if (host_windows) "/bin;/readonly;/tools" else "/bin:/readonly:/tools");
    try scrubTestGitMap(arena.allocator(), std.testing.io, &env);
    try std.testing.expectEqual(3, env.count());
    try std.testing.expectEqualStrings("tester", env.get("GIT_AUTHOR_NAME").?);
    try std.testing.expectEqualStrings("/home/test", env.get("HOME").?);
    try std.testing.expectEqualStrings(if (host_windows) "/bin;/tools" else "/bin:/tools", env.get("PATH").?);
}

test "filter both shim spellings and append only a missing non-shim Git directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/one::/two:/git", try testGitPath(a, false, "/one::/ws/.metafs/shims/sub:/two:\\.metafs\\shims", null, "/git"));
    try std.testing.expectEqualStrings("/bin", try testGitPath(a, false, "/bin:/custom/", "/custom", "/custom"));
    try std.testing.expectEqualStrings("/git", try testGitPath(a, false, "", null, "/git"));
    try std.testing.expectEqualStrings("C:\\Git\\cmd;D:\\tools", try testGitPath(a, true, "C:\\Git\\cmd;D:\\tools;C:\\.MetaFS\\shims;\"D:\\SHIM\\\"", "d:/shim", "c:/git/cmd/"));
}
