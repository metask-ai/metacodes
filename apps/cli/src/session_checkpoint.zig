const std = @import("std");
const sdk = @import("agentcore-sdk");
const wire = sdk.types;
const pfs = @import("platform").fs;
const storage = @import("checkpoint_storage.zig");
const files = @import("metacodes-base").util.fs;

pub const filename = "agentcore.checkpoint";
pub const max_bytes = storage.max_bytes;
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

    pub fn open(self: *const File) storage.Error!storage.Stored {
        return storage.Stored.open(self.gpa, self.path);
    }

    pub fn load(self: *const File) storage.Error![]u8 {
        var saved = try self.open();
        defer saved.deinit();
        const bytes = try self.gpa.alloc(u8, saved.prefix.len + saved.remaining + saved.digest.len - saved.tail_offset);
        errdefer self.gpa.free(bytes);
        var at: usize = 0;
        while (at < bytes.len) at += try saved.next(bytes[at..]);
        return bytes;
    }

    pub fn keepSuperseded(self: *const File, digest: [32]u8) Error!void {
        const kept = std.fmt.allocPrint(self.gpa, "{s}.superseded-{x}", .{ self.path, digest[0..8] }) catch return error.OutOfMemory;
        defer self.gpa.free(kept);
        const bytes = self.load() catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.CheckpointIo;
        defer self.gpa.free(bytes);
        files.writeAtomicPrivate(self.gpa, kept, bytes) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.CheckpointIo;
    }

    pub fn save(self: *const File, api: sdk.Api, session: *wire.SessionHandle, expected: ?[32]u8) Error![32]u8 {
        const export_state = api.sessionControl().exportState() orelse return error.CheckpointPersistenceUnavailable;
        if (std.fs.path.dirname(self.path)) |dir| files.mkdirParents(dir) catch return error.CheckpointIo;
        const guard = storage.lock(self.gpa, self.path) catch return error.CheckpointIo;
        defer pfs.close(guard);
        const previous = storage.currentCommit(self.gpa, self.path) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.CheckpointIo;
        if (!std.meta.eql(expected, if (previous) |old| @as(?[32]u8, old.digest) else null)) return error.Busy;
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
        if (api.sessionControl().exportIncrement()) |export_increment| {
            var messages: Buffer = .{ .gpa = self.gpa };
            defer messages.bytes.deinit(self.gpa);
            var message_sink = sink;
            message_sink.ctx = &messages;
            var reused: u64 = 0;
            const parent = if (previous) |*old| if (old.slot != null) &old.digest else null else null;
            try check(export_increment(session, &config, &message_sink, parent, &reused, &result, &diagnostic));
            if (reused > max_bytes or buffer.bytes.items.len + reused + messages.bytes.items.len + 32 != result.total_bytes) return error.CheckpointIo;
            try storage.publish(self.gpa, self.path, previous, reused, buffer.bytes.items, messages.bytes.items, result.digest);
            return result.digest;
        }
        try check(export_state(session, &config, &result, &diagnostic));
        files.writeAtomicPrivate(self.gpa, self.path, buffer.bytes.items) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.CheckpointIo,
        };
        return result.digest;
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
    return restoreSource(api, runtime, host, callbacks, &source, record, out, report, diagnostic);
}

pub const SupersededGoal = union(enum) {
    none,
    unreadable,
    kept: []u8,
};

pub fn supersededGoal(gpa: std.mem.Allocator, api: sdk.Api, runtime: *wire.RuntimeHandle, host: *const wire.SessionHostConfigV1, file: *const File) std.mem.Allocator.Error!SupersededGoal {
    const bytes = file.load() catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .unreadable;
    defer gpa.free(bytes);
    var detached = host.*;
    detached.run_journal_mode_code = wire.RUN_JOURNAL_EPHEMERAL;
    detached.team = null;
    var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
    callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
    callbacks.on_event = ignoreEvent;
    var handle: ?*wire.SessionHandle = null;
    var report = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&report);
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&diagnostic);
    if (restore(api, runtime, &detached, &callbacks, bytes, &handle, &report, &diagnostic) != wire.STATUS_OK) return .unreadable;
    defer {
        api.bufferRelease()(&diagnostic);
        _ = api.session().destroy()(handle, &diagnostic);
    }
    var encoded = std.mem.zeroes(wire.OwnedBytesV1);
    defer api.bufferRelease()(&encoded);
    api.bufferRelease()(&diagnostic);
    if (api.goal().get()(handle, &encoded, &diagnostic) != wire.STATUS_OK) return .unreadable;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var document = sdk.protocol.decodeGoalDocument(arena.allocator(), sdk.borrowedBytes(.{ .ptr = encoded.ptr, .len = encoded.len }) catch return .unreadable) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else .unreadable;
    if (document.goal == null) return .none;
    if (document.goal.?.status == .active) document.goal.?.status = .paused;
    return .{ .kept = try std.json.Stringify.valueAlloc(gpa, document, .{}) };
}

fn ignoreEvent(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1) callconv(.c) u32 {
    return wire.EVENT_CONTINUE;
}

pub fn restoreFile(api: sdk.Api, runtime: *wire.RuntimeHandle, host: *const wire.SessionHostConfigV1, callbacks: *const wire.SessionCallbacksV1, saved: *storage.Stored, out: *?*wire.SessionHandle, report: *wire.OwnedBytesV1, diagnostic: *wire.OwnedBytesV1) u32 {
    var reader: FileSource = .{ .saved = saved };
    var source = std.mem.zeroes(wire.CheckpointSourceV1);
    source.struct_size = @sizeOf(wire.CheckpointSourceV1);
    source.ctx = &reader;
    source.read = FileSource.read;
    return restoreSource(api, runtime, host, callbacks, &source, true, out, report, diagnostic);
}

const FileSource = struct {
    saved: *storage.Stored,
    buffer: [8192]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    fn read(raw: ?*anyopaque, destination: ?[*]u8, capacity: u64, out_len: ?*u64) callconv(.c) u32 {
        const self: *FileSource = @ptrCast(@alignCast(raw.?));
        const out = destination.?[0..@intCast(capacity)];
        if (self.start == self.end) {
            if (out.len >= self.buffer.len) {
                out_len.?.* = self.saved.next(out) catch return wire.CHECKPOINT_IO_FAILED;
                return wire.CHECKPOINT_IO_OK;
            }
            self.start = 0;
            self.end = self.saved.next(&self.buffer) catch return wire.CHECKPOINT_IO_FAILED;
        }
        const n = @min(out.len, self.end - self.start);
        @memcpy(out[0..n], self.buffer[self.start..][0..n]);
        self.start += n;
        out_len.?.* = n;
        return wire.CHECKPOINT_IO_OK;
    }
};

fn restoreSource(api: sdk.Api, runtime: *wire.RuntimeHandle, host: *const wire.SessionHostConfigV1, callbacks: *const wire.SessionCallbacksV1, source: *const wire.CheckpointSourceV1, record: bool, out: *?*wire.SessionHandle, report: *wire.OwnedBytesV1, diagnostic: *wire.OwnedBytesV1) u32 {
    var bounds = limits();
    var config = std.mem.zeroes(wire.SessionRestoreConfigV1);
    config.struct_size = @sizeOf(wire.SessionRestoreConfigV1);
    config.host = host;
    config.source = source;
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
