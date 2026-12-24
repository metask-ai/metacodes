const std = @import("std");
const pfs = @import("platform").fs;
const files = @import("metacodes-base").util.fs;

pub const max_bytes = 64 * 1024 * 1024;
pub const Error = error{ CheckpointIo, OutOfMemory, NotFound };
const magic = "MCKSPL01";
const manifest_header = magic.len + 1 + 8 + 32;

pub fn lock(gpa: std.mem.Allocator, path: []const u8) Error!c_int {
    const name = try std.fmt.allocPrintSentinel(gpa, "{s}.lck", .{path}, 0);
    defer gpa.free(name);
    var flags: pfs.O = .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true };
    if (@import("builtin").os.tag != .windows) flags.NONBLOCK = true;
    const fd = pfs.open(name.ptr, flags, 0o600);
    if (fd < 0) return if (pfs.lastErrnoIs(.NOENT)) error.NotFound else error.CheckpointIo;
    errdefer pfs.close(fd);
    const info = pfs.fileInfo(fd) catch return error.CheckpointIo;
    if (!info.is_regular) return error.CheckpointIo;
    pfs.lockFirstByte(fd) catch return error.CheckpointIo;
    return fd;
}

fn openRead(gpa: std.mem.Allocator, path: []const u8) Error!c_int {
    const name = try gpa.dupeZ(u8, path);
    defer gpa.free(name);
    var flags: pfs.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true };
    if (@import("builtin").os.tag != .windows) flags.NONBLOCK = true;
    const fd = pfs.open(name.ptr, flags, 0);
    if (fd < 0) return if (pfs.lastErrnoIs(.NOENT)) error.NotFound else error.CheckpointIo;
    return fd;
}

fn read(fd: c_int, bytes: []u8) error{CheckpointIo}!usize {
    while (true) {
        const n = pfs.read(fd, bytes);
        if (n < 0 and pfs.lastErrnoIs(.INTR)) continue;
        return if (n < 0) error.CheckpointIo else @intCast(n);
    }
}

fn readAll(fd: c_int, bytes: []u8) error{CheckpointIo}!void {
    var at: usize = 0;
    while (at < bytes.len) {
        const n = try read(fd, bytes[at..]);
        if (n == 0) return error.CheckpointIo;
        at += n;
    }
}

fn slotPath(gpa: std.mem.Allocator, path: []const u8, slot: u1) ![:0]u8 {
    return std.fmt.allocPrintSentinel(gpa, "{s}.messages.{d}", .{ path, slot }, 0);
}

pub const Commit = struct {
    digest: [32]u8,
    slot: ?u1,
    bytes: usize,
};

pub fn currentCommit(gpa: std.mem.Allocator, path: []const u8) Error!?Commit {
    var stored = Stored.openImpl(gpa, path, true) catch |err| return if (err == error.NotFound) null else err;
    defer stored.deinit();
    return .{ .digest = stored.digest, .slot = stored.slot, .bytes = stored.remaining };
}

