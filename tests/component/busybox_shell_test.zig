const std = @import("std");
const builtin = @import("builtin");
const cc = @import("test_core");
const pfs = @import("platform").fs;

fn pinnedBusybox(path_buf: *[std.fs.max_path_bytes:0]u8) !?[:0]const u8 {
    const raw = std.c.getenv("METACODES_TEST_PINNED_BUSYBOX") orelse return error.PinnedBusyboxNotWired;
    const path = std.mem.span(raw);
    if (std.mem.eql(u8, path, "unavailable")) return null;
    const want = std.mem.span(std.c.getenv("METACODES_TEST_PINNED_BUSYBOX_SHA256") orelse return error.PinnedBusyboxNotWired);
    if (path.len >= path_buf.len) return error.NameTooLong;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z = path_buf[0..path.len :0];

    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (fd < 0) return error.PinnedBusyboxMissing;
    defer pfs.close(fd);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &chunk);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        hasher.update(chunk[0..@intCast(n)]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &hex, want)) return error.PinnedBusyboxDigestMismatch;
    return path_z;
}

fn hostRunsPinnedBinary() bool {
    return switch (builtin.os.tag) {
        .linux, .windows => builtin.cpu.arch == .x86_64 or (builtin.os.tag == .linux and builtin.cpu.arch == .aarch64),
        else => false,
    };
}

fn readAll(path: []const u8, buf: []u8) ![]const u8 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fd = try pfs.openZ(try std.fmt.bufPrintZ(&path_buf, "{s}", .{path}), .{ .ACCMODE = .RDONLY }, 0);
    defer _ = pfs.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const n = try pfs.readZ(fd, buf[len..]);
        if (n == 0) break;
        len += n;
    }
    return buf[0..len];
}

test "a Bash job runs through the pinned BusyBox sh and its applets win over PATH" {
    var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const busybox = (try pinnedBusybox(&path_buf)) orelse return error.SkipZigTest;
    if (!hostRunsPinnedBinary()) return error.SkipZigTest;

    cc.shell.test_bash_tool_override = .{ .kind = .busybox, .path = busybox.ptr };
    defer cc.shell.test_bash_tool_override = null;
    try std.testing.expectEqual(cc.permission_bash_readonly.Dialect.posix_sh, cc.permission_bash_readonly.hostDialect());

    var registry = try cc.job_registry.JobRegistry.init(std.testing.allocator);
    defer registry.deinit();
    const job = try registry.spawnBackground("printf 'a\\nfoo\\nbar\\n' | grep -c o; echo abc | wc -c; command -v sort", null);
    var attempts: usize = 0;
    while (attempts < 1000) : (attempts += 1) {
        cc.util_time.sleepMs(10);
        registry.reapExited();
        if (registry.get(job.idSlice()).?.status != .running) break;
    }
    const done = registry.get(job.idSlice()).?;
    var err_buf: [2048]u8 = undefined;
    const err = try readAll(done.stderr_path, &err_buf);
    if (done.exit_code != 0) std.debug.print("busybox job stderr: {s}\n", .{err});
    try std.testing.expectEqual(@as(?i32, 0), done.exit_code);

    var out_buf: [2048]u8 = undefined;
    const out = try readAll(done.stdout_path, &out_buf);
    var lines = std.mem.tokenizeAny(u8, out, "\r\n");
    try std.testing.expectEqualStrings("1", lines.next() orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("4", std.mem.trim(u8, lines.next() orelse return error.TestUnexpectedResult, " "));
    const sort = lines.next() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.ascii.indexOfIgnoreCase(sort, "system32") == null);
    if (builtin.os.tag == .linux) try std.testing.expectEqualStrings("sort", sort);
}

test "a POSIX PreToolUse guard runs in the pinned BusyBox sh when it is the hook shell" {
    var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const busybox = (try pinnedBusybox(&path_buf)) orelse return error.SkipZigTest;
    if (!hostRunsPinnedBinary()) return error.SkipZigTest;

    const hooks = cc.permission_hooks;
    hooks.test_hook_shells = .{ .sh = .{ .kind = .busybox, .path = busybox.ptr }, .powershell = null };
    defer hooks.test_hook_shells = null;
    const Case = struct { command: []const u8, want: hooks.HookDecision };
    const cases = [_]Case{
        .{ .command = "echo blocked-by-hook >&2; exit 2", .want = .block },
        .{ .command = "cat >/dev/null; echo checked >&2; exit 0", .want = .proceed },
    };
    for (cases) |case| {
        const commands = [_]hooks.HookCommand{.{ .command = case.command }};
        const entries = [_]hooks.HookEntry{.{ .matcher = "Bash", .commands = &commands }};
        const set = hooks.HookSet{ .pre_tool_use = &entries, .allocator = std.testing.allocator };
        try std.testing.expectEqual(case.want, hooks.runPreToolUse(&set, std.testing.allocator, "Bash", "{\"command\":\"ls\"}"));
    }
}
