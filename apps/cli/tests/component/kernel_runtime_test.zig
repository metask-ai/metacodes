//! L2 for the CLI's kernel Runtime (META-333): the settings the CLI starts
//! the kernel with reach the kernel's own state only through the C ABI. The
//! test never calls a kernel setter; it resets the process state, starts the
//! Runtime as `main` does and reads the kernel's state back.

const std = @import("std");
const builtin = @import("builtin");
const cc = @import("cc");
const internal = @import("metacodes-internal");
const abi = @import("agentcore-abi");
const process = @import("platform").process;
const paths = @import("platform").paths;

test "L2 the CLI's kernel Runtime carries --state-dir, the install layout, stderr suppression and the spawn lock into the kernel" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const state_dir = path_buf[0..len];

    const log_before = internal.util.log.snapshotForTest();
    defer internal.util.log.restoreForTest(log_before);
    internal.util.state_root.resetForTest();
    defer internal.util.state_root.resetForTest();
    internal.util.toolchain.resetLayoutForTest();
    defer internal.util.toolchain.resetLayoutForTest();
    defer internal.core.context_caps.configureStateRoot("");
    defer abi.runtime_settings.resetForTest();
    defer process.stopSharingSpawnLockForTest();
    defer cc.kernel_runtime.stop();
    try std.testing.expect(process.sharedSpawnLock() == null);

    try cc.kernel_runtime.start(.{ .state_dir = state_dir, .release_layout = true, .quiet_stderr = true });

    const resolved = try internal.util.state_root.resolve();
    try std.testing.expectEqualStrings(state_dir, resolved.path);
    var caps_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(state_dir, internal.core.context_caps.configuredStateRoot(&caps_buf));
    try std.testing.expectEqual(internal.util.toolchain.Layout.release, internal.util.toolchain.currentLayout());
    try std.testing.expect(!internal.util.log.stderrEnabled());
    const shared = process.sharedSpawnLock() orelse return error.SpawnLockNotShared;
    try std.testing.expect(shared.lock == process.localSpawnSerialLock and shared.unlock == process.localSpawnSerialUnlock);
    if (builtin.os.tag != .windows) {
        process.forkSerialLock();
        process.forkSerialUnlock();
    }
}

test "L2 a state root the CLI already resolved from METACODES_HOME reaches the kernel unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    path_buf[len] = 0;
    const state_dir = path_buf[0..len :0];

    const previous_home: ?[:0]const u8 = if (std.c.getenv("METACODES_HOME")) |value| std.mem.span(value) else null;
    var previous_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const saved_home: ?[:0]const u8 = if (previous_home) |value| blk: {
        @memcpy(previous_buf[0..value.len], value);
        previous_buf[value.len] = 0;
        break :blk previous_buf[0..value.len :0];
    } else null;
    defer if (saved_home) |value| {
        paths.setEnv("METACODES_HOME", value);
    } else {
        paths.unsetEnv("METACODES_HOME");
    };
    paths.setEnv("METACODES_HOME", state_dir);

    const log_before = internal.util.log.snapshotForTest();
    defer internal.util.log.restoreForTest(log_before);
    internal.util.state_root.resetForTest();
    defer internal.util.state_root.resetForTest();
    internal.util.toolchain.resetLayoutForTest();
    defer internal.util.toolchain.resetLayoutForTest();
    defer internal.core.context_caps.configureStateRoot("");
    defer abi.runtime_settings.resetForTest();
    defer process.stopSharingSpawnLockForTest();
    defer cc.kernel_runtime.stop();

    const resolved = try internal.util.state_root.resolve();
    try std.testing.expectEqual(internal.util.state_root.Source.env, resolved.source);
    try cc.kernel_runtime.start(.{ .state_dir = resolved.path, .release_layout = false });
    var caps_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(state_dir, internal.core.context_caps.configuredStateRoot(&caps_buf));
}

test "L2 the CLI destroys its kernel Runtime on exit, leaving no private root in TMPDIR" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const raw_cli = std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    for ([_][]const u8{ "state", "tmp" }) |dir| try tmp.dir.createDirPath(std.testing.io, dir);
    const cli = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, std.mem.span(raw_cli), a);
    const argv = [_]?[*:0]const u8{
        "/usr/bin/env",
        "-i",
        (try std.fmt.allocPrintSentinel(a, "HOME={s}", .{root}, 0)).ptr,
        (try std.fmt.allocPrintSentinel(a, "TMPDIR={s}/tmp", .{root}, 0)).ptr,
        "PATH=/usr/bin:/bin",
        "METACODES_KG_AUTOSTART=0",
        "METACODES_JEV_URL=off",
        "METACODES_NO_PROBE=1",
        (try a.dupeZ(u8, cli)).ptr,
        "--state-dir",
        (try std.fmt.allocPrintSentinel(a, "{s}/state", .{root}, 0)).ptr,
        "providers",
        "list",
        null,
    };
    const out = try internal.tools.common.spawnCaptureWithStderrTimed(&argv, a, null, 60_000, null, internal.tools.common.MAX_SPAWN_CAPTURE_BYTES, root);
    try std.testing.expectEqual(@as(u8, 0), out.exit_code);
    var tmp_dir = try tmp.dir.openDir(std.testing.io, "tmp", .{ .iterate = true });
    defer tmp_dir.close(std.testing.io);
    var it = tmp_dir.iterate();
    while (try it.next(std.testing.io)) |entry| {
        std.debug.print("left behind in TMPDIR: {s}\n", .{entry.name});
        return error.PrivateRootLeftBehind;
    }
}
