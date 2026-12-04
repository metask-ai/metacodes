const std = @import("std");
const sdk = @import("agentcore-sdk");
const wire = sdk.types;
const pfs = @import("platform").fs;
const files = @import("metacodes-base").util.fs;

pub const filename = "agentcore.checkpoint";
pub const max_bytes = 64 * 1024 * 1024;
pub const Error = error{ OutOfMemory, Busy, Refused, CheckpointIo, CheckpointPersistenceUnavailable };

pub fn limits() wire.CheckpointLimitsV1 {
    var result = std.mem.zeroes(wire.CheckpointLimitsV1);
    result.struct_size = @sizeOf(wire.CheckpointLimitsV1);
    result.hard_bytes = max_bytes;
    result.max_section_bytes = max_bytes;
    result.max_string_bytes = 16 * 1024 * 1024;
    result.max_messages = 1024 * 1024;
    result.max_blocks_per_message = 1024 * 1024;
    result.chunk_bytes = 64 * 1024;
    return result;
}

pub fn validSessionId(id: []const u8) bool {
    if (id.len != 24) return false;
    for (id) |byte| if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) return false;
    return true;
}

pub const File = struct {
    gpa: std.mem.Allocator,
    path: []u8,

    pub fn init(gpa: std.mem.Allocator, directory: []const u8) std.mem.Allocator.Error!File {
        return .{ .gpa = gpa, .path = try std.fs.path.join(gpa, &.{ directory, filename }) };
    }

    pub fn deinit(self: *File) void {
        self.gpa.free(self.path);
    }

    pub fn load(self: *const File) error{ OutOfMemory, CheckpointIo, NotFound }![]u8 {
        const path = try self.gpa.dupeZ(u8, self.path);
        defer self.gpa.free(path);
        var flags: pfs.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true };
        if (@import("builtin").os.tag != .windows) flags.NONBLOCK = true;
        const fd = pfs.open(path.ptr, flags, 0);
        if (fd < 0) return if (pfs.lastErrnoIs(.NOENT)) error.NotFound else error.CheckpointIo;
        defer pfs.close(fd);
        const info = pfs.fileInfo(fd) catch return error.CheckpointIo;
        if (!info.is_regular or info.size > max_bytes) return error.CheckpointIo;
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(self.gpa);
        var buffer: [64 * 1024]u8 = undefined;
        while (true) {
            const count = pfs.read(fd, &buffer);
            if (count < 0 and pfs.lastErrnoIs(.INTR)) continue;
            if (count < 0) return error.CheckpointIo;
            if (count == 0) break;
            const n: usize = @intCast(count);
            if (n > max_bytes - bytes.items.len) return error.CheckpointIo;
            try bytes.appendSlice(self.gpa, buffer[0..n]);
        }
        return bytes.toOwnedSlice(self.gpa);
    }

    pub fn save(self: *const File, api: sdk.Api, session: *wire.SessionHandle) Error!void {
        const export_state = api.sessionControl().exportState() orelse return error.CheckpointPersistenceUnavailable;
        var buffer: Buffer = .{ .gpa = self.gpa };
        defer buffer.bytes.deinit(self.gpa);
        var sink = std.mem.zeroes(wire.CheckpointSinkV1);
        sink.struct_size = @sizeOf(wire.CheckpointSinkV1);
        sink.ctx = &buffer;
        sink.write = Buffer.write;
        var bounds = limits();
        var config = std.mem.zeroes(wire.CheckpointExportConfigV1);
        config.struct_size = @sizeOf(wire.CheckpointExportConfigV1);
        config.limits = &bounds;
        config.sink = &sink;
        var result = std.mem.zeroes(wire.CheckpointExportResultV1);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer api.bufferRelease()(&diagnostic);
        try check(export_state(session, &config, &result, &diagnostic));
        files.writeAtomicPrivate(self.gpa, self.path, buffer.bytes.items) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.CheckpointIo,
        };
    }
};

pub fn restore(api: sdk.Api, runtime: *wire.RuntimeHandle, host: *const wire.SessionHostConfigV1, callbacks: *const wire.SessionCallbacksV1, bytes: []const u8, out: *?*wire.SessionHandle, report: *wire.OwnedBytesV1, diagnostic: *wire.OwnedBytesV1) u32 {
    return restoreWithRecording(api, runtime, host, callbacks, bytes, false, out, report, diagnostic);
}

