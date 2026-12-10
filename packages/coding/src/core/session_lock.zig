const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const platform_process = @import("platform").process;
const util_time = @import("metacodes-base").util.time;

const is_windows = builtin.os.tag == .windows;

pub const FILE_NAME = "session.lock";
const SCHEMA_VERSION = "metacodes.session_lock.v1";
const RECORD_BYTES: usize = 256;
const MAX_ATTEMPTS: usize = 16;
const WINDOWS_RETRY_MS: u64 = 20;
const HOLDER_READ_ATTEMPTS: usize = 4;
const HOLDER_READ_RETRY_MS: u64 = 2;

pub const AcquireError = error{
    SessionAlreadyOpen,
    SessionLockFailed,
    PathTooLong,
    NoParentDir,
    AccessDenied,
};

pub const RemovalError = AcquireError || error{OutOfMemory};

pub const LockHolder = union(enum) {
    none,
    unknown,
    process: struct {
        pid: i64,
        acquired_wall_ns: i128,
    },
};

const LockRecord = struct {
    schema_version: []const u8 = SCHEMA_VERSION,
    pid: i64,
    acquired_wall_ns: i128,
};

pub fn describeConflict(buf: []u8, holder: LockHolder) []const u8 {
    return switch (holder) {
        .process => |owner| if (owner.pid == platform_process.currentPid())
            std.fmt.bufPrint(
                buf,
                "session is already open (pid {d}); close it and retry, or copy/fork the session to a new id",
                .{owner.pid},
            ) catch "session is already open"
        else
            std.fmt.bufPrint(
                buf,
                "session is already open in another process (pid {d}); close that process and retry, or copy/fork the session to a new id",
                .{owner.pid},
            ) catch "session is already open in another process",
        .none, .unknown => std.fmt.bufPrint(
            buf,
            "session is already open in another process; close that process and retry, or copy/fork the session to a new id",
            .{},
        ) catch "session is already open in another process",
    };
}

pub const SessionLock = struct {
    fd: pfs.Fd = pfs.invalid_fd,
    owner_pid: i32 = 0,
    directory_digest: [32]u8 = @splat(0),

    pub fn acquire(session_dir: []const u8) AcquireError!SessionLock {
        return acquireWithHolder(session_dir, null);
    }

    pub fn acquireWithHolder(session_dir: []const u8, holder_out: ?*LockHolder) AcquireError!SessionLock {
        if (holder_out) |out| out.* = .none;
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const path = std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ session_dir, FILE_NAME }) catch
            return error.PathTooLong;

        var denied = false;
        var attempt: usize = 0;
        while (attempt < MAX_ATTEMPTS) : (attempt += 1) {
            denied = false;
            const fd = pfs.open(
                path.ptr,
                lockOpenFlags(.{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true }),
                @as(std.c.mode_t, 0o600),
            );
            if (fd < 0) {
                if (is_windows and pfs.lastErrnoIs(.ACCES)) {
                    denied = true;
                    util_time.sleepMs(WINDOWS_RETRY_MS);
                    continue;
                }
                return classifyOpenErrno();
            }
            pfs.makeCloseOnExec(fd) catch {
                _ = pfs.close(fd);
                return error.SessionLockFailed;
            };
            pfs.tryLockExclusive(fd) catch |err| {
                if (err == error.WouldBlock) {
                    if (holder_out) |out| out.* = readHolderWithRetry(fd);
                    _ = pfs.close(fd);
                    return error.SessionAlreadyOpen;
                }
                _ = pfs.close(fd);
                return error.SessionLockFailed;
            };
            var held = owned(fd, session_dir);
            const same = namesFile(path.ptr, fd) catch |err| {
                held.release();
                return err;
            };
            if (!same) {
                held.release();
                continue;
            }
            writeRecord(fd, held.owner_pid, util_time.nowWallNs()) catch {
                held.release();
                return error.SessionLockFailed;
            };
            return held;
        }
        if (denied) return error.AccessDenied;
        if (holder_out) |out| out.* = .unknown;
        return error.SessionAlreadyOpen;
    }

    fn directoryDigest(session_dir: []const u8) [32]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(session_dir, &digest, .{});
        return digest;
    }

    fn owned(fd: pfs.Fd, session_dir: []const u8) SessionLock {
        return .{ .fd = fd, .owner_pid = platform_process.currentPid(), .directory_digest = directoryDigest(session_dir) };
    }

    pub fn isHeldFor(self: *const SessionLock, session_dir: []const u8) bool {
        return self.isHeld() and self.owner_pid == platform_process.currentPid() and
            std.mem.eql(u8, &self.directory_digest, &directoryDigest(session_dir));
    }

    pub fn isHeld(self: SessionLock) bool {
        return self.fd != pfs.invalid_fd;
    }

    pub fn release(self: *SessionLock) void {
        if (self.fd != pfs.invalid_fd) {
            if (!is_windows and self.owner_pid == platform_process.currentPid()) {
                while (std.c.flock(self.fd, std.c.LOCK.UN) != 0 and pfs.lastErrnoIs(.INTR)) {}
            }
            _ = pfs.close(self.fd);
            self.fd = pfs.invalid_fd;
        }
    }
};

