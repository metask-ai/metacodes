const std = @import("std");
const pfs = @import("platform").fs;
const platform_process = @import("platform").process;
const util_time = @import("metacodes-base").util.time;
const session_id = @import("metacodes-kernel").session_id;
const session_lock = @import("session_lock.zig");

const Product = session_lock.Product;

pub const REQUEST_NAME = "handoff.request";
pub const REPLY_NAME = "handoff.reply";
pub const LIFETIME_NS: i128 = 15 * std.time.ns_per_s;
pub const CLOCK_TOLERANCE_NS: i128 = 5 * std.time.ns_per_s;
const SCHEMA_VERSION = "metacodes.session_handoff.v1";
const MAX_FILE_BYTES: usize = 512;

pub const RequestId = struct {
    bytes: [16]u8,

    pub fn gen() RequestId {
        const source = session_id.gen();
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(source.asSlice(), &digest, .{});
        return .{ .bytes = std.fmt.bytesToHex(digest[0..8].*, .lower) };
    }

    pub fn fromSlice(text: []const u8) ?RequestId {
        if (text.len != 16) return null;
        for (text) |c| switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return null,
        };
        return .{ .bytes = text[0..16].* };
    }

    pub fn slice(self: *const RequestId) []const u8 {
        return &self.bytes;
    }

    pub fn eql(a: RequestId, b: RequestId) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }

    pub fn isAmong(self: RequestId, ids: []const RequestId) bool {
        for (ids) |id| if (self.eql(id)) return true;
        return false;
    }
};

pub const RefusalReason = enum {
    run,
    compact,
    awaiting_user,
    background_job,
    share_copy_unsaved,
    host_queue,
    host_busy,
};

pub const Request = struct {
    id: RequestId,
    product: Product,
    pid: i64,
    requested_wall_ns: i128,
};

pub const Reply = struct {
    id: RequestId,
    reason: RefusalReason,
    replied_wall_ns: i128,
};

pub const RequestError = error{ RequestPending, WriteFailed, PathTooLong };

const RequestRecord = struct {
    schema_version: []const u8 = SCHEMA_VERSION,
    kind: enum { request } = .request,
    request_id: []const u8,
    requester_product: []const u8,
    requester_pid: i64,
    requested_wall_ns: i128,
};

const ReplyRecord = struct {
    schema_version: []const u8 = SCHEMA_VERSION,
    kind: enum { reply } = .reply,
    request_id: []const u8,
    reason: RefusalReason,
    replied_wall_ns: i128,
};

const Path = struct {
    bytes: [std.fs.max_path_bytes + 1]u8,

    fn of(session_dir: []const u8, name: []const u8, suffix: []const u8) error{PathTooLong}!Path {
        var path: Path = .{ .bytes = undefined };
        _ = std.fmt.bufPrintZ(&path.bytes, "{s}/{s}{s}", .{ session_dir, name, suffix }) catch return error.PathTooLong;
        return path;
    }

    fn z(self: *const Path) [*:0]const u8 {
        return @ptrCast(&self.bytes);
    }
};

