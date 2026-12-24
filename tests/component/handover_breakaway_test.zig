const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const process = platform.process;
const pfs = platform.fs;
const win = std.os.windows;

const is_windows = builtin.os.tag == .windows;
const PROBE = "zig-out/bin/handover_probe.exe";

const SYNCHRONIZE: win.DWORD = 0x0010_0000;
const PROCESS_TERMINATE: win.DWORD = 0x0001;
const WAIT_TIMEOUT: win.DWORD = 0x102;
const POLL_MS: u64 = 20;
const READY_POLLS: usize = 1_500;
const SETTLE_POLLS: usize = 250;

extern "kernel32" fn OpenProcess(access: win.DWORD, inherit: win.BOOL, pid: win.DWORD) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn WaitForSingleObject(handle: win.HANDLE, timeout_ms: win.DWORD) callconv(.winapi) win.DWORD;
extern "kernel32" fn TerminateProcess(handle: win.HANDLE, code: win.UINT) callconv(.winapi) win.BOOL;

const Records = struct {
    spawner: win.DWORD,
    child: win.DWORD,
    service: win.DWORD,
};

const Entry = enum { handover, spawner };

const Run = struct {
    launched: process.ProcHandle,
    records: Records,

    fn start(arena: std.mem.Allocator, dir: []const u8, entry: Entry, ending: []const u8) !Run {
        const nul = pfs.open(platform.paths.null_device, .{ .ACCMODE = .WRONLY }, 0);
        if (nul < 0) return error.OpenNulFailed;
        defer pfs.close(nul);
        const argv = [_:null]?[*:0]const u8{ PROBE, @tagName(entry), try arena.dupeZ(u8, dir), try arena.dupeZ(u8, ending), null };
        const launched = try process.spawnToFiles(&argv, nul, nul, null);
        errdefer {
            process.killJob(launched);
            process.reapBlocking(launched);
        }
        return .{ .launched = launched, .records = .{
            .spawner = try awaitPid(arena, dir, "spawner"),
            .child = try awaitPid(arena, dir, "child"),
            .service = try awaitPid(arena, dir, "service"),
        } };
    }

    fn finish(self: Run) void {
        stop(self.records.service);
        stop(self.records.child);
        stop(self.records.spawner);
        process.killJob(self.launched);
        process.reapBlocking(self.launched);
    }
};

fn awaitPid(arena: std.mem.Allocator, dir: []const u8, name: []const u8) !win.DWORD {
    const path = try std.fmt.allocPrint(arena, "{s}/{s}.pid", .{ dir, name });
    var polls: usize = 0;
    while (polls < READY_POLLS) : (polls += 1) {
        if (std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena, .limited(64))) |bytes| {
            return std.fmt.parseInt(win.DWORD, bytes, 10);
        } else |_| platform.sync.sleepMs(POLL_MS);
    }
    return error.RecordTimedOut;
}

fn alive(pid: win.DWORD) bool {
    const handle = OpenProcess(SYNCHRONIZE, .FALSE, pid) orelse return false;
    defer win.CloseHandle(handle);
    return WaitForSingleObject(handle, 0) == WAIT_TIMEOUT;
}

fn gone(pid: win.DWORD) bool {
    var polls: usize = 0;
    while (polls < SETTLE_POLLS) : (polls += 1) {
        if (!alive(pid)) return true;
        platform.sync.sleepMs(POLL_MS);
    }
    return false;
}

fn stop(pid: win.DWORD) void {
    const handle = OpenProcess(PROCESS_TERMINATE, .FALSE, pid) orelse return;
    defer win.CloseHandle(handle);
    _ = TerminateProcess(handle, 1);
}

fn scratch(arena: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return arena.dupe(u8, buf[0..try tmp.dir.realPath(std.testing.io, &buf)]);
}

test "Windows hand-over: a service the TUI started outlives the hand-over job when the TUI exits; a plain child of the TUI does not" {
    if (!is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const run = try Run.start(arena, try scratch(arena, &tmp), .handover, "exit");
    defer run.finish();
    var polls: usize = 0;
    while (process.reapNonblock(run.launched) == .running and polls < READY_POLLS) : (polls += 1) platform.sync.sleepMs(POLL_MS);
    try std.testing.expect(process.reapNonblock(run.launched) != .running);
    try std.testing.expect(gone(run.records.spawner));
    try std.testing.expect(gone(run.records.child));
    try std.testing.expect(alive(run.records.service));
}

test "Windows hand-over: killing the hand-over parent still stops the TUI and its plain children, and the service it started survives" {
    if (!is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const run = try Run.start(arena, try scratch(arena, &tmp), .handover, "linger");
    defer run.finish();
    try std.testing.expect(alive(run.records.spawner));
    try std.testing.expect(TerminateProcess(run.launched.process, 1) != .FALSE);
    try std.testing.expect(gone(run.records.spawner));
    try std.testing.expect(gone(run.records.child));
    try std.testing.expect(alive(run.records.service));
}

test "Windows service start: a spawner whose job forbids breakaway still starts the service, inside that job" {
    if (!is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const run = try Run.start(arena, try scratch(arena, &tmp), .spawner, "linger");
    defer run.finish();
    if (run.launched.job == null) return error.SkipZigTest;
    try std.testing.expect(alive(run.records.service));
    process.killJob(run.launched);
    try std.testing.expect(gone(run.records.spawner));
    try std.testing.expect(gone(run.records.service));
}

test "an output file goes along each time a program hands over to the next one, and to a second run started with the same file" {
    if (!is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try arena.dupeZ(u8, dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)]);
    const path = try std.fmt.allocPrintSentinel(arena, "{s}/output.log", .{dir}, 0);
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o600);
    try std.testing.expect(fd >= 0);
    defer pfs.close(fd);
    const argv = [_:null]?[*:0]const u8{ PROBE, "relay", dir, "2", null };
    for (0..2) |_| {
        const launched = try process.spawnToFiles(&argv, fd, fd, null);
        defer process.reapBlocking(launched);
        var polls: usize = 0;
        while (process.reapNonblock(launched) == .running and polls < READY_POLLS) : (polls += 1) platform.sync.sleepMs(POLL_MS);
    }
    const written = try tmp.dir.readFileAlloc(std.testing.io, "output.log", arena, .limited(4096));
    errdefer std.debug.print("{s}\n", .{written});
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, written, "\r\n"), '\n');
    for ([_][]const u8{ "relay 2", "relay 1", "relay 0" } ** 2) |expected| {
        try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, lines.next() orelse "", "\r"));
    }
    try std.testing.expectEqual(@as(?[]const u8, null), lines.next());
}
