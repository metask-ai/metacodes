const std = @import("std");
const pfs = @import("platform").fs;
const model_error = @import("metacodes-ai").api.model_error;
const util_fs = @import("metacodes-base").util.fs;
const util_time = @import("metacodes-base").util.time;
const file_lock = @import("metacodes-base").util.file_lock;
const Conversation = @import("metacodes-kernel").conversation.Conversation;
const session_id = @import("metacodes-kernel").session_id;
const msg_mod = @import("metacodes-kernel").message;
const transcript = @import("transcript.zig");
const session_import = @import("session_import.zig");
const session_copy = @import("session_copy.zig");
const session_lock = @import("session_lock.zig");
const session_migrate = @import("session_migrate.zig");
const log = @import("metacodes-base").util.log;

pub const source_name = "metacodes";
pub const transcript_name = "transcript.jsonl";
pub const meta_name = "meta.json";
pub const session_files = [_][]const u8{ transcript_name, meta_name, "spans.jsonl" };
pub const max_file_bytes: usize = 128 * 1024 * 1024;
pub const max_meta_bytes: usize = transcript.MAX_META_BYTES;
pub const max_report_id_bytes: usize = 128;

pub const File = struct {
    name: []const u8,
    redacted: model_error.Redacted,
};

pub const Bundle = struct {
    files: []File,

    pub fn deinit(self: *Bundle, gpa: std.mem.Allocator) void {
        for (self.files) |*file| file.redacted.deinit(gpa);
        gpa.free(self.files);
        self.* = undefined;
    }

    pub fn totalBytes(self: *const Bundle) usize {
        var total: usize = 0;
        for (self.files) |file| total += file.redacted.text.len;
        return total;
    }

    pub fn has(self: *const Bundle, name: []const u8) bool {
        for (self.files) |file| if (std.mem.eql(u8, file.name, name)) return true;
        return false;
    }
};

const ReadError = error{ AccessDenied, ReadFailed, FileTooLarge, OutOfMemory };

fn readPresent(gpa: std.mem.Allocator, dir: []const u8, name: []const u8, limit: usize) ReadError!?[]u8 {
    const path = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dir, name }, 0);
    defer gpa.free(path);
    if (pfs.presence(path.ptr) == .absent) return null;
    const fd = pfs.openReadShared(path.ptr);
    if (fd < 0) {
        if (pfs.lastErrnoIs(.ACCES) or pfs.lastErrnoIs(.PERM)) return error.AccessDenied;
        return error.ReadFailed;
    }
    defer pfs.close(fd);
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(gpa);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, &chunk);
        if (n < 0) {
            if (pfs.lastErrnoIs(.INTR)) continue;
            return error.ReadFailed;
        }
        if (n == 0) break;
        const count: usize = @intCast(n);
        if (bytes.items.len + count > limit) return error.FileTooLarge;
        try bytes.appendSlice(gpa, chunk[0..count]);
    }
    return try bytes.toOwnedSlice(gpa);
}

pub const CollectError = error{ AccessDenied, LockBusy, ReadFailed, FileTooLarge, OutOfMemory };

const RawFiles = [session_files.len]?[]u8;

fn readSessionFiles(gpa: std.mem.Allocator, session_dir: []const u8, raw: *RawFiles) CollectError!void {
    var meta_unreadable = false;
    const format_info = transcript.readFormatInfo(session_dir, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MetaTooLarge, error.OpenFailed, error.ReadFailed => blk: {
            meta_unreadable = true;
            break :blk transcript.FormatInfo{};
        },
        else => blk: {
            meta_unreadable = true;
            break :blk transcript.FormatInfo{};
        },
    };
    defer format_info.deinit(gpa);

    var lock: ?file_lock.Lock = null;
    defer if (lock) |*held| held.release();
    if (!format_info.isFutureFormat() and !meta_unreadable) {
        var lock_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const lock_path = std.fmt.bufPrint(&lock_buf, "{s}/{s}", .{ session_dir, transcript_name }) catch return error.ReadFailed;
        lock = file_lock.acquire(lock_path, .{}) catch |err| switch (err) {
            error.NoParentDir => return,
            error.AccessDenied, error.NoSpace => null,
            error.LockBusy => return error.LockBusy,
            error.PathTooLong => return error.ReadFailed,
        };
    }
    for (session_files, raw) |name, *slot| slot.* = try readPresent(gpa, session_dir, name, max_file_bytes);
}

pub fn collect(gpa: std.mem.Allocator, session_dir: []const u8) CollectError!Bundle {
    var raw: RawFiles = @splat(null);
    defer for (raw) |slot| if (slot) |bytes| gpa.free(bytes);
    try readSessionFiles(gpa, session_dir, &raw);

    var files: std.ArrayList(File) = .empty;
    errdefer {
        for (files.items) |*file| file.redacted.deinit(gpa);
        files.deinit(gpa);
    }
    for (session_files, &raw) |name, *slot| {
        const bytes = slot.* orelse continue;
        var redacted = try model_error.redactAlloc(gpa, bytes);
        errdefer redacted.deinit(gpa);
        try files.append(gpa, .{ .name = name, .redacted = redacted });
        gpa.free(bytes);
        slot.* = null;
    }
    return .{ .files = try files.toOwnedSlice(gpa) };
}

pub const WriteError = error{ DestinationOccupied, NoSpace, WriteFailed, OutOfMemory };

fn removeWritten(gpa: std.mem.Allocator, dest_dir: []const u8, files: []const File) void {
    for (files) |file| {
        const path = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dest_dir, file.name }, 0) catch continue;
        defer gpa.free(path);
        pfs.unlinkPath(path.ptr) catch {};
    }
}

fn writeNewFile(path: [*:0]const u8, bytes: []const u8) WriteError!void {
    const fd = pfs.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o600);
    if (fd < 0) {
        if (pfs.lastErrnoIs(.EXIST)) return error.DestinationOccupied;
        return if (pfs.lastErrnoIsNoSpace()) error.NoSpace else error.WriteFailed;
    }
    errdefer pfs.unlinkPath(path) catch {};
    {
        defer pfs.close(fd);
        var written: usize = 0;
        while (written < bytes.len) {
            const n = pfs.write(fd, bytes[written..]);
            if (n <= 0) return if (pfs.lastErrnoIsNoSpace()) error.NoSpace else error.WriteFailed;
            written += @intCast(n);
        }
        pfs.fsyncChecked(fd) catch return if (pfs.lastErrnoIsNoSpace()) error.NoSpace else error.WriteFailed;
    }
}

