const std = @import("std");
const pfs = @import("platform").fs;
const pdir = @import("platform").dir;
const log = @import("metacodes-base").util.log;
const SessionId = @import("metacodes-kernel").session_id.SessionId;
const session_id = @import("metacodes-kernel").session_id;
const transcript = @import("transcript.zig");
const session_lock = @import("session_lock.zig");
const session_migrate = @import("session_migrate.zig");

pub const MARKER_NAME = "copy.incomplete";

pub const Digest = session_migrate.ToolResultDigest;

const REFERENCE_KEY = "artifact_id";
const IMAGE_KEY = "image_ref";
const DIGEST_PREFIX = "sha256:";
const OVERSIZED_ASSISTANT_REPLY_MARKER = "bytes of oversized assistant reply to fit context window; full reply saved to ";
const OVERSIZED_ASSISTANT_ID_PREFIX = ".blob (artifact_id: sha256:";
const OVERSIZED_ASSISTANT_SUFFIX = ") — use Read with offset/limit or ReadArtifact to read it]";

pub const References = struct {
    files: []session_migrate.ToolResultReference,
    malformed_images: usize,

    pub fn deinit(self: References, gpa: std.mem.Allocator) void {
        gpa.free(self.files);
    }

    pub fn view(self: References) session_migrate.ToolResultReferences {
        return .{ .files = self.files, .malformed_images = self.malformed_images };
    }
};

pub fn referencedToolResults(gpa: std.mem.Allocator, transcript_bytes: []const u8) error{OutOfMemory}!References {
    var collector: Collector = .{ .gpa = gpa };
    defer collector.is_image.deinit(gpa);
    var lines = std.mem.splitScalar(u8, transcript_bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, REFERENCE_KEY) == null and std.mem.indexOf(u8, line, IMAGE_KEY) == null) continue;
        const message = transcript.parseMessageLine(line, gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer message.deinit(gpa);
        for (message.blocks, 0..) |block, index| {
            switch (block) {
                .text => |text| if (message.role == .assistant) try collector.addOversizedAssistantReplies(text),
                .tool_result => |result| try collector.addNamed(result.content),
                else => continue,
            }
            if (message.blockExtraJson(index)) |members| try collector.addImages(members);
        }
    }
    const files = try gpa.alloc(session_migrate.ToolResultReference, collector.is_image.count());
    for (files, collector.is_image.keys(), collector.is_image.values()) |*file, digest, is_image| file.* = .{ .digest = digest, .is_image = is_image };
    return .{ .files = files, .malformed_images = collector.malformed_images };
}

const Collector = struct {
    gpa: std.mem.Allocator,
    is_image: std.AutoArrayHashMapUnmanaged(Digest, bool) = .empty,
    malformed_images: usize = 0,

    fn addNamed(self: *Collector, content: []const u8) error{OutOfMemory}!void {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, content, at, REFERENCE_KEY)) |key| {
            at = key + REFERENCE_KEY.len;
            const value = std.mem.indexOfNonePos(u8, content, at, "\\\": \t") orelse return;
            if (!std.mem.startsWith(u8, content[value..], DIGEST_PREFIX)) continue;
            const digest = digestAt(content[value + DIGEST_PREFIX.len ..]) orelse continue;
            _ = try self.is_image.getOrPutValue(self.gpa, digest, false);
        }
    }

    fn addOversizedAssistantReplies(self: *Collector, content: []const u8) error{OutOfMemory}!void {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, content, at, OVERSIZED_ASSISTANT_REPLY_MARKER)) |marker| {
            const after_marker = marker + OVERSIZED_ASSISTANT_REPLY_MARKER.len;
            const id_pos = std.mem.indexOfPos(u8, content, after_marker, OVERSIZED_ASSISTANT_ID_PREFIX) orelse return;
            if (std.mem.indexOfScalar(u8, content[after_marker..id_pos], '\n') != null) {
                at = after_marker;
                continue;
            }
            const hex_start = id_pos + OVERSIZED_ASSISTANT_ID_PREFIX.len;
            at = hex_start;
            const digest = digestAt(content[hex_start..]) orelse continue;
            const suffix_start = hex_start + @typeInfo(Digest).array.len;
            if (!std.mem.startsWith(u8, content[suffix_start..], OVERSIZED_ASSISTANT_SUFFIX)) continue;
            _ = try self.is_image.getOrPutValue(self.gpa, digest, false);
            at = suffix_start + OVERSIZED_ASSISTANT_SUFFIX.len;
        }
    }

    fn addImages(self: *Collector, members: []const u8) error{OutOfMemory}!void {
        if (std.mem.indexOf(u8, members, IMAGE_KEY) == null) return;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const object = try std.fmt.allocPrint(arena, "{{{s}}}", .{members});
        var scanner = std.json.Scanner.initCompleteInput(arena, object);
        self.scanMembers(&scanner, arena, object.len) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }

    fn scanMembers(self: *Collector, scanner: *std.json.Scanner, arena: std.mem.Allocator, max_len: usize) !void {
        _ = try scanner.next();
        while (try nextString(scanner, arena, max_len)) |name| {
            if (!std.mem.eql(u8, name, IMAGE_KEY)) {
                try scanner.skipValue();
            } else if (try imageDigest(scanner, arena, max_len)) |digest| {
                try self.is_image.put(self.gpa, digest, true);
            } else {
                self.malformed_images += 1;
            }
        }
    }
};

