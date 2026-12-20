const std = @import("std");
const builtin = @import("builtin");

pub const names = [_][]const u8{ "metacodes", "metacodes-runner" };

pub fn isProductExecutable(path: []const u8) bool {
    const windows = builtin.os.tag == .windows;
    const base = if (windows) std.fs.path.basenameWindows(path) else std.fs.path.basenamePosix(path);
    const stem = if (windows and base.len > 4 and std.ascii.eqlIgnoreCase(base[base.len - 4 ..], ".exe")) base[0 .. base.len - 4] else base;
    for (names) |name| {
        if (if (windows) std.ascii.eqlIgnoreCase(stem, name) else std.mem.eql(u8, stem, name)) return true;
    }
    return false;
}

pub fn isOldExecutableName(name: []const u8) bool {
    if (!std.mem.endsWith(u8, name, ".old")) return false;
    for (names) |stem| {
        if (std.mem.startsWith(u8, name, stem) and std.mem.startsWith(u8, name[stem.len..], ".exe.")) return true;
    }
    return false;
}

test "only metacodes and metacodes-runner are this product's executables" {
    try std.testing.expect(isProductExecutable("/opt/metacodes/bin/metacodes"));
    try std.testing.expect(isProductExecutable("/opt/metacodes/bin/metacodes-runner"));
    try std.testing.expect(!isProductExecutable("/work/.zig-cache/o/0123/cc-test"));
    try std.testing.expect(!isProductExecutable("/opt/metacodes/bin/metacodes-runner.old"));
    try std.testing.expect(!isProductExecutable("/opt/metacodes/bin/metacodes-debug"));
    if (builtin.os.tag == .windows) {
        try std.testing.expect(isProductExecutable("C:\\Programs\\metacodes\\bin\\METACODES-RUNNER.EXE"));
        try std.testing.expect(!isProductExecutable("C:\\work\\cc-test.exe"));
    }
}