pub fn writeNew(gpa: std.mem.Allocator, bundle: *const Bundle, dest_dir: []const u8) WriteError!void {
    for (session_files) |name| {
        const path = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dest_dir, name }, 0);
        defer gpa.free(path);
        _ = pfs.statNoFollow(path.ptr) catch |err| switch (err) {
            error.NotFound => continue,
            error.Unavailable => return error.WriteFailed,
        };
        return error.DestinationOccupied;
    }
    var written: usize = 0;
    errdefer removeWritten(gpa, dest_dir, bundle.files[0..written]);
    for (bundle.files) |file| {
        const path = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ dest_dir, file.name }, 0);
        defer gpa.free(path);
        try writeNewFile(path.ptr, file.redacted.text);
        written += 1;
    }
}

pub fn isReportId(text: []const u8) bool {
    if (text.len == 0 or text.len > max_report_id_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

pub fn restoredMeta(arena: std.mem.Allocator, meta: ?[]const u8, report_id: ?[]const u8, message_count: usize) error{ MetaTooLarge, OutOfMemory }![]u8 {
    return restoredMetaWithProduct(arena, meta, report_id, message_count, transcript.DEFAULT_WRITER_PRODUCT);
}

pub fn restoredMetaWithProduct(
    arena: std.mem.Allocator,
    meta: ?[]const u8,
    report_id: ?[]const u8,
    message_count: usize,
    writer_product: []const u8,
) error{ MetaTooLarge, OutOfMemory }![]u8 {
    var object: std.json.ObjectMap = .empty;
    if (meta) |bytes| {
        if (std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch null) |value| {
            if (value == .object) object = value.object;
        }
    }
    const effective_product = if (writer_product.len > 0) writer_product else transcript.DEFAULT_WRITER_PRODUCT;
    const existing_creator = if (object.get("creator_product")) |v| if (v == .string and v.string.len > 0) v.string else "" else "";
    const existing_writer = if (object.get("writer_product")) |v| if (v == .string and v.string.len > 0) v.string else "" else "";
    const creator_product = if (existing_creator.len > 0) existing_creator else if (existing_writer.len > 0) existing_writer else effective_product;
    const model_str = if (object.get("model")) |v| if (v == .string) v.string else "" else "";
    const existing_title = if (object.get("title_guess")) |v| if (v == .string) v.string else "" else "";
    const title_str = if (report_id) |id|
        try std.fmt.allocPrint(arena, "[{s}] {s}", .{ id, existing_title })
    else
        existing_title;
    const auto_title = if (object.get("auto_title")) |v| if (v == .string) v.string else "" else "";
    const custom_title = if (object.get("custom_title")) |v| if (v == .string) v.string else "" else "";
    const archived = if (object.get("archived")) |v| if (v == .bool) v.bool else false else false;
    const now_ns = util_time.nowWallNs();
    const created_at_ms: i64 = blk: {
        if (object.get("created_at_ms")) |v| if (v == .integer and v.integer > 0) {
            if (std.math.cast(i64, v.integer)) |ms| break :blk ms;
        };
        const ms = @divFloor(now_ns, std.time.ns_per_ms);
        break :blk if (ms > 0) std.math.cast(i64, ms) orelse 0 else 0;
    };
    const compact_boundary: ?i64 = if (object.get("compact_boundary")) |v| if (v == .integer) v.integer else null else null;
    const compact_summary: ?[]const u8 = if (object.get("compact_summary")) |v| if (v == .string) v.string else null else null;

    var buf = std.ArrayList(u8).empty;
    var w: std.Io.Writer.Allocating = .fromArrayList(arena, &buf);
    defer buf = w.toArrayList();
    w.writer.print(
        "{{\"format_version\":{d},\"writer_product\":{f},\"creator_product\":{f},\"kernel_version\":{f},\"model\":{f},\"created_at_ms\":{d},\"last_modified_ns\":{d},\"message_count\":{d}",
        .{
            transcript.FORMAT_VERSION,
            std.json.fmt(effective_product, .{}),
            std.json.fmt(creator_product, .{}),
            std.json.fmt(transcript.KERNEL_VERSION, .{}),
            std.json.fmt(model_str, .{}),
            created_at_ms,
            now_ns,
            message_count,
        },
    ) catch return error.OutOfMemory;
    if (report_id != null or object.get("title_guess") != null) {
        w.writer.print(",\"title_guess\":{f}", .{std.json.fmt(title_str, .{})}) catch return error.OutOfMemory;
    }
    if (auto_title.len > 0) {
        w.writer.print(",\"auto_title\":{f}", .{std.json.fmt(auto_title, .{})}) catch return error.OutOfMemory;
    }
    if (custom_title.len > 0 or object.get("custom_title") != null) {
        w.writer.print(",\"custom_title\":{f}", .{std.json.fmt(custom_title, .{})}) catch return error.OutOfMemory;
    }
    if (archived or object.get("archived") != null) {
        w.writer.print(",\"archived\":{s}", .{if (archived) "true" else "false"}) catch return error.OutOfMemory;
    }
    if (compact_boundary) |cb| {
        w.writer.print(",\"compact_boundary\":{d}", .{cb}) catch return error.OutOfMemory;
    }
    if (compact_summary) |cs| {
        w.writer.print(",\"compact_summary\":{f}", .{std.json.fmt(cs, .{})}) catch return error.OutOfMemory;
    }
    if (meta) |bytes| {
        if (transcript.extractMetaExtrasJson(bytes, arena) catch null) |extras| {
            if (extras.len > 0) {
                w.writer.writeByte(',') catch return error.OutOfMemory;
                w.writer.writeAll(extras) catch return error.OutOfMemory;
            }
        }
    }
    w.writer.writeByte('}') catch return error.OutOfMemory;
    if (w.written().len > transcript.MAX_META_BYTES) return error.MetaTooLarge;
    return w.toOwnedSlice();
}

pub const RestoreError = error{
    InvalidReportId,
    FileNotReadable,
    SessionFileTooLarge,
    InvalidSession,
    EmptySession,
    SessionTooLarge,
    UnsupportedTranscriptFormat,
    WriteFailed,
    NoSpace,
    OutOfMemory,
};

fn writeSessionFile(gpa: std.mem.Allocator, session_dir: []const u8, name: []const u8, bytes: []const u8) error{ WriteFailed, NoSpace, OutOfMemory }!void {
    const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ session_dir, name });
    defer gpa.free(path);
    util_fs.writeAtomicPrivate(gpa, path, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoSpace => error.NoSpace,
        else => error.WriteFailed,
    };
}