pub const Stored = struct {
    gpa: std.mem.Allocator,
    fd: c_int,
    prefix: []u8 = &.{},
    offset: usize = 0,
    remaining: usize,
    digest: [32]u8 = undefined,
    tail_offset: usize = 32,
    slot: ?u1 = null,
    guard: ?c_int = null,

    pub fn open(gpa: std.mem.Allocator, path: []const u8) Error!Stored {
        return openImpl(gpa, path, false);
    }

    fn openImpl(gpa: std.mem.Allocator, path: []const u8, locked: bool) Error!Stored {
        const fd = try openRead(gpa, path);
        var result: Stored = .{ .gpa = gpa, .fd = fd, .remaining = 0 };
        errdefer result.deinit();
        const info = pfs.fileInfo(fd) catch return error.CheckpointIo;
        if (!info.is_regular or info.size > max_bytes + manifest_header) return error.CheckpointIo;
        var marker: [magic.len]u8 = undefined;
        if (info.size >= marker.len) try readAll(fd, &marker);
        if (info.size < marker.len or !std.mem.eql(u8, &marker, magic)) {
            if (info.size > max_bytes) return error.CheckpointIo;
            if (info.size >= result.digest.len) {
                if (pfs.lseek(fd, -32, .end) < 0) return error.CheckpointIo;
                try readAll(fd, &result.digest);
            } else result.digest = [_]u8{0} ** 32;
            if (pfs.lseek(fd, 0, .set) != 0) return error.CheckpointIo;
            result.remaining = @intCast(info.size);
            return result;
        }
        if (!locked) {
            pfs.close(result.fd);
            result.fd = -1;
            const guard = try lock(gpa, path);
            errdefer pfs.close(guard);
            var pinned = try openImpl(gpa, path, true);
            pinned.guard = guard;
            return pinned;
        }
        if (info.size < manifest_header) return error.CheckpointIo;
        var fields: [manifest_header - magic.len]u8 = undefined;
        try readAll(fd, &fields);
        result.slot = std.math.cast(u1, fields[0]) orelse return error.CheckpointIo;
        const message_bytes = std.mem.readInt(u64, fields[1..9], .little);
        const prefix_bytes = info.size - manifest_header;
        if (prefix_bytes + 32 > max_bytes or message_bytes > max_bytes - prefix_bytes - 32) return error.CheckpointIo;
        result.digest = fields[9..41].*;
        result.tail_offset = 0;
        result.prefix = try gpa.alloc(u8, @intCast(prefix_bytes));
        try readAll(fd, result.prefix);
        const name = try slotPath(gpa, path, result.slot.?);
        defer gpa.free(name);
        const log = openRead(gpa, name) catch |err| return if (err == error.NotFound) error.CheckpointIo else err;
        pfs.close(fd);
        result.fd = log;
        const log_info = pfs.fileInfo(log) catch return error.CheckpointIo;
        if (!log_info.is_regular or log_info.size < message_bytes) return error.CheckpointIo;
        result.remaining = @intCast(message_bytes);
        return result;
    }

    pub fn deinit(self: *Stored) void {
        if (self.fd >= 0) pfs.close(self.fd);
        if (self.guard) |guard| pfs.close(guard);
        self.gpa.free(self.prefix);
        self.fd = -1;
        self.guard = null;
        self.prefix = &.{};
    }

    pub fn next(self: *Stored, out: []u8) error{CheckpointIo}!usize {
        if (self.offset < self.prefix.len) {
            const n = @min(out.len, self.prefix.len - self.offset);
            @memcpy(out[0..n], self.prefix[self.offset..][0..n]);
            self.offset += n;
            return n;
        }
        if (self.remaining > 0) {
            const n = try read(self.fd, out[0..@min(out.len, self.remaining)]);
            if (n == 0 and out.len > 0) return error.CheckpointIo;
            self.remaining -= n;
            return n;
        }
        const n = @min(out.len, self.digest.len - self.tail_offset);
        @memcpy(out[0..n], self.digest[self.tail_offset..][0..n]);
        self.tail_offset += n;
        return n;
    }
};

fn atomic(gpa: std.mem.Allocator, path: []const u8, bytes: []const u8) error{ CheckpointIo, OutOfMemory }!void {
    files.writeAtomicPrivate(gpa, path, bytes) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.CheckpointIo;
}

pub fn publish(gpa: std.mem.Allocator, path: []const u8, previous: ?Commit, reused: u64, prefix: []const u8, suffix: []const u8, digest: [32]u8) error{ CheckpointIo, OutOfMemory }!void {
    const old_slot = if (previous) |old| old.slot else null;
    const slot: u1 = if (reused > 0) old_slot orelse return error.CheckpointIo else if (old_slot) |old| old ^ 1 else 0;
    const name = try slotPath(gpa, path, slot);
    defer gpa.free(name);
    const obsolete = try slotPath(gpa, path, slot ^ 1);
    defer gpa.free(obsolete);
    errdefer if (reused == 0) pfs.unlinkPath(name) catch {};
    if (reused > 0) {
        if (reused != previous.?.bytes) return error.CheckpointIo;
        if (suffix.len > 0) {
            const fd = pfs.open(name.ptr, .{ .ACCMODE = .WRONLY, .NOFOLLOW = true }, 0);
            if (fd < 0) return error.CheckpointIo;
            defer pfs.close(fd);
            const info = pfs.fileInfo(fd) catch return error.CheckpointIo;
            if (!info.is_regular or info.link_count > 1 or info.size < reused) return error.CheckpointIo;
            if (info.size > reused) pfs.setSize(fd, reused) catch return error.CheckpointIo;
            if (pfs.lseek(fd, @intCast(reused), .set) != reused or !pfs.writeAll(fd, suffix)) return error.CheckpointIo;
            pfs.fsyncChecked(fd) catch return error.CheckpointIo;
        }
    } else try atomic(gpa, name, suffix);
    var manifest = try gpa.alloc(u8, manifest_header + prefix.len);
    defer gpa.free(manifest);
    @memcpy(manifest[0..magic.len], magic);
    manifest[8] = slot;
    std.mem.writeInt(u64, manifest[9..17], reused + suffix.len, .little);
    @memcpy(manifest[17..49], &digest);
    @memcpy(manifest[manifest_header..], prefix);
    try atomic(gpa, path, manifest);
    pfs.unlinkPath(obsolete) catch {};
}