const Content = struct {
    bytes: [MAX_FILE_BYTES + 1]u8 = undefined,
    len: usize = 0,

    fn read(path: *const Path) ?Content {
        const fd = pfs.openReadSharedNoFollow(path.z());
        if (fd < 0) return null;
        defer pfs.close(fd);
        var content: Content = .{};
        while (content.len < content.bytes.len) {
            const n = pfs.read(fd, content.bytes[content.len..]);
            if (n < 0) {
                if (pfs.lastErrnoIs(.INTR)) continue;
                return .{};
            }
            if (n == 0) break;
            content.len += @intCast(n);
        }
        return content;
    }

    fn parse(self: *const Content, comptime Record: type, arena: std.mem.Allocator) ?Record {
        if (self.len > MAX_FILE_BYTES) return null;
        const record = std.json.parseFromSliceLeaky(Record, arena, self.bytes[0..self.len], .{
            .ignore_unknown_fields = false,
            .duplicate_field_behavior = .@"error",
        }) catch return null;
        return if (std.mem.eql(u8, record.schema_version, SCHEMA_VERSION)) record else null;
    }

    fn request(self: *const Content) ?Request {
        var scratch: [2 * MAX_FILE_BYTES]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&scratch);
        const record = self.parse(RequestRecord, fixed.allocator()) orelse return null;
        if (!isCurrent(record.requested_wall_ns)) return null;
        if (record.requester_product.len == 0 or record.requester_product.len > session_lock.MAX_PRODUCT_BYTES) return null;
        return .{
            .id = RequestId.fromSlice(record.request_id) orelse return null,
            .product = .init(record.requester_product),
            .pid = record.requester_pid,
            .requested_wall_ns = record.requested_wall_ns,
        };
    }

    fn reply(self: *const Content) ?Reply {
        var scratch: [2 * MAX_FILE_BYTES]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&scratch);
        const record = self.parse(ReplyRecord, fixed.allocator()) orelse return null;
        if (!isCurrent(record.replied_wall_ns)) return null;
        return .{
            .id = RequestId.fromSlice(record.request_id) orelse return null,
            .reason = record.reason,
            .replied_wall_ns = record.replied_wall_ns,
        };
    }
};

fn isCurrent(stamp_wall_ns: i128) bool {
    const age = util_time.nowWallNs() - stamp_wall_ns;
    return age >= -CLOCK_TOLERANCE_NS and age <= LIFETIME_NS;
}

pub fn readRequest(session_dir: []const u8) ?Request {
    const path = Path.of(session_dir, REQUEST_NAME, "") catch return null;
    const content = Content.read(&path) orelse return null;
    return content.request();
}

pub fn readReply(session_dir: []const u8) ?Reply {
    const path = Path.of(session_dir, REPLY_NAME, "") catch return null;
    const content = Content.read(&path) orelse return null;
    return content.reply();
}

pub fn isReservedForOther(session_dir: []const u8, own_requests: []const RequestId) bool {
    const request = readRequest(session_dir) orelse return false;
    return !request.id.isAmong(own_requests);
}

pub fn submit(session_dir: []const u8, product: Product) RequestError!RequestId {
    const path = try Path.of(session_dir, REQUEST_NAME, "");
    if (Content.read(&path)) |existing| {
        if (existing.request() != null) return error.RequestPending;
        remove(session_dir, REQUEST_NAME, .expired);
    }
    remove(session_dir, REPLY_NAME, .any);
    const id = RequestId.gen();
    const installed = try install(session_dir, REQUEST_NAME, &id, RequestRecord{
        .request_id = id.slice(),
        .requester_product = product.slice(),
        .requester_pid = platform_process.currentPid(),
        .requested_wall_ns = util_time.nowWallNs(),
    });
    return if (installed) id else error.RequestPending;
}

pub fn withdraw(session_dir: []const u8, id: RequestId) void {
    remove(session_dir, REQUEST_NAME, .{ .request = id });
}

pub fn refuse(session_dir: []const u8, id: RequestId, reason: RefusalReason) void {
    remove(session_dir, REPLY_NAME, .any);
    _ = install(session_dir, REPLY_NAME, &id, ReplyRecord{
        .request_id = id.slice(),
        .reason = reason,
        .replied_wall_ns = util_time.nowWallNs(),
    }) catch {};
    withdraw(session_dir, id);
}

pub fn clear(session_dir: []const u8, own_requests: []const RequestId) void {
    const path = Path.of(session_dir, REQUEST_NAME, "") catch return;
    if (Content.read(&path)) |content| {
        const removal: Removal = if (content.request()) |request|
            if (request.id.isAmong(own_requests)) .{ .request = request.id } else return
        else
            .expired;
        remove(session_dir, REQUEST_NAME, removal);
    }
    remove(session_dir, REPLY_NAME, .any);
}