pub fn restore(
    gpa: std.mem.Allocator,
    state_root: transcript.StateRoot,
    cwd: []const u8,
    transcript_path: []const u8,
    report_id: ?[]const u8,
) RestoreError!session_import.Imported {
    return restoreWithProduct(gpa, state_root, cwd, transcript_path, report_id, transcript.DEFAULT_WRITER_PRODUCT);
}

pub fn restoreWithProduct(
    gpa: std.mem.Allocator,
    state_root: transcript.StateRoot,
    cwd: []const u8,
    transcript_path: []const u8,
    report_id: ?[]const u8,
    writer_product: []const u8,
) RestoreError!session_import.Imported {
    const restored = try restoreCopy(gpa, state_root, cwd, transcript_path, .{ .report_id = report_id, .writer_product = writer_product });
    return .{ .id = restored.id, .message_count = restored.message_count };
}

pub const RestoreOptions = struct {
    report_id: ?[]const u8 = null,
    writer_product: []const u8 = transcript.DEFAULT_WRITER_PRODUCT,
    earlier_state_dirs: []const []const u8 = &.{},
    observer: ?session_migrate.CopyObserver = null,
};

pub const Restored = struct {
    id: session_id.SessionId,
    message_count: usize,
    tool_results: session_migrate.ToolResultsCopied,
};

pub fn restoreCopy(
    gpa: std.mem.Allocator,
    state_root: transcript.StateRoot,
    cwd: []const u8,
    transcript_path: []const u8,
    options: RestoreOptions,
) RestoreError!Restored {
    if (options.report_id) |id| if (!isReportId(id)) return error.InvalidReportId;
    const source_dir = std.fs.path.dirname(transcript_path) orelse return error.FileNotReadable;
    const source = try readSource(gpa, source_dir, transcript_path);
    defer source.deinit(gpa);
    const bytes = source.transcript;
    const meta = source.meta;
    if (meta) |meta_bytes| transcript.checkWritableMetaBytes(meta_bytes, gpa) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnsupportedTranscriptFormat => error.UnsupportedTranscriptFormat,
        error.InvalidMeta => error.InvalidSession,
    };

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const validated = transcript.prepareTranscriptImport(bytes, gpa) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TranscriptTooLarge, error.TranscriptLineTooLarge => error.SessionTooLarge,
        else => error.InvalidSession,
    };
    defer if (validated.repaired_bytes) |owned| gpa.free(owned);
    const message_count = validated.message_count;
    if (message_count == 0) return error.EmptySession;

    const final_meta = restoredMetaWithProduct(arena, meta, options.report_id, message_count, options.writer_product) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.MetaTooLarge => error.SessionTooLarge,
    };

    const sid = session_id.gen();
    const session_cwd = transcript.canonicalSessionCwd(arena, cwd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidCwd => cwd,
    };
    const dir = try transcript.sessionDir(arena, state_root, session_cwd, sid);
    if (std.fs.path.dirname(dir)) |project_dir| _ = try session_copy.removeAbandoned(gpa, project_dir);
    util_fs.mkdirParents(dir) catch return if (pfs.lastErrnoIsNoSpace()) error.NoSpace else error.WriteFailed;
    transcript.ensureFolderRecord(arena, state_root, session_cwd);
    errdefer discard(gpa, dir, sid);
    var held = session_lock.SessionLock.acquire(dir) catch return if (pfs.lastErrnoIsNoSpace()) error.NoSpace else error.WriteFailed;
    defer held.release();
    try session_copy.begin(dir, &held);
    const copied_transcript = validated.repaired_bytes orelse bytes;
    const references = try session_copy.referencedToolResults(gpa, copied_transcript);
    defer references.deinit(gpa);
    const tool_results = try session_migrate.copyToolResults(gpa, try toolResultSources(arena, source_dir, options.earlier_state_dirs), dir, references.view(), options.observer);
    try writeSessionFile(gpa, dir, transcript_name, copied_transcript);
    try writeSessionFile(gpa, dir, meta_name, final_meta);
    session_copy.finish(dir);
    return .{ .id = sid, .message_count = message_count, .tool_results = tool_results };
}

fn discard(gpa: std.mem.Allocator, session_dir: []const u8, id: session_id.SessionId) void {
    if (std.fmt.allocPrint(gpa, "{s}/tool-results", .{session_dir})) |tool_results| {
        defer gpa.free(tool_results);
        util_fs.removeTreeNoFollow(gpa, tool_results, .{}) catch {};
    } else |_| {}
    transcript.deleteSessionDir(gpa, session_dir, id) catch |err|
        log.warn("session_bundle", "unfinished copy {s} stays until the next copy: {s}", .{ session_dir, @errorName(err) });
}

fn toolResultSources(arena: std.mem.Allocator, source_dir: []const u8, earlier_state_dirs: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var sources: std.ArrayList([]const u8) = .empty;
    try sources.append(arena, source_dir);
    if (session_id.SessionId.fromSlice(std.fs.path.basename(source_dir))) |source_id| for (earlier_state_dirs) |state_dir|
        try sources.append(arena, try std.fmt.allocPrint(arena, "{s}/agentcore/sessions/{s}", .{ state_dir, source_id.asSlice() }));
    return sources.items;
}