fn imageDigest(scanner: *std.json.Scanner, arena: std.mem.Allocator, max_len: usize) !?Digest {
    if (try scanner.peekNextTokenType() != .object_begin) {
        try scanner.skipValue();
        return null;
    }
    _ = try scanner.next();
    var found: ?Digest = null;
    var usable = true;
    while (try nextString(scanner, arena, max_len)) |name| {
        if (!std.mem.eql(u8, name, REFERENCE_KEY)) {
            try scanner.skipValue();
            continue;
        }
        const named: ?Digest = if (try scanner.peekNextTokenType() == .string)
            wholeDigest((try nextString(scanner, arena, max_len)).?)
        else skipped: {
            try scanner.skipValue();
            break :skipped null;
        };
        if (named == null or (found != null and !std.mem.eql(u8, &found.?, &named.?))) usable = false;
        found = named;
    }
    return if (usable) found else null;
}

fn nextString(scanner: *std.json.Scanner, arena: std.mem.Allocator, max_len: usize) !?[]const u8 {
    return switch (try scanner.nextAllocMax(arena, .alloc_if_needed, max_len)) {
        .string, .allocated_string => |text| text,
        .object_end => null,
        else => error.SyntaxError,
    };
}

fn wholeDigest(id: []const u8) ?Digest {
    const text = std.mem.cutPrefix(u8, id, DIGEST_PREFIX) orelse return null;
    return if (text.len == @typeInfo(Digest).array.len) digestAt(text) else null;
}

fn digestAt(text: []const u8) ?Digest {
    const len = @typeInfo(Digest).array.len;
    if (text.len < len) return null;
    for (text[0..len]) |byte| if (!isDigestByte(byte)) return null;
    if (text.len > len and isDigestByte(text[len])) return null;
    return text[0..len].*;
}

fn isDigestByte(byte: u8) bool {
    return switch (byte) {
        '0'...'9', 'a'...'f' => true,
        else => false,
    };
}

pub fn begin(session_dir: []const u8, held: *const session_lock.SessionLock) error{ NoSpace, WriteFailed }!void {
    if (!held.isHeldFor(session_dir)) return error.WriteFailed;
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = markerPath(&path_buf, session_dir) orelse return error.WriteFailed;
    const fd = pfs.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .NOFOLLOW = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return if (pfs.lastErrnoIsNoSpace()) error.NoSpace else error.WriteFailed;
    pfs.close(fd);
}

pub fn finish(session_dir: []const u8) void {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = markerPath(&path_buf, session_dir) orelse return;
    pfs.unlinkPath(path.ptr) catch |err|
        log.warn("session_copy", "finished copy {s} keeps its marker: {s}", .{ session_dir, @errorName(err) });
}

pub fn removeAbandoned(gpa: std.mem.Allocator, project_dir: []const u8) error{OutOfMemory}!usize {
    var abandoned: std.ArrayList(SessionId) = .empty;
    defer abandoned.deinit(gpa);
    {
        const project_z = try gpa.dupeZ(u8, project_dir);
        defer gpa.free(project_z);
        var entries = pdir.open(project_z.ptr) orelse return 0;
        defer pdir.close(&entries);
        while (pdir.next(&entries)) |entry| {
            const id = SessionId.fromSlice(entry.name) orelse continue;
            const dir = try sessionPath(gpa, project_dir, id);
            defer gpa.free(dir);
            if (settle(dir) == .abandoned) try abandoned.append(gpa, id);
        }
    }
    var removed: usize = 0;
    for (abandoned.items) |id| {
        const dir = try sessionPath(gpa, project_dir, id);
        defer gpa.free(dir);
        const gone = transcript.deleteSessionDirIf(gpa, dir, id, isUnfinished) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("session_copy", "abandoned copy {s} stays until the next copy: {s}", .{ dir, @errorName(err) });
                continue;
            },
        };
        removed += @intFromBool(gone);
    }
    return removed;
}