pub fn restorePersisted(api: sdk.Api, runtime: *wire.RuntimeHandle, host: *const wire.SessionHostConfigV1, callbacks: *const wire.SessionCallbacksV1, bytes: []const u8, out: *?*wire.SessionHandle, report: *wire.OwnedBytesV1, diagnostic: *wire.OwnedBytesV1) u32 {
    return restoreWithRecording(api, runtime, host, callbacks, bytes, true, out, report, diagnostic);
}

fn restoreWithRecording(api: sdk.Api, runtime: *wire.RuntimeHandle, host: *const wire.SessionHostConfigV1, callbacks: *const wire.SessionCallbacksV1, bytes: []const u8, record: bool, out: *?*wire.SessionHandle, report: *wire.OwnedBytesV1, diagnostic: *wire.OwnedBytesV1) u32 {
    var input: Reader = .{ .bytes = bytes };
    var source = std.mem.zeroes(wire.CheckpointSourceV1);
    source.struct_size = @sizeOf(wire.CheckpointSourceV1);
    source.ctx = &input;
    source.read = Reader.read;
    var bounds = limits();
    var config = std.mem.zeroes(wire.SessionRestoreConfigV1);
    config.struct_size = @sizeOf(wire.SessionRestoreConfigV1);
    config.host = host;
    config.source = &source;
    config.limits = &bounds;
    if (record) {
        const initialize = api.sessionControl().initialize() orelse return wire.STATUS_CHECKPOINT_UNSUPPORTED;
        var initial = std.mem.zeroes(wire.SessionInitializeConfigV1);
        initial.struct_size = @sizeOf(wire.SessionInitializeConfigV1);
        initial.restore_config = &config;
        initial.restore_transcript = 1;
        return initialize(runtime, &initial, callbacks, out, report, diagnostic);
    }
    return api.sessionControl().restore()(runtime, &config, callbacks, out, report, diagnostic);
}

pub fn legacyGoal(gpa: std.mem.Allocator, directory: []const u8) Error!?[]u8 {
    var file: File = .{ .gpa = gpa, .path = try std.fs.path.join(gpa, &.{ directory, "goal.json" }) };
    defer file.deinit();
    const bytes = file.load() catch |err| return switch (err) {
        error.NotFound => null,
        error.OutOfMemory => error.OutOfMemory,
        else => error.CheckpointIo,
    };
    defer gpa.free(bytes);
    var parsed = std.json.parseFromSlice(sdk.protocol.Goal, gpa, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Refused;
    defer parsed.deinit();
    sdk.protocol.validateGoal(parsed.value) catch return error.Refused;
    return try std.json.Stringify.valueAlloc(gpa, sdk.protocol.GoalDocument{ .goal = parsed.value }, .{});
}

fn check(status: u32) Error!void {
    return switch (status) {
        wire.STATUS_OK => {},
        wire.STATUS_BUSY => error.Busy,
        wire.STATUS_OUT_OF_MEMORY => error.OutOfMemory,
        wire.STATUS_CHECKPOINT_IO => error.CheckpointIo,
        else => error.Refused,
    };
}

const Buffer = struct {
    gpa: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, chunk: wire.BytesViewV1) callconv(.c) u32 {
        const self: *Buffer = @ptrCast(@alignCast(raw.?));
        const bytes = sdk.borrowedBytes(chunk) catch return wire.CHECKPOINT_IO_FAILED;
        if (bytes.len > max_bytes - self.bytes.items.len) return wire.CHECKPOINT_IO_FAILED;
        self.bytes.appendSlice(self.gpa, bytes) catch return wire.CHECKPOINT_IO_FAILED;
        return wire.CHECKPOINT_IO_OK;
    }
};

const Reader = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn read(raw: ?*anyopaque, destination: ?[*]u8, capacity: u64, out_len: ?*u64) callconv(.c) u32 {
        const self: *Reader = @ptrCast(@alignCast(raw.?));
        const count: usize = @intCast(@min(capacity, self.bytes.len - self.offset));
        if (count > 0) @memcpy(destination.?[0..count], self.bytes[self.offset..][0..count]);
        self.offset += count;
        out_len.?.* = count;
        return wire.CHECKPOINT_IO_OK;
    }
};
