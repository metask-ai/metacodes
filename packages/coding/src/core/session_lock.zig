const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const platform_process = @import("platform").process;
const util_time = @import("metacodes-base").util.time;
const session_handoff = @import("session_handoff.zig");

const is_windows = builtin.os.tag == .windows;

pub const FILE_NAME = "session.lock";
const SCHEMA_VERSION = "metacodes.session_lock.v1";
const PRESENCE_SCHEMA_VERSION = "metacodes.session_lock_ext.v1";
const RECORD_BYTES: usize = 256;
const PRESENCE_OFFSET: usize = 512;
const PRESENCE_BYTES: usize = 512;
const FILE_BYTES: usize = PRESENCE_OFFSET + PRESENCE_BYTES;
const MAX_ATTEMPTS: usize = 16;
const WINDOWS_RETRY_MS: u64 = 20;
const HOLDER_READ_ATTEMPTS: usize = 4;
const HOLDER_READ_RETRY_MS: u64 = 2;
const CONFLICT_RETRY_MS: u64 = 10;
pub const ACQUIRE_WAIT_MS: u64 = 200;
pub const MAX_PRODUCT_BYTES: usize = 128;
pub const DEFAULT_PRODUCT = "metacodes";
pub const MAX_CONFLICT_BYTES: usize = 512;

pub const AcquireError = error{
    SessionAlreadyOpen,
    HandoffInProgress,
    SessionLockFailed,
    PathTooLong,
    NoParentDir,
    AccessDenied,
};

pub const RemovalError = AcquireError || error{OutOfMemory};

pub const Product = struct {
    bytes: [MAX_PRODUCT_BYTES]u8,
    len: u8,

    pub const default: Product = .init(DEFAULT_PRODUCT);

    pub fn init(name: []const u8) Product {
        const kept = if (name.len == 0 or name.len > MAX_PRODUCT_BYTES) DEFAULT_PRODUCT else name;
        var product: Product = .{ .bytes = @splat(0), .len = @intCast(kept.len) };
        @memcpy(product.bytes[0..kept.len], kept);
        return product;
    }

    pub fn slice(self: *const Product) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const BusyReason = enum { run, compact, awaiting_user, background_job, migrating };

pub const Phase = union(enum) {
    syncing,
    idle,
    busy: BusyReason,
    yielding,
};

pub const Presence = struct {
    product: Product = .default,
    phase: Phase = .idle,
    phase_wall_ns: i128 = 0,
    wakeups: u32 = 0,
    handoff: bool = false,
};

pub const LockOwner = struct {
    pid: i64,
    acquired_wall_ns: i128,
    presence: ?Presence = null,
};

pub const LockHolder = union(enum) {
    none,
    unknown,
    process: LockOwner,
};

pub const Occupant = union(enum) {
    free,
    held: LockHolder,
};

pub const AcquireOptions = struct {
    presence: Presence = .{},
    holder_out: ?*LockHolder = null,
    wait_ms: u64 = ACQUIRE_WAIT_MS,
    own_requests: []const session_handoff.RequestId = &.{},
};

const LockRecord = struct {
    schema_version: []const u8 = SCHEMA_VERSION,
    pid: i64,
    acquired_wall_ns: i128,
};

const PresenceRecord = struct {
    schema_version: []const u8 = PRESENCE_SCHEMA_VERSION,
    pid: i64,
    acquired_wall_ns: i128,
    product: []const u8,
    phase: std.meta.Tag(Phase),
    busy_reason: []const u8,
    phase_wall_ns: i128,
    wakeups: u32,
    handoff: bool,
};

pub fn describeConflict(buf: []u8, holder: LockHolder) []const u8 {
    const owner = switch (holder) {
        .process => |owner| owner,
        .none, .unknown => return "session is already open in another process; close that process and retry, or copy/fork the session to a new id",
    };
    if (owner.presence) |presence| if (presence.phase == .busy and presence.phase.busy == .migrating) return std.fmt.bufPrint(
        buf,
        "this session is being moved to the shared sessions directory (pid {d}); try again in a moment",
        .{owner.pid},
    ) catch "this session is being moved to the shared sessions directory; try again in a moment";
    if (owner.pid == platform_process.currentPid()) return std.fmt.bufPrint(
        buf,
        "session is already open (pid {d}); close it and retry, or copy/fork the session to a new id",
        .{owner.pid},
    ) catch "session is already open";
    if (owner.presence) |presence| return std.fmt.bufPrint(
        buf,
        "session is in use in {s} (pid {d}); session is already open in another process; close that process and retry, or copy/fork the session to a new id",
        .{ presence.product.slice(), owner.pid },
    ) catch "session is already open in another process";
    return std.fmt.bufPrint(
        buf,
        "session is already open in another process (pid {d}); close that process and retry, or copy/fork the session to a new id",
        .{owner.pid},
    ) catch "session is already open in another process";
}

pub fn probe(session_dir: []const u8) error{PathTooLong}!Occupant {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ session_dir, FILE_NAME }) catch
        return error.PathTooLong;
    const fd = pfs.openReadSharedNoFollow(path.ptr);
    if (fd < 0) return if (pfs.lastErrnoIs(.NOENT) or pfs.lastErrnoIs(.NOTDIR)) .free else .{ .held = .unknown };
    defer _ = pfs.close(fd);
    pfs.tryLockShared(fd) catch |err| return switch (err) {
        error.WouldBlock => .{ .held = readHolderWithRetry(fd) },
        error.LockFailed => .{ .held = .unknown },
    };
    pfs.unlock(fd);
    return .free;
}