const Removal = union(enum) {
    any,
    expired,
    request: RequestId,

    fn covers(self: Removal, content: *const Content) bool {
        return switch (self) {
            .any => true,
            .expired => content.request() == null,
            .request => |id| if (content.request()) |request| request.id.eql(id) else true,
        };
    }
};

const testing_hooks = struct {
    var before_removal: ?*const fn (session_dir: []const u8) void = null;
};

fn remove(session_dir: []const u8, name: []const u8, removal: Removal) void {
    if (@import("builtin").is_test) if (testing_hooks.before_removal) |hook| hook(session_dir);
    const path = Path.of(session_dir, name, "") catch return;
    const token = RequestId.gen();
    var suffix: [20]u8 = undefined;
    const aside = Path.of(session_dir, name, std.fmt.bufPrint(&suffix, ".{s}", .{token.slice()}) catch return) catch return;
    if (pfs.renameReplace(path.z(), aside.z()) != 0) return;
    if (Content.read(&aside)) |content| if (!removal.covers(&content)) {
        _ = pfs.installNoReplace(aside.z(), path.z()) catch {
            _ = writeNew(&path, content.bytes[0..content.len]) catch {};
        };
        if (pfs.exists(aside.z())) pfs.unlinkPath(aside.z()) catch {};
        return;
    };
    pfs.unlinkPath(aside.z()) catch {};
}

fn install(session_dir: []const u8, name: []const u8, id: *const RequestId, record: anytype) error{ WriteFailed, PathTooLong }!bool {
    var buf: [MAX_FILE_BYTES]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    std.json.Stringify.value(record, .{}, &writer) catch return error.WriteFailed;
    const path = try Path.of(session_dir, name, "");
    var suffix: [20]u8 = undefined;
    const staged = try Path.of(session_dir, name, std.fmt.bufPrint(&suffix, ".{s}", .{id.slice()}) catch return error.WriteFailed);
    if (!try writeNew(&staged, writer.buffered())) return error.WriteFailed;
    defer if (pfs.exists(staged.z())) pfs.unlinkPath(staged.z()) catch {};
    return switch (pfs.installNoReplace(staged.z(), path.z()) catch return writeNew(&path, writer.buffered())) {
        .linked, .moved => true,
        .already_exists => false,
    };
}

fn writeNew(path: *const Path, bytes: []const u8) error{WriteFailed}!bool {
    const fd = pfs.open(path.z(), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
    if (fd < 0) return if (pfs.lastErrnoIs(.EXIST)) false else error.WriteFailed;
    const written = pfs.writeAll(fd, bytes);
    pfs.close(fd);
    if (written) return true;
    pfs.unlinkPath(path.z()) catch {};
    return error.WriteFailed;
}

const TestDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.fs.max_path_bytes]u8,
    len: usize,

    fn init(self: *TestDir) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.len = try self.tmp.dir.realPath(std.testing.io, &self.buffer);
    }

    fn path(self: *const TestDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn write(self: *TestDir, name: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes });
    }

    fn requestText(buf: []u8, id: []const u8, stamp: i128) ![]const u8 {
        return std.fmt.bufPrint(buf, "{{\"schema_version\":\"{s}\",\"kind\":\"request\",\"request_id\":\"{s}\",\"requester_product\":\"metawork\",\"requester_pid\":1,\"requested_wall_ns\":{d}}}", .{ SCHEMA_VERSION, id, stamp });
    }

    fn expectEntries(self: *TestDir, expected: usize) !void {
        var dir = try std.Io.Dir.openDirAbsolute(std.testing.io, self.path(), .{ .iterate = true });
        defer dir.close(std.testing.io);
        var entries = dir.iterate();
        var count: usize = 0;
        while (try entries.next(std.testing.io)) |_| count += 1;
        try std.testing.expectEqual(expected, count);
    }
};