const Source = struct {
    transcript: []u8,
    meta: ?[]u8,

    fn deinit(self: Source, gpa: std.mem.Allocator) void {
        gpa.free(self.transcript);
        if (self.meta) |bytes| gpa.free(bytes);
    }
};

const SOURCE_READ_ATTEMPTS = 8;
const SOURCE_RETRY_MS = 5;

fn readSource(gpa: std.mem.Allocator, source_dir: []const u8, transcript_path: []const u8) RestoreError!Source {
    var attempt: usize = 1;
    while (true) : (attempt += 1) {
        const before = try readSourceMeta(gpa, source_dir);
        defer if (before) |bytes| gpa.free(bytes);
        const saved = try session_import.readSessionFile(gpa, transcript_path);
        errdefer gpa.free(saved);
        const after = try readSourceMeta(gpa, source_dir);
        if (attempt == SOURCE_READ_ATTEMPTS or sameMeta(before, after)) return .{ .transcript = saved, .meta = after };
        gpa.free(saved);
        if (after) |bytes| gpa.free(bytes);
        util_time.sleepMs(SOURCE_RETRY_MS);
    }
}

fn readSourceMeta(gpa: std.mem.Allocator, source_dir: []const u8) RestoreError!?[]u8 {
    return readPresent(gpa, source_dir, meta_name, max_meta_bytes) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AccessDenied, error.ReadFailed => error.FileNotReadable,
        error.FileTooLarge => error.InvalidSession,
    };
}

fn sameMeta(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

const testing = std.testing;

const TestState = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root_len: usize = 0,

    fn init(self: *TestState) !void {
        self.tmp = testing.tmpDir(.{});
        self.root_len = try self.tmp.dir.realPath(testing.io, &self.root_buf);
    }

    fn deinit(self: *TestState) void {
        self.tmp.cleanup();
    }

    fn root(self: *const TestState) []const u8 {
        return self.root_buf[0..self.root_len];
    }

    fn stateRoot(self: *const TestState) transcript.StateRoot {
        return .{ .path = self.root() };
    }
};

fn saveCompactedSession(state: *const TestState, cwd: []const u8, secret: []const u8) !session_id.SessionId {
    var conversation = Conversation.init(testing.allocator);
    defer conversation.deinit();
    try conversation.appendText(.user, "first question");
    try conversation.appendText(.assistant, "first answer");
    const with_secret = try std.fmt.allocPrint(testing.allocator, "my key is {s}", .{secret});
    defer testing.allocator.free(with_secret);
    try conversation.appendText(.user, with_secret);
    try conversation.appendText(.assistant, "noted");
    try conversation.restoreCompactState(2, "they asked a first question");
    const sid = session_id.gen();
    var writer = try transcript.Writer.init(testing.allocator, cwd, state.stateRoot(), "test-model", sid);
    defer writer.deinit();
    try testing.expectEqual(transcript.FlushOutcome.written, writer.flushWithOutcome(&conversation));
    try testing.expect(!writer.needs_repair);
    return sid;
}

fn readTestFile(dir: []const u8, name: []const u8) ![]u8 {
    return (try readPresent(testing.allocator, dir, name, max_file_bytes)) orelse error.FileNotFound;
}

test "collect returns the saved files with secrets masked and nothing for a session that was never saved" {
    var state: TestState = .{ .tmp = undefined };
    try state.init();
    defer state.deinit();
    const sid = try saveCompactedSession(&state, "/work/project", "sk-abcdefgh12345678");
    const dir = try transcript.sessionDir(testing.allocator, state.stateRoot(), "/work/project", sid);
    defer testing.allocator.free(dir);

    var bundle = try collect(testing.allocator, dir);
    defer bundle.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), bundle.files.len);
    try testing.expectEqualStrings(transcript_name, bundle.files[0].name);
    try testing.expectEqualStrings(meta_name, bundle.files[1].name);
    try testing.expect(std.mem.indexOf(u8, bundle.files[0].redacted.text, "sk-abcdefgh12345678") == null);
    try testing.expectEqualSlices(u32, &.{3}, bundle.files[0].redacted.hit_lines);
    try testing.expectEqual(@as(usize, 0), bundle.files[1].redacted.hit_lines.len);

    const lock_path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/{s}.lock", .{ dir, transcript_name }, 0);
    defer testing.allocator.free(lock_path);
    try testing.expect(!pfs.exists(lock_path.ptr));

    const missing = try transcript.sessionDir(testing.allocator, state.stateRoot(), "/work/project", session_id.gen());
    defer testing.allocator.free(missing);
    var empty = try collect(testing.allocator, missing);
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), empty.files.len);
}

test "writeNew writes the masked files and never replaces a file that is already there" {
    var state: TestState = .{ .tmp = undefined };
    try state.init();
    defer state.deinit();
    const sid = try saveCompactedSession(&state, "/work/project", "sk-abcdefgh12345678");
    const dir = try transcript.sessionDir(testing.allocator, state.stateRoot(), "/work/project", sid);
    defer testing.allocator.free(dir);
    var bundle = try collect(testing.allocator, dir);
    defer bundle.deinit(testing.allocator);

    const original = try readTestFile(dir, transcript_name);
    defer testing.allocator.free(original);
    try testing.expectError(error.DestinationOccupied, writeNew(testing.allocator, &bundle, dir));
    const untouched = try readTestFile(dir, transcript_name);
    defer testing.allocator.free(untouched);
    try testing.expectEqualStrings(original, untouched);

    try state.tmp.dir.createDirPath(testing.io, "out");
    const dest = try std.fmt.allocPrint(testing.allocator, "{s}/out", .{state.root()});
    defer testing.allocator.free(dest);
    try writeNew(testing.allocator, &bundle, dest);
    for (bundle.files) |file| {
        const written = try readTestFile(dest, file.name);
        defer testing.allocator.free(written);
        try testing.expectEqualStrings(file.redacted.text, written);
    }

    try state.tmp.dir.createDirPath(testing.io, "stale");
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "stale/spans.jsonl", .data = "{}\n" });
    const stale = try std.fmt.allocPrint(testing.allocator, "{s}/stale", .{state.root()});
    defer testing.allocator.free(stale);
    try testing.expectError(error.DestinationOccupied, writeNew(testing.allocator, &bundle, stale));
    const stale_transcript = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/{s}", .{ stale, transcript_name }, 0);
    defer testing.allocator.free(stale_transcript);
    try testing.expect(!pfs.exists(stale_transcript.ptr));
}