pub fn awaitFree(session_dir: []const u8, holder_out: ?*LockHolder) AcquireError!void {
    if (holder_out) |out| out.* = .none;
    const deadline = util_time.nowMs() + @as(i64, ACQUIRE_WAIT_MS);
    while (true) {
        const holder = switch (try probe(session_dir)) {
            .free => return,
            .held => |holder| holder,
        };
        if (util_time.nowMs() >= deadline) {
            if (holder_out) |out| out.* = holder;
            return error.SessionAlreadyOpen;
        }
        util_time.sleepMs(CONFLICT_RETRY_MS);
    }
}

const testing_hooks = struct {
    var before_lock: ?*const fn (session_dir: []const u8) void = null;
    var while_waiting: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};
};

pub const SessionLock = struct {
    fd: pfs.Fd = pfs.invalid_fd,
    owner_pid: i32 = 0,
    acquired_wall_ns: i128 = 0,
    directory_digest: [32]u8 = @splat(0),

    pub fn acquire(session_dir: []const u8) AcquireError!SessionLock {
        return acquireWith(session_dir, .{});
    }

    pub fn acquireWithHolder(session_dir: []const u8, holder_out: ?*LockHolder) AcquireError!SessionLock {
        return acquireWith(session_dir, .{ .holder_out = holder_out });
    }

    pub fn acquireWith(session_dir: []const u8, options: AcquireOptions) AcquireError!SessionLock {
        if (options.holder_out) |out| out.* = .none;
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const path = std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ session_dir, FILE_NAME }) catch
            return error.PathTooLong;

        if (session_handoff.isReservedForOther(session_dir, options.own_requests)) return error.HandoffInProgress;
        if (@import("builtin").is_test) if (testing_hooks.before_lock) |hook| hook(session_dir);
        const deadline = util_time.nowMs() + @as(i64, @intCast(options.wait_ms));
        var denied = false;
        var attempt: usize = 0;
        while (attempt < MAX_ATTEMPTS) {
            denied = false;
            const fd = pfs.open(
                path.ptr,
                lockOpenFlags(.{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true }),
                @as(std.c.mode_t, 0o600),
            );
            if (fd < 0) {
                if (is_windows and pfs.lastErrnoIs(.ACCES)) {
                    denied = true;
                    attempt += 1;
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
                const waiting = err == error.WouldBlock and util_time.nowMs() < deadline;
                if (err == error.WouldBlock and !waiting) if (options.holder_out) |out| {
                    out.* = readHolderWithRetry(fd);
                };
                _ = pfs.close(fd);
                if (err != error.WouldBlock) return error.SessionLockFailed;
                if (!waiting) return error.SessionAlreadyOpen;
                if (comptime builtin.is_test) if (testing_hooks.while_waiting) |hook| hook();
                util_time.sleepMs(CONFLICT_RETRY_MS);
                continue;
            };
            var held = owned(fd, session_dir);
            const same = namesFile(path.ptr, fd) catch |err| {
                held.release();
                return err;
            };
            if (!same) {
                held.release();
                attempt += 1;
                continue;
            }
            if (session_handoff.isReservedForOther(session_dir, options.own_requests)) {
                held.release();
                return error.HandoffInProgress;
            }
            held.writeRecords(&options.presence) catch {
                held.release();
                return error.SessionLockFailed;
            };
            return held;
        }
        if (denied) return error.AccessDenied;
        if (options.holder_out) |out| out.* = .unknown;
        return error.SessionAlreadyOpen;
    }

    fn writeRecords(self: *const SessionLock, presence: *const Presence) error{SessionLockFailed}!void {
        var buf: [FILE_BYTES]u8 = @splat(' ');
        try encodeRecord(buf[0..RECORD_BYTES], LockRecord{ .pid = self.owner_pid, .acquired_wall_ns = self.acquired_wall_ns });
        var described = presence.*;
        if (described.phase_wall_ns == 0) described.phase_wall_ns = self.acquired_wall_ns;
        try self.encodePresence(buf[PRESENCE_OFFSET..], &described);
        if (pfs.lseek(self.fd, 0, .set) < 0) return error.SessionLockFailed;
        if (!pfs.writeAll(self.fd, &buf)) return error.SessionLockFailed;
        pfs.setSize(self.fd, buf.len) catch return error.SessionLockFailed;
    }

    pub fn publish(self: *const SessionLock, presence: *const Presence) error{SessionLockFailed}!void {
        if (!self.isHeld() or self.owner_pid != platform_process.currentPid()) return error.SessionLockFailed;
        var buf: [PRESENCE_BYTES]u8 = undefined;
        try self.encodePresence(&buf, presence);
        if (pfs.lseek(self.fd, PRESENCE_OFFSET, .set) < 0) return error.SessionLockFailed;
        if (!pfs.writeAll(self.fd, &buf)) return error.SessionLockFailed;
    }

    fn encodePresence(self: *const SessionLock, out: []u8, presence: *const Presence) error{SessionLockFailed}!void {
        try encodeRecord(out, PresenceRecord{
            .pid = self.owner_pid,
            .acquired_wall_ns = self.acquired_wall_ns,
            .product = presence.product.slice(),
            .phase = presence.phase,
            .busy_reason = if (presence.phase == .busy) @tagName(presence.phase.busy) else "",
            .phase_wall_ns = presence.phase_wall_ns,
            .wakeups = presence.wakeups,
            .handoff = presence.handoff,
        });
    }

    fn directoryDigest(session_dir: []const u8) [32]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(session_dir, &digest, .{});
        return digest;
    }

    fn owned(fd: pfs.Fd, session_dir: []const u8) SessionLock {
        return .{
            .fd = fd,
            .owner_pid = platform_process.currentPid(),
            .acquired_wall_ns = util_time.nowWallNs(),
            .directory_digest = directoryDigest(session_dir),
        };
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
            if (self.owner_pid == platform_process.currentPid()) pfs.unlock(self.fd);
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
        const deadline = util_time.nowMs() + @as(i64, ACQUIRE_WAIT_MS);
        while (true) {
            if (session_handoff.isReservedForOther(session_dir, &.{})) return error.HandoffInProgress;
            var lock = tryAcquireForRemoval(allocator, session_dir) catch |err| {
                if (err != error.SessionAlreadyOpen or util_time.nowMs() >= deadline) return err;
                util_time.sleepMs(CONFLICT_RETRY_MS);
                continue;
            };
            if (!session_handoff.isReservedForOther(session_dir, &.{})) return lock;
            lock.deinit();
            return error.HandoffInProgress;
        }
    }

    fn tryAcquireForRemoval(allocator: std.mem.Allocator, session_dir: []const u8) RemovalError!RemovalLock {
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

fn encodeRecord(out: []u8, record: anytype) error{SessionLockFailed}!void {
    var writer: std.Io.Writer = .fixed(out[0 .. out.len - 1]);
    std.json.Stringify.value(record, .{}, &writer) catch return error.SessionLockFailed;
    @memset(out[writer.buffered().len .. out.len - 1], ' ');
    out[out.len - 1] = '\n';
}

const Reading = union(enum) {
    unsettled: LockHolder,
    settled: LockHolder,
};

fn readHolderWithRetry(fd: pfs.Fd) LockHolder {
    var last: LockHolder = .unknown;
    var attempt: usize = 0;
    while (attempt < HOLDER_READ_ATTEMPTS) : (attempt += 1) {
        switch (readHolder(fd)) {
            .settled => |holder| return holder,
            .unsettled => |holder| last = holder,
        }
        util_time.sleepMs(HOLDER_READ_RETRY_MS);
    }
    return last;
}

fn readHolder(fd: pfs.Fd) Reading {
    var buf: [FILE_BYTES]u8 = undefined;
    if (pfs.lseek(fd, 0, .set) < 0) return .{ .unsettled = .unknown };
    var len: usize = 0;
    while (len < buf.len) {
        const n = pfs.read(fd, buf[len..]);
        if (n < 0) {
            if (!is_windows and pfs.lastErrnoIs(.INTR)) continue;
            return .{ .unsettled = .unknown };
        }
        if (n == 0) break;
        len += @intCast(n);
    }
    const identity = parseIdentity(buf[0..@min(len, PRESENCE_OFFSET)]) orelse return .{ .unsettled = .unknown };
    var owner: LockOwner = .{ .pid = identity.pid, .acquired_wall_ns = identity.acquired_wall_ns };
    if (len <= PRESENCE_OFFSET) return .{ .settled = .{ .process = owner } };
    owner.presence = parsePresence(&owner, buf[PRESENCE_OFFSET..len]) orelse return .{ .unsettled = .{ .process = owner } };
    return .{ .settled = .{ .process = owner } };
}

const Identity = struct { pid: i64, acquired_wall_ns: i128 };

fn parseIdentity(bytes: []const u8) ?Identity {
    var scratch: [2 * FILE_BYTES]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const record = std.json.parseFromSliceLeaky(LockRecord, fixed.allocator(), bytes, .{
        .ignore_unknown_fields = false,
        .duplicate_field_behavior = .@"error",
    }) catch return null;
    if (!std.mem.eql(u8, record.schema_version, SCHEMA_VERSION)) return null;
    return .{ .pid = record.pid, .acquired_wall_ns = record.acquired_wall_ns };
}

fn parsePresence(owner: *const LockOwner, bytes: []const u8) ?Presence {
    var scratch: [2 * FILE_BYTES]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    const record = std.json.parseFromSliceLeaky(PresenceRecord, fixed.allocator(), bytes, .{
        .ignore_unknown_fields = false,
        .duplicate_field_behavior = .@"error",
    }) catch return null;
    if (!std.mem.eql(u8, record.schema_version, PRESENCE_SCHEMA_VERSION) or
        record.pid != owner.pid or record.acquired_wall_ns != owner.acquired_wall_ns or
        record.product.len == 0 or record.product.len > MAX_PRODUCT_BYTES) return null;
    return .{
        .product = .init(record.product),
        .phase = switch (record.phase) {
            .syncing => .syncing,
            .idle => .idle,
            .yielding => .yielding,
            .busy => .{ .busy = std.meta.stringToEnum(BusyReason, record.busy_reason) orelse return null },
        },
        .phase_wall_ns = record.phase_wall_ns,
        .wakeups = record.wakeups,
        .handoff = record.handoff,
    };
}

const TEST_WAIT_MS: u64 = 60_000;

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

    var msg_buf: [MAX_CONFLICT_BYTES]u8 = undefined;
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

test "the lock file keeps the 0.18.2 record in its first 512 bytes and describes the holder after them, and publish touches only the latter" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    const a = std.testing.allocator;
    var held = try SessionLock.acquireWith(dir, .{ .presence = .{ .product = .init("metawork"), .phase = .syncing } });
    defer held.release();

    const before = try tmp.dir.readFileAlloc(std.testing.io, FILE_NAME, a, .limited(4096));
    defer a.free(before);
    try std.testing.expectEqual(FILE_BYTES, before.len);
    const legacy = try std.json.parseFromSlice(LockRecord, a, before[0..PRESENCE_OFFSET], .{});
    defer legacy.deinit();
    try std.testing.expectEqual(platform_process.currentPid(), legacy.value.pid);
    try std.testing.expect(std.mem.indexOfScalar(u8, before[0..PRESENCE_OFFSET], 0) == null);

    const phases = [_]Phase{ .syncing, .idle, .yielding, .{ .busy = .run }, .{ .busy = .compact }, .{ .busy = .awaiting_user }, .{ .busy = .background_job }, .{ .busy = .migrating } };
    for (phases, 0..) |phase, index| {
        const presence: Presence = .{
            .product = .init("metawork"),
            .phase = phase,
            .phase_wall_ns = 7,
            .wakeups = @intCast(index),
            .handoff = index % 2 == 0,
        };
        try held.publish(&presence);
        const holder = (try probe(dir)).held.process;
        try std.testing.expectEqual(held.acquired_wall_ns, holder.acquired_wall_ns);
        try std.testing.expectEqualDeep(presence, holder.presence.?);
    }
    const after = try tmp.dir.readFileAlloc(std.testing.io, FILE_NAME, a, .limited(4096));
    defer a.free(after);
    try std.testing.expectEqualStrings(before[0..PRESENCE_OFFSET], after[0..PRESENCE_OFFSET]);
}