test "one request is pending at a time, only its own id withdraws it, and a refusal answers and removes it" {
    var dir: TestDir = undefined;
    try dir.init();
    defer dir.tmp.cleanup();
    const first = try submit(dir.path(), .init("metawork"));
    const seen = readRequest(dir.path()).?;
    try std.testing.expect(seen.id.eql(first));
    try std.testing.expectEqualStrings("metawork", seen.product.slice());
    try std.testing.expectEqual(platform_process.currentPid(), seen.pid);
    try std.testing.expectError(error.RequestPending, submit(dir.path(), .default));
    try std.testing.expect(isReservedForOther(dir.path(), &.{}));
    try std.testing.expect(!isReservedForOther(dir.path(), &.{ .gen(), first }));

    withdraw(dir.path(), .gen());
    try std.testing.expect(readRequest(dir.path()).?.id.eql(first));
    refuse(dir.path(), first, .background_job);
    try std.testing.expect(readRequest(dir.path()) == null);
    const answer = readReply(dir.path()).?;
    try std.testing.expect(answer.id.eql(first));
    try std.testing.expectEqual(RefusalReason.background_job, answer.reason);

    const second = try submit(dir.path(), .default);
    try std.testing.expect(readReply(dir.path()) == null);
    clear(dir.path(), &.{});
    try std.testing.expect(readRequest(dir.path()).?.id.eql(second));
    clear(dir.path(), &.{second});
    try dir.expectEntries(0);
}

test "a request that is too old, from the future or not understood counts as absent, stays on disk for readers, and gives way to a new one" {
    var dir: TestDir = undefined;
    try dir.init();
    defer dir.tmp.cleanup();
    const now = util_time.nowWallNs();
    var buf: [1024]u8 = undefined;
    const Sample = struct { id: []const u8 = "0123456789abcdef", stamp: i128, tail: []const u8 = "" };
    for ([_]Sample{
        .{ .stamp = now - LIFETIME_NS - std.time.ns_per_s },
        .{ .stamp = now + CLOCK_TOLERANCE_NS + 60 * std.time.ns_per_s },
        .{ .stamp = now, .id = "not hexadecimal!" },
        .{ .stamp = now, .tail = "trailing" },
        .{ .stamp = now, .tail = " " ** MAX_FILE_BYTES },
    }) |sample| {
        const text = try TestDir.requestText(&buf, sample.id, sample.stamp);
        const whole = try std.mem.concat(std.testing.allocator, u8, &.{ text, sample.tail });
        defer std.testing.allocator.free(whole);
        try dir.write(REQUEST_NAME, whole);
        try std.testing.expect(readRequest(dir.path()) == null);
        try std.testing.expect(!isReservedForOther(dir.path(), &.{}));
        const kept = try dir.tmp.dir.readFileAlloc(std.testing.io, REQUEST_NAME, std.testing.allocator, .limited(4096));
        defer std.testing.allocator.free(kept);
        try std.testing.expectEqualStrings(whole, kept);
        const id = try submit(dir.path(), .default);
        withdraw(dir.path(), id);
        try dir.expectEntries(0);
    }
}

test "removing an expired request spares the one that replaced it in between" {
    var dir: TestDir = undefined;
    try dir.init();
    defer dir.tmp.cleanup();
    var buf: [1024]u8 = undefined;
    try dir.write(REQUEST_NAME, try TestDir.requestText(&buf, "0123456789abcdef", util_time.nowWallNs() - 2 * LIFETIME_NS));
    const Replacement = struct {
        fn write(session_dir: []const u8) void {
            testing_hooks.before_removal = null;
            var inner: [1024]u8 = undefined;
            const text = TestDir.requestText(&inner, "fedcba9876543210", util_time.nowWallNs()) catch unreachable;
            const path = Path.of(session_dir, REQUEST_NAME, "") catch unreachable;
            pfs.unlinkPath(path.z()) catch unreachable;
            std.debug.assert(writeNew(&path, text) catch unreachable);
        }
    };
    testing_hooks.before_removal = Replacement.write;
    defer testing_hooks.before_removal = null;
    try std.testing.expectError(error.RequestPending, submit(dir.path(), .default));
    try std.testing.expectEqualStrings("fedcba9876543210", readRequest(dir.path()).?.id.slice());
    try dir.expectEntries(1);
}