test "restore copies an exported session into a new one that loads with the same compaction state" {
    var state: TestState = .{ .tmp = undefined };
    try state.init();
    defer state.deinit();
    const sid = try saveCompactedSession(&state, "/work/project", "sk-abcdefgh12345678");
    const dir = try transcript.sessionDir(testing.allocator, state.stateRoot(), "/work/project", sid);
    defer testing.allocator.free(dir);
    var bundle = try collect(testing.allocator, dir);
    defer bundle.deinit(testing.allocator);
    try state.tmp.dir.createDirPath(testing.io, "out");
    const dest = try std.fmt.allocPrint(testing.allocator, "{s}/out", .{state.root()});
    defer testing.allocator.free(dest);
    try writeNew(testing.allocator, &bundle, dest);
    const exported = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ dest, transcript_name });
    defer testing.allocator.free(exported);

    const restored = try restore(testing.allocator, state.stateRoot(), "/other/project", exported, "FB-20261205-ABCDEFGH");
    try testing.expectEqual(@as(usize, 4), restored.message_count);
    try testing.expect(!std.mem.eql(u8, &restored.id.bytes, &sid.bytes));

    const list = try transcript.listSessions("/other/project", state.stateRoot(), testing.allocator);
    defer transcript.freeSessionList(list, testing.allocator);
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqualStrings(restored.id.bytes[0..], list[0].id);
    try testing.expectEqualStrings("[FB-20261205-ABCDEFGH] first question", list[0].title);
    try testing.expectEqualStrings("test-model", list[0].model);
    try testing.expectEqual(@as(usize, 4), list[0].message_count);

    var conversation = Conversation.init(testing.allocator);
    defer conversation.deinit();
    try transcript.loadTranscript(&conversation, list[0].path, testing.allocator);
    try testing.expectEqual(@as(usize, 4), conversation.messages.items.len);
    try testing.expectEqual(@as(usize, 2), conversation.activeStart());
    try testing.expectEqualStrings("they asked a first question", conversation.compact_summary.?);
    try testing.expectEqualStrings("noted", conversation.messages.items[3].blocks[0].text);

    const restored_transcript = try readTestFile(list[0].path, transcript_name);
    defer testing.allocator.free(restored_transcript);
    try testing.expectEqualStrings(bundle.files[0].redacted.text, restored_transcript);
}

test "export and restore keep a tool result of 20 MiB once escaped on a line past 16 MiB" {
    var state: TestState = .{ .tmp = undefined };
    try state.init();
    defer state.deinit();
    const content = try testing.allocator.alloc(u8, 10 * 1024 * 1024);
    for (content, 0..) |*c, i| c.* = if (i % 2 == 0) '"' else '\\';
    var conversation = Conversation.init(testing.allocator);
    defer conversation.deinit();
    try conversation.appendText(.user, "cat out");
    const call_blocks = try testing.allocator.alloc(msg_mod.Block, 1);
    call_blocks[0] = .{ .tool_use = .{ .id = try testing.allocator.dupe(u8, "t1"), .name = try testing.allocator.dupe(u8, "Bash"), .input = try testing.allocator.dupe(u8, "{\"command\":\"cat out\"}") } };
    try conversation.append(.{ .role = .assistant, .blocks = call_blocks });
    const result_blocks = try testing.allocator.alloc(msg_mod.Block, 1);
    result_blocks[0] = .{ .tool_result = .{ .tool_use_id = try testing.allocator.dupe(u8, "t1"), .content = content, .is_error = false } };
    try conversation.append(.{ .role = .user, .blocks = result_blocks });
    const sid = session_id.gen();
    {
        var writer = try transcript.Writer.init(testing.allocator, "/work/project", state.stateRoot(), "test-model", sid);
        defer writer.deinit();
        try testing.expectEqual(transcript.FlushOutcome.written, writer.flushWithOutcome(&conversation));
        try testing.expect(!writer.needs_repair);
    }
    const dir = try transcript.sessionDir(testing.allocator, state.stateRoot(), "/work/project", sid);
    defer testing.allocator.free(dir);
    var bundle = try collect(testing.allocator, dir);
    defer bundle.deinit(testing.allocator);
    try testing.expect(bundle.files[0].redacted.text.len > 20 * 1024 * 1024);
    try state.tmp.dir.createDirPath(testing.io, "out");
    const dest = try std.fmt.allocPrint(testing.allocator, "{s}/out", .{state.root()});
    defer testing.allocator.free(dest);
    try writeNew(testing.allocator, &bundle, dest);
    const exported = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ dest, transcript_name });
    defer testing.allocator.free(exported);

    const restored = try restore(testing.allocator, state.stateRoot(), "/other/project", exported, null);
    try testing.expectEqual(@as(usize, 3), restored.message_count);
    const list = try transcript.listSessions("/other/project", state.stateRoot(), testing.allocator);
    defer transcript.freeSessionList(list, testing.allocator);
    try testing.expectEqual(@as(usize, 1), list.len);
    var reloaded = Conversation.init(testing.allocator);
    defer reloaded.deinit();
    try transcript.loadTranscript(&reloaded, list[0].path, testing.allocator);
    try testing.expectEqualStrings(content, reloaded.messages.items[2].blocks[0].tool_result.content);
}