test "a product name of the longest allowed length fits the lock file however it is escaped" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    const longest = "\"" ** MAX_PRODUCT_BYTES;
    const presence: Presence = .{
        .product = .init(longest),
        .phase = .{ .busy = .background_job },
        .phase_wall_ns = std.math.maxInt(i64),
        .wakeups = std.math.maxInt(u32),
    };
    var held = try SessionLock.acquireWith(dir, .{ .presence = presence });
    defer held.release();
    try std.testing.expectEqualDeep(presence, (try probe(dir)).held.process.presence.?);
}

test "probe tells a held lock from a released, a missing and an unreadable one, and changes nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    const a = std.testing.allocator;
    try std.testing.expectEqual(Occupant.free, try probe(dir));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, FILE_NAME, .{}));

    var held = try SessionLock.acquire(dir);
    const before = try tmp.dir.readFileAlloc(std.testing.io, FILE_NAME, a, .limited(4096));
    defer a.free(before);
    try std.testing.expectEqualStrings(DEFAULT_PRODUCT, (try probe(dir)).held.process.presence.?.product.slice());
    held.release();
    try std.testing.expectEqual(Occupant.free, try probe(dir));
    const after = try tmp.dir.readFileAlloc(std.testing.io, FILE_NAME, a, .limited(4096));
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);

    held = try SessionLock.acquire(dir);
    defer held.release();
    try pfs.setSize(held.fd, RECORD_BYTES);
    try std.testing.expectEqual(@as(?Presence, null), (try probe(dir)).held.process.presence);
    try pfs.setSize(held.fd, 0);
    try std.testing.expectEqualDeep(Occupant{ .held = .unknown }, try probe(dir));
}

