const std = @import("std");
const builtin = @import("builtin");

pub const names = [_][]const u8{ "metacodes", "metacodes-runner" };
pub const old_names = [_][]const u8{ "metacodes", "metacodes-runner", "metacodes-tui" };

pub fn isProductExecutable(path: []const u8) bool {
    const windows = builtin.os.tag == .windows;
    const base = if (windows) std.fs.path.basenameWindows(path) else std.fs.path.basenamePosix(path);
    const stem = if (windows and base.len > 4 and std.ascii.eqlIgnoreCase(base[base.len - 4 ..], ".exe")) base[0 .. base.len - 4] else base;
    for (names) |name| {
        if (if (windows) std.ascii.eqlIgnoreCase(stem, name) else std.mem.eql(u8, stem, name)) return true;
    }
    return false;
}

fn isAsciiDigits(slice: []const u8) bool {
    if (slice.len == 0) return false;
    for (slice) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn isOldNumericSuffix(slice: []const u8) bool {
    if (slice.len == 0) return false;
    var segments = std.mem.splitScalar(u8, slice, '.');
    var count: usize = 0;
    while (segments.next()) |seg| {
        if (!isAsciiDigits(seg)) return false;
        count += 1;
        if (count > 2) return false;
    }
    return count >= 1;
}

pub fn isOldExecutableName(name: []const u8) bool {
    if (!std.mem.endsWith(u8, name, ".old")) return false;
    const without_old = name[0 .. name.len - ".old".len];
    for (old_names) |stem| {
        if (!std.mem.startsWith(u8, without_old, stem)) continue;
        const after_stem = without_old[stem.len..];
        if (!std.mem.startsWith(u8, after_stem, ".exe.")) continue;
        return isOldNumericSuffix(after_stem[".exe.".len..]);
    }
    return false;
}

test "only metacodes and metacodes-runner are this product's executables" {
    try std.testing.expect(isProductExecutable("/opt/metacodes/bin/metacodes"));
    try std.testing.expect(isProductExecutable("/opt/metacodes/bin/metacodes-runner"));
    try std.testing.expect(!isProductExecutable("/work/.zig-cache/o/0123/cc-test"));
    try std.testing.expect(!isProductExecutable("/opt/metacodes/bin/metacodes-runner.old"));
    try std.testing.expect(!isProductExecutable("/opt/metacodes/bin/metacodes-debug"));
    try std.testing.expect(!isProductExecutable("/opt/metacodes/bin/metacodes-tui"));
    if (builtin.os.tag == .windows) {
        try std.testing.expect(isProductExecutable("C:\\Programs\\metacodes\\bin\\METACODES-RUNNER.EXE"));
        try std.testing.expect(!isProductExecutable("C:\\work\\cc-test.exe"));
    }
}

test "isOldExecutableName accepts only pid and pid.attempt numeric suffixes" {
    try std.testing.expect(isOldExecutableName("metacodes.exe.1234.old"));
    try std.testing.expect(isOldExecutableName("metacodes-runner.exe.1234.old"));
    try std.testing.expect(isOldExecutableName("metacodes.exe.1234.0.old"));
    try std.testing.expect(isOldExecutableName("metacodes-runner.exe.1234.1.old"));
    try std.testing.expect(isOldExecutableName("metacodes-runner.exe.4242.64.old"));
    try std.testing.expect(isOldExecutableName("metacodes-tui.exe.1234.old"));
    try std.testing.expect(isOldExecutableName("metacodes-tui.exe.1234.1.old"));
    try std.testing.expect(!isOldExecutableName("metacodes.exe.old"));
    try std.testing.expect(!isOldExecutableName("metacodes-runner.exe.old"));
    try std.testing.expect(!isOldExecutableName("metacodes-tui.exe.old"));
    try std.testing.expect(!isOldExecutableName("metacodes-tui.exe.abc.old"));
    try std.testing.expect(!isOldExecutableName("metacodes.exe..old"));
    try std.testing.expect(!isOldExecutableName("metacodes.exe.123..old"));
    try std.testing.expect(!isOldExecutableName("metacodes.exe..123.old"));
    try std.testing.expect(!isOldExecutableName("metacodes.exe.abc.old"));
    try std.testing.expect(!isOldExecutableName("metacodes.exe.123.abc.old"));
    try std.testing.expect(!isOldExecutableName("metacodes.exe.12a.old"));
    try std.testing.expect(!isOldExecutableName("metacodes.exe.1.2.3.old"));
    try std.testing.expect(!isOldExecutableName("metacodes.exe.123.old.bak"));
    try std.testing.expect(!isOldExecutableName("metacodes.exe"));
    try std.testing.expect(!isOldExecutableName("other.exe.123.old"));
    try std.testing.expect(!isOldExecutableName("metacodes-lean-kernel.exe.123.old"));
}