test "restore without a report id keeps the title, and a transcript without meta.json gets its own" {
    var state: TestState = .{ .tmp = undefined };
    try state.init();
    defer state.deinit();
    const sid = try saveCompactedSession(&state, "/work/project", "plain");
    const dir = try transcript.sessionDir(testing.allocator, state.stateRoot(), "/work/project", sid);
    defer testing.allocator.free(dir);
    const saved = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ dir, transcript_name });
    defer testing.allocator.free(saved);

    const copy = try restore(testing.allocator, state.stateRoot(), "/copy/project", saved, null);
    const copies = try transcript.listSessions("/copy/project", state.stateRoot(), testing.allocator);
    defer transcript.freeSessionList(copies, testing.allocator);
    try testing.expectEqualStrings(copy.id.bytes[0..], copies[0].id);
    try testing.expectEqualStrings("first question", copies[0].title);

    const lone_bytes = try readTestFile(dir, transcript_name);
    defer testing.allocator.free(lone_bytes);
    try state.tmp.dir.createDirPath(testing.io, "lone");
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "lone/transcript.jsonl", .data = lone_bytes });
    const lone = try std.fmt.allocPrint(testing.allocator, "{s}/lone/transcript.jsonl", .{state.root()});
    defer testing.allocator.free(lone);
    _ = try restore(testing.allocator, state.stateRoot(), "/lone/project", lone, "FB-2");
    const lones = try transcript.listSessions("/lone/project", state.stateRoot(), testing.allocator);
    defer transcript.freeSessionList(lones, testing.allocator);
    try testing.expectEqual(@as(usize, 1), lones.len);
    try testing.expectEqualStrings("[FB-2] ", lones[0].title);
    try testing.expectEqualStrings("", lones[0].model);
    try testing.expectEqual(@as(usize, 4), lones[0].message_count);
}

test "restore refuses a file that is not a saved session, an empty one and a bad report id, and stores nothing" {
    var state: TestState = .{ .tmp = undefined };
    try state.init();
    defer state.deinit();
    try state.tmp.dir.createDirPath(testing.io, "bad");
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "bad/transcript.jsonl", .data = "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"claude code line\"}}\n" });
    try state.tmp.dir.createDirPath(testing.io, "empty");
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "empty/transcript.jsonl", .data = "" });
    const bad = try std.fmt.allocPrint(testing.allocator, "{s}/bad/transcript.jsonl", .{state.root()});
    defer testing.allocator.free(bad);
    const empty = try std.fmt.allocPrint(testing.allocator, "{s}/empty/transcript.jsonl", .{state.root()});
    defer testing.allocator.free(empty);
    const absent = try std.fmt.allocPrint(testing.allocator, "{s}/absent/transcript.jsonl", .{state.root()});
    defer testing.allocator.free(absent);

    try testing.expectError(error.InvalidSession, restore(testing.allocator, state.stateRoot(), "/work/project", bad, null));
    try testing.expectError(error.EmptySession, restore(testing.allocator, state.stateRoot(), "/work/project", empty, null));
    try testing.expectError(error.FileNotReadable, restore(testing.allocator, state.stateRoot(), "/work/project", absent, null));
    for ([_][]const u8{ "", "FB\n1", "a" ** (max_report_id_bytes + 1), "\xff" }) |id| {
        try testing.expectError(error.InvalidReportId, restore(testing.allocator, state.stateRoot(), "/work/project", bad, id));
    }

    const list = try transcript.listSessions("/work/project", state.stateRoot(), testing.allocator);
    defer transcript.freeSessionList(list, testing.allocator);
    try testing.expectEqual(@as(usize, 0), list.len);
    const project_dir = try transcript.projectDir(testing.allocator, state.stateRoot(), "/work/project");
    defer testing.allocator.free(project_dir);
    const project_dir_z = try testing.allocator.dupeZ(u8, project_dir);
    defer testing.allocator.free(project_dir_z);
    try testing.expect(!pfs.exists(project_dir_z.ptr));
}

test "the restored meta keeps the reported model and summary, and names the report" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const meta = try restoredMeta(arena, "{\"model\":\"glm-5\",\"last_modified_ns\":1,\"message_count\":9,\"title_guess\":\"fix it\",\"compact_boundary\":2,\"compact_summary\":\"s\"}", "FB-1", 2);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, meta, .{});
    try testing.expectEqualStrings("glm-5", parsed.object.get("model").?.string);
    try testing.expectEqualStrings("[FB-1] fix it", parsed.object.get("title_guess").?.string);
    try testing.expectEqual(@as(i64, 2), parsed.object.get("message_count").?.integer);
    try testing.expectEqual(@as(i64, 2), parsed.object.get("compact_boundary").?.integer);
    try testing.expectEqualStrings("s", parsed.object.get("compact_summary").?.string);
    try testing.expect(parsed.object.get("last_modified_ns").?.integer > 1);

    const bare = try restoredMeta(arena, null, null, 1);
    const bare_parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bare, .{});
    try testing.expectEqualStrings("", bare_parsed.object.get("model").?.string);
    try testing.expectEqual(@as(i64, 1), bare_parsed.object.get("message_count").?.integer);
    try testing.expect(bare_parsed.object.get("title_guess") == null);
}