test "a lock left by another holder's description is not read as this holder's" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    var held = try SessionLock.acquireWith(dir, .{ .presence = .{ .product = .init("metawork") } });
    defer held.release();
    const acquired = held.acquired_wall_ns;
    held.acquired_wall_ns += 1;
    try held.publish(&.{ .product = .init("someone else") });
    held.acquired_wall_ns = acquired;
    try std.testing.expectEqual(@as(?Presence, null), (try probe(dir)).held.process.presence);
}

test "acquire outwaits a short hold and reports a long one within its limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    const Holder = struct {
        const WAITS = 3;
        var held: SessionLock = .{};
        var waits: usize = 0;

        fn letGoOnLastWait() void {
            waits += 1;
            if (waits == WAITS) held.release();
        }
    };
    try std.testing.expectEqual(ACQUIRE_WAIT_MS, (AcquireOptions{}).wait_ms);
    Holder.waits = 0;
    Holder.held = try SessionLock.acquire(dir);
    defer Holder.held.release();
    testing_hooks.while_waiting = Holder.letGoOnLastWait;
    defer testing_hooks.while_waiting = null;
    var waited = try SessionLock.acquireWith(dir, .{ .wait_ms = TEST_WAIT_MS });
    defer waited.release();
    try std.testing.expectEqual(@as(usize, Holder.WAITS), Holder.waits);
    testing_hooks.while_waiting = null;
    const began = util_time.nowMs();
    try std.testing.expectError(error.SessionAlreadyOpen, SessionLock.acquire(dir));
    try std.testing.expect(util_time.nowMs() - began >= ACQUIRE_WAIT_MS);
    try std.testing.expectError(error.SessionAlreadyOpen, RemovalLock.acquireForRemoval(std.testing.allocator, dir));
}