const Settled = enum { kept, abandoned };

fn settle(session_dir: []const u8) Settled {
    if (!isMarked(session_dir)) return .kept;
    var held = session_lock.SessionLock.acquireWith(session_dir, .{ .wait_ms = 0 }) catch return .kept;
    defer held.release();
    if (!isMarked(session_dir)) return .kept;
    switch (metaPresence(session_dir)) {
        .absent => return .abandoned,
        .present => finish(session_dir),
        .unknown => {},
    }
    return .kept;
}

fn isUnfinished(session_dir: []const u8) bool {
    return isMarked(session_dir) and metaPresence(session_dir) == .absent;
}

fn isMarked(session_dir: []const u8) bool {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const marker = markerPath(&path_buf, session_dir) orelse return false;
    return pfs.presence(marker.ptr) == .present;
}

fn metaPresence(session_dir: []const u8) pfs.Presence {
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const meta = std.fmt.bufPrintZ(&path_buf, "{s}/meta.json", .{session_dir}) catch return .unknown;
    return pfs.presence(meta.ptr);
}

fn markerPath(buf: *[std.fs.max_path_bytes + 1]u8, session_dir: []const u8) ?[:0]const u8 {
    return std.fmt.bufPrintZ(buf, "{s}/" ++ MARKER_NAME, .{session_dir}) catch null;
}

fn sessionPath(gpa: std.mem.Allocator, project_dir: []const u8, id: SessionId) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ project_dir, id.asSlice() });
}

const testing = std.testing;

test "only the ids tool results name count as references, once each, however deep their JSON is quoted" {
    const first = "a" ** 64;
    const second = "b" ** 64;
    const quoted = "c" ** 64;
    const image = "d" ** 64;
    const asked = "e" ** 64;
    const lines =
        "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"artifact_id sha256:" ++ image ++ "\"}]}\n" ++
        "{\"role\":\"assistant\",\"delivered\":true,\"blocks\":[{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"ReadArtifact\",\"input\":\"{\\\"artifact_id\\\":\\\"sha256:" ++ asked ++ "\\\"}\"}]}\n" ++
        "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":\"{\\\"stdout_artifact_id\\\":\\\"sha256:" ++ first ++ "\\\",\\\"stderr_artifact_id\\\":null,\\\"stdout_read\\\":{\\\"artifact_id\\\": \\\"sha256:" ++ first ++ "\\\"}}\",\"is_error\":false}," ++
        "{\"type\":\"tool_result\",\"tool_use_id\":\"u\",\"content\":\"pulled sha256:" ++ image ++ " {\\\"artifact_id\\\":\\\"sha256:" ++ second ++ "\\\"} {\\\"note\\\":\\\"{\\\\\\\"artifact_id\\\\\\\":\\\\\\\"sha256:" ++ quoted ++ "\\\\\\\"}\\\"} {\\\"artifact_id\\\":\\\"sha256:short\\\"} {\\\"artifact_id\\\":\\\"sha256:" ++ image ++ "0\\\"}\",\"is_error\":false}]}\n";
    const found = try referencedToolResults(testing.allocator, lines);
    defer found.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), found.files.len);
    for ([_][]const u8{ first, second, quoted }, found.files) |expected, file| {
        try testing.expectEqualStrings(expected, &file.digest);
        try testing.expect(!file.is_image);
    }
    try testing.expectEqual(@as(usize, 0), found.malformed_images);
}

fn expectImage(line: []const u8, files: usize, images: usize, malformed: usize) !void {
    errdefer std.debug.print("line: {s}\n", .{line});
    const found = try referencedToolResults(testing.allocator, line);
    defer found.deinit(testing.allocator);
    try testing.expectEqual(files, found.files.len);
    var seen: usize = 0;
    for (found.files) |file| seen += @intFromBool(file.is_image);
    try testing.expectEqual(images, seen);
    try testing.expectEqual(malformed, found.malformed_images);
}

