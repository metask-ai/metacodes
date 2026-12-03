const std = @import("std");
const builtin = @import("builtin");
const process = @import("process.zig");
const pfs = @import("fs.zig");

/// The program that opens a URL when `BROWSER` names none. macOS has no
/// `xdg-open`: with it as the default, `/usr/bin/env` exec'd fine and then
/// exited 127, so no sign-in page ever opened there and nothing said so.
fn defaultOpener(os_tag: std.Target.Os.Tag) []const u8 {
    return switch (os_tag) {
        .macos => "open",
        else => "xdg-open",
    };
}

pub fn open(allocator: std.mem.Allocator, url: []const u8) !void {
    const opener = if (std.c.getenv("BROWSER")) |b| std.mem.span(b) else defaultOpener(builtin.os.tag);
    const env_path = "/usr/bin/env";
    const env_z = try allocator.dupeZ(u8, env_path);
    defer allocator.free(env_z);
    const opener_z = try allocator.dupeZ(u8, opener);
    defer allocator.free(opener_z);
    const url_z = try allocator.dupeZ(u8, url);
    defer allocator.free(url_z);
    // detached fire-and-forget（关 stdio、不 wait），走可移植 platform/process。
    // POSIX：/usr/bin/env <opener> <url>；Windows：系统目录的 rundll32.exe url.dll,FileProtocolHandler <url>，不经 cmd.exe。
    if (builtin.os.tag == .windows) {
        const launcher = try windowsUrlLauncher(allocator, if (std.c.getenv("SystemRoot")) |root| std.mem.span(root) else null);
        defer allocator.free(launcher);
        var argv = windowsOpenUrlArgv(launcher.ptr, url_z.ptr);
        process.spawnDetached(&argv, true) catch return error.ForkFailed;
    } else {
        var argv = [_]?[*:0]const u8{ env_z.ptr, opener_z.ptr, url_z.ptr, null };
        process.spawnDetached(&argv, true) catch return error.ForkFailed;
    }
}

fn windowsUrlLauncher(allocator: std.mem.Allocator, system_root: ?[]const u8) ![:0]u8 {
    const root = std.mem.trimEnd(u8, system_root orelse "", "\\");
    if (root.len == 0) return allocator.dupeZ(u8, "rundll32.exe");
    return std.fmt.allocPrintSentinel(allocator, "{s}\\System32\\rundll32.exe", .{root}, 0);
}

fn windowsOpenUrlArgv(launcher: [*:0]const u8, url: [*:0]const u8) [4]?[*:0]const u8 {
    return .{ launcher, "url.dll,FileProtocolHandler", url, null };
}

test "on Windows the whole URL reaches rundll32 as one argument, with no cmd.exe to end it at the first & (#727)" {
    const a = std.testing.allocator;
    const launcher = try windowsUrlLauncher(a, "C:\\Windows\\");
    defer a.free(launcher);
    const url = "https://www.metask-ai.com/oauth/authorize?response_type=code&client_id=metacodes&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fmetask%2Fcallback&scope=read%20model%3Ainvoke&state=a^b|c<d>e%PATH%";
    var argv = windowsOpenUrlArgv(launcher.ptr, url);
    const cmdline = try process.buildWindowsCmdline(a, &argv);
    defer a.free(cmdline);
    const expected = try std.unicode.utf8ToUtf16LeAllocZ(a, "C:\\Windows\\System32\\rundll32.exe url.dll,FileProtocolHandler " ++ url);
    defer a.free(expected);
    try std.testing.expectEqualSlices(u16, expected, cmdline);

    const bare = try windowsUrlLauncher(a, null);
    defer a.free(bare);
    try std.testing.expectEqualStrings("rundll32.exe", bare);
}

test "the rundll32 a Windows sign-in hands its URL to is where this machine keeps it (#727)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const root = std.c.getenv("SystemRoot") orelse return error.SkipZigTest;
    const launcher = try windowsUrlLauncher(a, std.mem.span(root));
    defer a.free(launcher);
    try std.testing.expect(std.fs.path.isAbsolute(launcher));
    try std.testing.expect(pfs.exists(launcher.ptr));
}

test "the default URL opener exists on the platform it is used on" {
    try std.testing.expectEqualStrings("open", defaultOpener(.macos));
    try std.testing.expectEqualStrings("xdg-open", defaultOpener(.linux));
    try std.testing.expectEqualStrings("xdg-open", defaultOpener(.freebsd));
}