test "restore refuses invalid meta, corrupted v2 meta, and oversized rendered meta without leaving a session" {
    var state: TestState = .{ .tmp = undefined };
    try state.init();
    defer state.deinit();
    const valid_t = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"hello\"}]}\n";

    try state.tmp.dir.createDirPath(testing.io, "v0");
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "v0/transcript.jsonl", .data = valid_t });
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "v0/meta.json", .data = "{\"format_version\":0,\"model\":\"m\"}\n" });
    const v0_path = try std.fmt.allocPrint(testing.allocator, "{s}/v0/transcript.jsonl", .{state.root()});
    defer testing.allocator.free(v0_path);
    const v0_dir = try std.fmt.allocPrint(testing.allocator, "{s}/v0", .{state.root()});
    defer testing.allocator.free(v0_dir);
    try testing.expectError(error.InvalidSession, restore(testing.allocator, state.stateRoot(), "/work/project", v0_path, null));
    var collected = try collect(testing.allocator, v0_dir);
    defer collected.deinit(testing.allocator);
    const v0_tlock = try std.fmt.allocPrint(testing.allocator, "{s}/transcript.jsonl.lock\x00", .{v0_dir});
    defer testing.allocator.free(v0_tlock);
    try testing.expect(!pfs.exists(@ptrCast(v0_tlock.ptr)));

    try state.tmp.dir.createDirPath(testing.io, "v2corrupt");
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "v2corrupt/transcript.jsonl", .data = valid_t });
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "v2corrupt/meta.json", .data = "{\"format_version\":2,\"writer_product\":\"future\",\"broken" });
    const v2_path = try std.fmt.allocPrint(testing.allocator, "{s}/v2corrupt/transcript.jsonl", .{state.root()});
    defer testing.allocator.free(v2_path);
    try testing.expectError(error.UnsupportedTranscriptFormat, restore(testing.allocator, state.stateRoot(), "/work/project", v2_path, null));

    const prefix = "{\"format_version\":1,\"writer_product\":\"a\",\"kernel_version\":\"0.1.0\",\"model\":\"m\",\"last_modified_ns\":1,\"message_count\":1,\"title_guess\":\"hi\",\"compact_boundary\":0,\"compact_summary\":null,\"extra_pad\":\"";
    const suffix = "\"}\n";
    const pad_len = max_meta_bytes - prefix.len - suffix.len;
    const exact_meta = try testing.allocator.alloc(u8, max_meta_bytes);
    defer testing.allocator.free(exact_meta);
    @memcpy(exact_meta[0..prefix.len], prefix);
    @memset(exact_meta[prefix.len .. prefix.len + pad_len], 'x');
    @memcpy(exact_meta[prefix.len + pad_len ..], suffix);

    try state.tmp.dir.createDirPath(testing.io, "cap");
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "cap/transcript.jsonl", .data = valid_t });
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "cap/meta.json", .data = exact_meta });
    const cap_path = try std.fmt.allocPrint(testing.allocator, "{s}/cap/transcript.jsonl", .{state.root()});
    defer testing.allocator.free(cap_path);
    try testing.expectError(error.SessionTooLarge, restoreWithProduct(testing.allocator, state.stateRoot(), "/work/project", cap_path, "FB-9", "p" ** 128));

    var ten_lines: std.ArrayList(u8) = .empty;
    defer ten_lines.deinit(testing.allocator);
    for (0..10) |_| try ten_lines.appendSlice(testing.allocator, valid_t);
    var measure_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer measure_arena.deinit();
    const base_meta_src = "{\"format_version\":1,\"model\":\"m\",\"title_guess\":\"hi\",\"compact_boundary\":0,\"compact_summary\":null,\"extra_pad\":\"\"}";
    const base_zero = try restoredMetaWithProduct(measure_arena.allocator(), base_meta_src, null, 0, "p");
    const pad_for_zero_cap = max_meta_bytes - base_zero.len;
    const edge_prefix = "{\"format_version\":1,\"model\":\"m\",\"title_guess\":\"hi\",\"compact_boundary\":0,\"compact_summary\":null,\"extra_pad\":\"";
    const edge_suffix = "\"}";
    const edge_meta = try testing.allocator.alloc(u8, edge_prefix.len + pad_for_zero_cap + edge_suffix.len);
    defer testing.allocator.free(edge_meta);
    @memcpy(edge_meta[0..edge_prefix.len], edge_prefix);
    @memset(edge_meta[edge_prefix.len .. edge_prefix.len + pad_for_zero_cap], 'x');
    @memcpy(edge_meta[edge_prefix.len + pad_for_zero_cap ..], edge_suffix);

    try state.tmp.dir.createDirPath(testing.io, "ten_over");
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "ten_over/transcript.jsonl", .data = ten_lines.items });
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "ten_over/meta.json", .data = edge_meta });
    const ten_over_path = try std.fmt.allocPrint(testing.allocator, "{s}/ten_over/transcript.jsonl", .{state.root()});
    defer testing.allocator.free(ten_over_path);
    try testing.expectError(error.SessionTooLarge, restoreWithProduct(testing.allocator, state.stateRoot(), "/work/project", ten_over_path, null, "p"));

    const repair_prefix = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"";
    const repair_suffix = "\"}]}\n";
    const repair_line_len: usize = 128 * 1024 * 1024 - 1;
    const repair_line = try testing.allocator.alloc(u8, repair_line_len + 1);
    defer testing.allocator.free(repair_line);
    const repair_payload_len = repair_line_len - repair_prefix.len - (repair_suffix.len - 1);
    @memcpy(repair_line[0..repair_prefix.len], repair_prefix);
    @memset(repair_line[repair_prefix.len .. repair_prefix.len + repair_payload_len - 1], 'a');
    repair_line[repair_prefix.len + repair_payload_len - 1] = 0x80;
    @memcpy(repair_line[repair_prefix.len + repair_payload_len ..], repair_suffix);

    try state.tmp.dir.createDirPath(testing.io, "utf8_line_over");
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "utf8_line_over/transcript.jsonl", .data = repair_line });
    const utf8_line_over_path = try std.fmt.allocPrint(testing.allocator, "{s}/utf8_line_over/transcript.jsonl", .{state.root()});
    defer testing.allocator.free(utf8_line_over_path);
    try testing.expectError(error.SessionTooLarge, restoreWithProduct(testing.allocator, state.stateRoot(), "/work/project", utf8_line_over_path, null, "p"));

    const project_dir = try transcript.projectDir(testing.allocator, state.stateRoot(), "/work/project");
    defer testing.allocator.free(project_dir);
    const project_dir_z = try testing.allocator.dupeZ(u8, project_dir);
    defer testing.allocator.free(project_dir_z);
    try testing.expect(!pfs.exists(project_dir_z.ptr));

    const repair_fit_len: usize = repair_line_len - 2;
    const repair_fit_line = try testing.allocator.alloc(u8, repair_fit_len + 1);
    defer testing.allocator.free(repair_fit_line);
    const repair_fit_payload = repair_fit_len - repair_prefix.len - (repair_suffix.len - 1);
    @memcpy(repair_fit_line[0..repair_prefix.len], repair_prefix);
    @memset(repair_fit_line[repair_prefix.len .. repair_prefix.len + repair_fit_payload - 1], 'a');
    repair_fit_line[repair_prefix.len + repair_fit_payload - 1] = 0x80;
    @memcpy(repair_fit_line[repair_prefix.len + repair_fit_payload ..], repair_suffix);
    try state.tmp.dir.createDirPath(testing.io, "utf8_line_fit");
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "utf8_line_fit/transcript.jsonl", .data = repair_fit_line });
    const utf8_line_fit_path = try std.fmt.allocPrint(testing.allocator, "{s}/utf8_line_fit/transcript.jsonl", .{state.root()});
    defer testing.allocator.free(utf8_line_fit_path);
    const imported_utf8_fit = try restoreWithProduct(testing.allocator, state.stateRoot(), "/fit/project", utf8_line_fit_path, null, "p");
    try testing.expectEqual(@as(usize, 1), imported_utf8_fit.message_count);
    var reloaded_utf8 = Conversation.init(testing.allocator);
    defer reloaded_utf8.deinit();
    const fit_dir = try transcript.sessionDir(testing.allocator, state.stateRoot(), "/fit/project", imported_utf8_fit.id);
    defer testing.allocator.free(fit_dir);
    try transcript.loadTranscript(&reloaded_utf8, fit_dir, testing.allocator);
    try testing.expectEqual(@as(usize, 1), reloaded_utf8.len());

    const fit_pad = pad_for_zero_cap - 1;
    const fit_meta = try testing.allocator.alloc(u8, edge_prefix.len + fit_pad + edge_suffix.len);
    defer testing.allocator.free(fit_meta);
    @memcpy(fit_meta[0..edge_prefix.len], edge_prefix);
    @memset(fit_meta[edge_prefix.len .. edge_prefix.len + fit_pad], 'x');
    @memcpy(fit_meta[edge_prefix.len + fit_pad ..], edge_suffix);
    try state.tmp.dir.createDirPath(testing.io, "ten_fit");
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "ten_fit/transcript.jsonl", .data = ten_lines.items });
    try state.tmp.dir.writeFile(testing.io, .{ .sub_path = "ten_fit/meta.json", .data = fit_meta });
    const ten_fit_path = try std.fmt.allocPrint(testing.allocator, "{s}/ten_fit/transcript.jsonl", .{state.root()});
    defer testing.allocator.free(ten_fit_path);
    const imported_fit = try restoreWithProduct(testing.allocator, state.stateRoot(), "/fit/project", ten_fit_path, null, "p");
    try testing.expectEqual(@as(usize, 10), imported_fit.message_count);

    const list = try transcript.listSessions("/work/project", state.stateRoot(), testing.allocator);
    defer transcript.freeSessionList(list, testing.allocator);
    try testing.expectEqual(@as(usize, 0), list.len);
}