pub const RemovalLock = struct {
    lock: SessionLock,
    path: [:0]u8,
    allocator: std.mem.Allocator,
    created: bool,

    pub fn acquireForRemoval(allocator: std.mem.Allocator, session_dir: []const u8) RemovalError!RemovalLock {
        const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ session_dir, FILE_NAME }, 0);
        errdefer allocator.free(path);
        if (path.len > std.fs.max_path_bytes) return error.PathTooLong;

        var denied = false;
        var attempt: usize = 0;
        while (attempt < MAX_ATTEMPTS) : (attempt += 1) {
            denied = false;
            const created_fd = pfs.open(
                path.ptr,
                lockOpenFlags(.{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true }),
                @as(std.c.mode_t, 0o600),
            );
            if (created_fd >= 0) {
                pfs.makeCloseOnExec(created_fd) catch {
                    pfs.unlinkPath(path.ptr) catch {};
                    _ = pfs.close(created_fd);
                    return error.SessionLockFailed;
                };
                pfs.tryLockExclusive(created_fd) catch |err| {
                    if (err != error.WouldBlock) pfs.unlinkPath(path.ptr) catch {};
                    _ = pfs.close(created_fd);
                    return if (err == error.WouldBlock) error.SessionAlreadyOpen else error.SessionLockFailed;
                };
                var held = SessionLock.owned(created_fd, session_dir);
                const same = namesFile(path.ptr, created_fd) catch |err| {
                    held.release();
                    return err;
                };
                if (!same) {
                    held.release();
                    continue;
                }
                return .{
                    .lock = held,
                    .path = path,
                    .allocator = allocator,
                    .created = true,
                };
            }
            if (!pfs.lastErrnoIs(.EXIST)) {
                if (is_windows and pfs.lastErrnoIs(.ACCES)) {
                    denied = true;
                    util_time.sleepMs(WINDOWS_RETRY_MS);
                    continue;
                }
                return classifyOpenErrno();
            }

            const existing_fd = pfs.open(
                path.ptr,
                lockOpenFlags(.{ .ACCMODE = .RDWR, .NOFOLLOW = true }),
                @as(std.c.mode_t, 0),
            );
            if (existing_fd < 0) {
                if (pfs.lastErrnoIs(.NOENT)) continue;
                if (is_windows and pfs.lastErrnoIs(.ACCES)) {
                    denied = true;
                    util_time.sleepMs(WINDOWS_RETRY_MS);
                    continue;
                }
                return classifyOpenErrno();
            }
            pfs.makeCloseOnExec(existing_fd) catch {
                _ = pfs.close(existing_fd);
                return error.SessionLockFailed;
            };
            pfs.tryLockExclusive(existing_fd) catch |err| {
                _ = pfs.close(existing_fd);
                return if (err == error.WouldBlock) error.SessionAlreadyOpen else error.SessionLockFailed;
            };
            var held = SessionLock.owned(existing_fd, session_dir);
            const same = namesFile(path.ptr, existing_fd) catch |err| {
                held.release();
                return err;
            };
            if (!same) {
                held.release();
                continue;
            }
            return .{
                .lock = held,
                .path = path,
                .allocator = allocator,
                .created = false,
            };
        }
        if (denied) return error.AccessDenied;
        return error.SessionAlreadyOpen;
    }

    pub fn giveUp(self: *RemovalLock) void {
        self.lock.release();
    }

    pub fn disown(self: *RemovalLock) void {
        self.created = false;
        self.giveUp();
    }

    pub fn deinit(self: *RemovalLock) void {
        if (self.created) {
            if (is_windows) {
                self.giveUp();
                pfs.unlinkPath(self.path.ptr) catch {};
            } else {
                if (self.lock.isHeld() and self.lock.owner_pid == platform_process.currentPid() and (namesFile(self.path.ptr, self.lock.fd) catch false)) {
                    pfs.unlinkPath(self.path.ptr) catch {};
                }
                self.giveUp();
            }
        } else {
            self.giveUp();
        }
        self.allocator.free(self.path);
    }
};

fn lockOpenFlags(flags: pfs.O) pfs.O {
    var with_cloexec = flags;
    with_cloexec.CLOEXEC = true;
    return with_cloexec;
}

fn classifyOpenErrno() AcquireError {
    if (pfs.lastErrnoIs(.NOENT) or pfs.lastErrnoIs(.NOTDIR)) return error.NoParentDir;
    if (pfs.lastErrnoIs(.ACCES) or pfs.lastErrnoIs(.PERM) or pfs.lastErrnoIs(.ROFS)) return error.AccessDenied;
    if (pfs.lastErrnoIs(.NAMETOOLONG)) return error.PathTooLong;
    return error.SessionLockFailed;
}