test "an image reference counts by its artifact_id alone, on text and tool result blocks, and a malformed one is counted each time" {
    const good = "sha256:" ++ "a" ** 64;
    const text = "{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"[kept]\",";
    const result = "{\"role\":\"user\",\"blocks\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":\"[kept]\",\"is_error\":false,";
    for ([_][]const u8{
        "\"image_ref\":{\"artifact_id\":\"" ++ good ++ "\",\"media_type\":\"image/png\",\"bytes\":70}}]}",
        "\"image_ref\":{\"artifact_id\":\"" ++ good ++ "\",\"media_type\":\"image/png\",\"bytes\":70,\"withheld\":\"provider_rejected\"}}]}",
        "\"image_ref\":{\"bytes\":-1,\"media_type\":7,\"path\":\"/etc/passwd\",\"nested\":{\"artifact_id\":\"no\"},\"artifact_id\":\"" ++ good ++ "\"}}]}",
        "\"citation\":{\"image_ref\":1},\"image_ref\":{\"artifact_id\":\"" ++ good ++ "\"},\"later\":[1]}]}",
        "\"image_ref\":{\"artifact_id\":\"" ++ good ++ "\",\"artifact_id\":\"" ++ good ++ "\"}}]}",
    }) |members| inline for ([_][]const u8{ text, result }) |start| {
        const line = try std.mem.concat(testing.allocator, u8, &.{ start, members });
        defer testing.allocator.free(line);
        try expectImage(line, 1, 1, 0);
    };
    for ([_][]const u8{
        "\"image_ref\":{\"artifact_id\":\"sha256:" ++ "A" ** 64 ++ "\",\"media_type\":\"image/png\",\"bytes\":70}}]}",
        "\"image_ref\":{\"artifact_id\":\"sha256:abc\"}}]}",
        "\"image_ref\":{\"artifact_id\":\"" ++ good ++ "0\"}}]}",
        "\"image_ref\":{\"artifact_id\":\"" ++ good ++ " \"}}]}",
        "\"image_ref\":{\"artifact_id\":\"" ++ "a" ** 64 ++ "\"}}]}",
        "\"image_ref\":{\"artifact_id\":null}}]}",
        "\"image_ref\":{\"artifact_id\":[\"" ++ good ++ "\"]}}]}",
        "\"image_ref\":{\"media_type\":\"image/png\"}}]}",
        "\"image_ref\":{\"artifact_id\":\"" ++ good ++ "\",\"artifact_id\":\"sha256:" ++ "b" ** 64 ++ "\"}}]}",
        "\"image_ref\":{}}]}",
        "\"image_ref\":\"" ++ good ++ "\"}]}",
        "\"image_ref\":[{\"artifact_id\":\"" ++ good ++ "\"}]}]}",
        "\"image_ref\":null}]}",
        "\"image_ref\":7}]}",
    }) |members| inline for ([_][]const u8{ text, result }) |start| {
        const line = try std.mem.concat(testing.allocator, u8, &.{ start, members });
        defer testing.allocator.free(line);
        try expectImage(line, 0, 0, 1);
        const twice = try std.mem.concat(testing.allocator, u8, &.{ line, "\n", line });
        defer testing.allocator.free(twice);
        try expectImage(twice, 0, 0, 2);
    };
    try expectImage("{\"role\":\"user\",\"blocks\":[{\"type\":\"text\",\"text\":\"image_ref {\\\"artifact_id\\\":\\\"" ++ good ++ "\\\"}\"}]}", 0, 0, 0);
    try expectImage("{\"role\":\"user\",\"blocks\":[{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"AAAA\",\"image_ref\":{\"artifact_id\":\"" ++ good ++ "\"}}]}", 0, 0, 0);
    try expectImage("{\"role\":\"user\",\"image_ref\":{\"artifact_id\":\"" ++ good ++ "\"},\"blocks\":[{\"type\":\"text\",\"text\":\"x\"}]}", 0, 0, 0);
    try expectImage("{\"role\":\"user\",\"blocks\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":\"{\\\"artifact_id\\\":\\\"" ++ good ++ "\\\"}\",\"is_error\":false,\"image_ref\":{\"artifact_id\":\"" ++ good ++ "\"}}]}", 1, 1, 0);
}