test "describeConflict names the product, and says so when the session is only being moved" {
    var buf: [MAX_CONFLICT_BYTES]u8 = undefined;
    const elsewhere: LockOwner = .{ .pid = 1, .acquired_wall_ns = 0, .presence = .{ .product = .init("metawork") } };
    const named = describeConflict(&buf, .{ .process = elsewhere });
    try std.testing.expect(std.mem.startsWith(u8, named, "session is in use in metawork (pid 1); session is already open in another process"));
    var moving = elsewhere;
    moving.presence.?.phase = .{ .busy = .migrating };
    try std.testing.expect(std.mem.indexOf(u8, describeConflict(&buf, .{ .process = moving }), "being moved") != null);
    const legacy = describeConflict(&buf, .{ .process = .{ .pid = 1, .acquired_wall_ns = 0 } });
    try std.testing.expect(std.mem.startsWith(u8, legacy, "session is already open in another process (pid 1)"));
}

test "a session someone asked to take over is kept for them, even when they ask between the check and the lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    const Late = struct {
        var id: session_handoff.RequestId = undefined;
        fn ask(session_dir: []const u8) void {
            testing_hooks.before_lock = null;
            id = session_handoff.submit(session_dir, .init("metawork")) catch unreachable;
        }
    };
    testing_hooks.before_lock = Late.ask;
    defer testing_hooks.before_lock = null;
    try std.testing.expectError(error.HandoffInProgress, SessionLock.acquire(dir));
    try std.testing.expectEqual(Occupant.free, try probe(dir));
    try std.testing.expectError(error.HandoffInProgress, SessionLock.acquire(dir));
    try std.testing.expectError(error.HandoffInProgress, RemovalLock.acquireForRemoval(std.testing.allocator, dir));
    var taken = try SessionLock.acquireWith(dir, .{ .own_requests = &.{Late.id} });
    defer taken.release();
    session_handoff.clear(dir, &.{Late.id});
    try std.testing.expect(session_handoff.readRequest(dir) == null);
}

test "an opener never fails because another process is only looking" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    const Onlooker = struct {
        dir: []const u8,
        stop: std.atomic.Value(bool) = .init(false),
        failed: std.atomic.Value(bool) = .init(false),

        fn look(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                _ = probe(self.dir) catch self.failed.store(true, .release);
                util_time.sleepMs(1);
            }
        }
    };
    var onlooker: Onlooker = .{ .dir = dir };
    const thread = try std.Thread.spawn(.{}, Onlooker.look, .{&onlooker});
    defer thread.join();
    defer onlooker.stop.store(true, .release);
    for (0..1000) |_| {
        var lock = try SessionLock.acquireWith(dir, .{ .wait_ms = TEST_WAIT_MS });
        lock.release();
    }
    try std.testing.expect(!onlooker.failed.load(.acquire));
}

test "a lock its holder let go of is free at once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    for (0..100) |_| {
        var lock = try SessionLock.acquire(dir);
        try std.testing.expect((try probe(dir)) == .held);
        lock.release();
        try std.testing.expectEqual(Occupant.free, try probe(dir));
    }
}