fn namesFile(path: [*:0]const u8, fd: pfs.Fd) AcquireError!bool {
    if (is_windows) return true;
    const by_name = pfs.open(path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, @as(std.c.mode_t, 0));
    if (by_name < 0) {
        if (pfs.lastErrnoIs(.NOENT)) return false;
        return classifyOpenErrno();
    }
    defer _ = pfs.close(by_name);
    const named = pfs.fileInfo(by_name) catch return error.SessionLockFailed;
    const held = pfs.fileInfo(fd) catch return error.SessionLockFailed;
    return named.device == held.device and named.inode == held.inode;
}

fn writeRecord(fd: pfs.Fd, pid: i64, acquired_wall_ns: i128) error{SessionLockFailed}!void {
    var buf: [RECORD_BYTES]u8 = undefined;
    var writer: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    std.json.Stringify.value(LockRecord{
        .pid = pid,
        .acquired_wall_ns = acquired_wall_ns,
    }, .{}, &writer) catch return error.SessionLockFailed;
    const used = writer.buffered().len;
    @memset(buf[used .. buf.len - 1], ' ');
    buf[buf.len - 1] = '\n';
    if (pfs.lseek(fd, 0, .set) < 0) return error.SessionLockFailed;
    if (!pfs.writeAll(fd, &buf)) return error.SessionLockFailed;
    pfs.setSize(fd, buf.len) catch return error.SessionLockFailed;
}

fn readHolderWithRetry(fd: pfs.Fd) LockHolder {
    var attempt: usize = 0;
    while (attempt < HOLDER_READ_ATTEMPTS) : (attempt += 1) {
        const holder = readHolder(fd);
        if (holder != .none) return holder;
        util_time.sleepMs(HOLDER_READ_RETRY_MS);
    }
    return .unknown;
}

fn readHolder(fd: pfs.Fd) LockHolder {
    var buf: [RECORD_BYTES * 2]u8 = undefined;
    if (pfs.lseek(fd, 0, .set) < 0) return .unknown;
    var len: usize = 0;
    while (len < buf.len) {
        const n = pfs.read(fd, buf[len..]);
        if (n < 0) {
            if (!is_windows and pfs.lastErrnoIs(.INTR)) continue;
            return .unknown;
        }
        if (n == 0) break;
        len += @intCast(n);
    }
    if (len == 0) return .none;
    var scratch: [RECORD_BYTES * 2]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const record = std.json.parseFromSliceLeaky(LockRecord, fixed.allocator(), buf[0..len], .{
        .ignore_unknown_fields = false,
        .duplicate_field_behavior = .@"error",
    }) catch return .unknown;
    if (!std.mem.eql(u8, record.schema_version, SCHEMA_VERSION)) return .unknown;
    return .{ .process = .{ .pid = record.pid, .acquired_wall_ns = record.acquired_wall_ns } };
}

test "SessionLock rejects a second opener with holder pid and releases cleanly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    const dir = dir_buf[0..dir_len];

    var first = try SessionLock.acquire(dir);
    defer first.release();
    try std.testing.expect(first.isHeld());

    var holder: LockHolder = .none;
    try std.testing.expectError(error.SessionAlreadyOpen, SessionLock.acquireWithHolder(dir, &holder));
    switch (holder) {
        .process => |owner| try std.testing.expectEqual(platform_process.currentPid(), owner.pid),
        else => return error.TestUnexpectedResult,
    }

    var msg_buf: [256]u8 = undefined;
    const msg = describeConflict(&msg_buf, holder);
    var pid_buf: [32]u8 = undefined;
    const pid_needle = try std.fmt.bufPrint(&pid_buf, "pid {d}", .{platform_process.currentPid()});
    try std.testing.expect(std.mem.indexOf(u8, msg, pid_needle) != null);

    first.release();
    try std.testing.expect(!first.isHeld());

    var second = try SessionLock.acquire(dir);
    defer second.release();
    try std.testing.expect(second.isHeld());
}

test "RemovalLock blocks while SessionLock is held and rolls back freshly created lock files" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    const dir = dir_buf[0..dir_len];

    const lock_path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, FILE_NAME }, 0);
    defer a.free(lock_path);

    {
        var removal = try RemovalLock.acquireForRemoval(a, dir);
        try std.testing.expect(pfs.exists(lock_path.ptr));
        removal.deinit();
        try std.testing.expect(!pfs.exists(lock_path.ptr));
    }

    var first = try SessionLock.acquire(dir);
    try std.testing.expectError(error.SessionAlreadyOpen, RemovalLock.acquireForRemoval(a, dir));
    first.release();

    var removal = try RemovalLock.acquireForRemoval(a, dir);
    try std.testing.expect(!removal.created);
    removal.deinit();
    try std.testing.expect(pfs.exists(lock_path.ptr));
}