test "export and restore preserve creator_product, custom_title, auto_title, created_at_ms, archived, byte_size, and extras" {
    var state: TestState = .{ .tmp = undefined };
    try state.init();
    defer state.deinit();

    const sid = session_id.gen();
    const dir = try transcript.sessionDir(testing.allocator, state.stateRoot(), "/source/project", sid);
    defer testing.allocator.free(dir);

    {
        var conv = Conversation.init(testing.allocator);
        defer conv.deinit();
        try conv.appendText(.user, "original guess");
        try conv.appendText(.assistant, "assistant answer");
        var writer = try transcript.Writer.init(testing.allocator, "/source/project", state.stateRoot(), "test-model", sid);
        defer writer.deinit();
        writer.setWriterProduct("metawork");
        try testing.expectEqual(transcript.FlushOutcome.written, writer.flushWithOutcome(&conv));
        try testing.expect(try writer.writeAutoTitle("auto bundled title"));
        try writer.rename("custom bundled title");
        try writer.setArchived(true);
    }

    const orig_meta = try transcript.readSessionMeta(dir, testing.allocator);
    defer orig_meta.deinit(testing.allocator);
    try testing.expect(orig_meta.created_at_ms > 0);

    {
        const before_raw = try readTestFile(dir, meta_name);
        defer testing.allocator.free(before_raw);
        const trimmed = std.mem.trimEnd(u8, before_raw, "\r\n ");
        const with_extra = try std.fmt.allocPrint(testing.allocator, "{s},\"bundle_ext\":{{\"v\":7}}}}\n", .{trimmed[0 .. trimmed.len - 1]});
        defer testing.allocator.free(with_extra);
        try writeSessionFile(testing.allocator, dir, meta_name, with_extra);
    }

    var bundle = try collect(testing.allocator, dir);
    defer bundle.deinit(testing.allocator);
    try state.tmp.dir.createDirPath(testing.io, "exported_v8");
    const dest = try std.fmt.allocPrint(testing.allocator, "{s}/exported_v8", .{state.root()});
    defer testing.allocator.free(dest);
    try writeNew(testing.allocator, &bundle, dest);
    const exported_transcript = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ dest, transcript_name });
    defer testing.allocator.free(exported_transcript);

    const restored = try restoreWithProduct(testing.allocator, state.stateRoot(), "/restored/project", exported_transcript, null, "metacodes");
    try testing.expectEqual(@as(usize, 2), restored.message_count);

    const listed = try transcript.listSessions("/restored/project", state.stateRoot(), testing.allocator);
    defer transcript.freeSessionList(listed, testing.allocator);
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("metacodes", listed[0].writer_product);
    try testing.expectEqualStrings("metawork", listed[0].creator_product);
    try testing.expectEqualStrings("custom bundled title", listed[0].title);
    try testing.expectEqualStrings("custom bundled title", listed[0].custom_title);
    try testing.expectEqualStrings("auto bundled title", listed[0].auto_title);
    try testing.expectEqualStrings("original guess", listed[0].title_guess);
    try testing.expectEqual(orig_meta.created_at_ms, listed[0].created_at_ms);
    try testing.expect(listed[0].archived);
    try testing.expect(listed[0].byte_size > 0);

    const restored_meta_raw = try readTestFile(listed[0].path, meta_name);
    defer testing.allocator.free(restored_meta_raw);
    const restored_transcript_raw = try readTestFile(listed[0].path, transcript_name);
    defer testing.allocator.free(restored_transcript_raw);
    try testing.expectEqual(@as(u64, restored_meta_raw.len + restored_transcript_raw.len), listed[0].byte_size);
    try testing.expect(std.mem.indexOf(u8, restored_meta_raw, "\"bundle_ext\":{\"v\":7}") != null);
}