test "an abandoned copy is removed by its lock alone: one still being made and one that finished stay" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const project = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const ids = [_]SessionId{ session_id.gen(), session_id.gen(), session_id.gen(), session_id.gen() };
    var dirs: [ids.len][]u8 = undefined;
    for (ids, &dirs) |id, *dir| {
        dir.* = try sessionPath(testing.allocator, project, id);
        try std.Io.Dir.cwd().createDirPath(testing.io, dir.*);
    }
    defer for (dirs) |dir| testing.allocator.free(dir);
    const abandoned, const running, const finished, const saved = dirs;
    {
        var held = try session_lock.SessionLock.acquire(abandoned);
        defer held.release();
        try begin(abandoned, &held);
        var blob_buf: [std.fs.max_path_bytes]u8 = undefined;
        const blobs = try std.fmt.bufPrint(&blob_buf, "{s}/tool-results/sha256", .{abandoned});
        try std.Io.Dir.cwd().createDirPath(testing.io, blobs);
    }
    var running_lock = try session_lock.SessionLock.acquire(running);
    try begin(running, &running_lock);
    {
        var held = try session_lock.SessionLock.acquire(finished);
        defer held.release();
        try begin(finished, &held);
    }
    for ([_][]const u8{ finished, saved }) |dir| {
        var meta_buf: [std.fs.max_path_bytes]u8 = undefined;
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&meta_buf, "{s}/meta.json", .{dir}), .data = "{}" });
    }

    var finished_lock = try session_lock.SessionLock.acquire(finished);
    try testing.expectEqual(@as(usize, 1), try removeAbandoned(testing.allocator, project));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, abandoned, .{}));
    for ([_][]const u8{ running, finished, saved }) |dir| try std.Io.Dir.cwd().access(testing.io, dir, .{});
    try testing.expect(isMarked(finished));
    finished_lock.release();
    running_lock.release();
    try testing.expectEqual(@as(usize, 1), try removeAbandoned(testing.allocator, project));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, running, .{}));
    try testing.expect(!isMarked(finished));
    var gone_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().deleteFile(testing.io, try std.fmt.bufPrint(&gone_buf, "{s}/meta.json", .{finished}));
    try testing.expectEqual(@as(usize, 0), try removeAbandoned(testing.allocator, project));
    try std.Io.Dir.cwd().access(testing.io, finished, .{});
}

test "a copy that got its meta.json after it was judged abandoned is looked at again under its locks and stays" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const project = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const id = session_id.gen();
    const dir = try sessionPath(testing.allocator, project, id);
    defer testing.allocator.free(dir);
    try std.Io.Dir.cwd().createDirPath(testing.io, dir);
    {
        var held = try session_lock.SessionLock.acquire(dir);
        defer held.release();
        try begin(dir, &held);
    }
    try testing.expectEqual(Settled.abandoned, settle(dir));
    var meta_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&meta_buf, "{s}/meta.json", .{dir}), .data = "{}" });
    try testing.expect(!try transcript.deleteSessionDirIf(testing.allocator, dir, id, isUnfinished));
    try std.Io.Dir.cwd().access(testing.io, dir, .{});
    var lock_buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try std.fmt.bufPrint(&lock_buf, "{s}/transcript.jsonl.lock", .{dir}), .{}));
}

test "oversized assistant reply truncation notice registers its saved blob once while ordinary text does not" {
    const saved = "f" ** 64;
    const prose = "1" ** 64;
    const user_named = "2" ** 64;
    const lines =
        "{\"role\":\"user\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"[truncated 100 of 200 bytes of oversized assistant reply to fit context window; full reply saved to /s/tool-results/sha256/" ++ user_named ++ ".blob (artifact_id: sha256:" ++ user_named ++ ") — use Read with offset/limit or ReadArtifact to read it]\"}]}\n" ++
        "{\"role\":\"assistant\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"ordinary prose mentioning artifact_id: sha256:" ++ prose ++ "\"}]}\n" ++
        "{\"role\":\"assistant\",\"delivered\":true,\"blocks\":[{\"type\":\"text\",\"text\":\"head mentioning artifact_id: sha256:" ++ prose ++ "\\n\\n[truncated 2000000 of 2097152 bytes of oversized assistant reply to fit context window; full reply saved to /tmp/proj[1]/sessions/abc/tool-results/sha256/" ++ saved ++ ".blob (artifact_id: sha256:" ++ saved ++ ") — use Read with offset/limit or ReadArtifact to read it]\\n\\ntail\"}]}\n";
    const found = try referencedToolResults(testing.allocator, lines);
    defer found.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), found.files.len);
    try testing.expectEqualStrings(saved, &found.files[0].digest);
    try testing.expect(!found.files[0].is_image);
    try testing.expectEqual(@as(usize, 0), found.malformed_images);
}
