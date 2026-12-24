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
