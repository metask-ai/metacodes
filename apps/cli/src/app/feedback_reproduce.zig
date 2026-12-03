const std = @import("std");
const internal = @import("metacodes-internal");
const transcript = internal.core.transcript;
const util_fs = internal.util.fs;
const util_json = internal.util.json;
const util_time = internal.util.time;
const platform = internal.platform;
const feedback = @import("feedback.zig");

const usage =
    \\usage: metacodes feedback reproduce <FB-id | report.zip> [--no-resume]
    \\
    \\Restores the session attached to a feedback report as a new local session
    \\of the current directory, prints the report's version, model and
    \\diagnostics, then resumes it. Downloading a report by id needs the
    \\service's admin token in METACODES_FEEDBACK_TOKEN.
    \\
;

pub fn run(args: anytype, gpa: std.mem.Allocator, io: std.Io, state_root: []const u8) u8 {
    const action = args.next() orelse {
        std.debug.print("{s}", .{usage});
        return 2;
    };
    if (std.mem.eql(u8, action, "--help") or std.mem.eql(u8, action, "-h")) {
        std.debug.print("{s}", .{usage});
        return 0;
    }
    if (!std.mem.eql(u8, action, "reproduce")) {
        std.debug.print("error: unknown feedback command '{s}'\n{s}", .{ action, usage });
        return 2;
    }
    var source: ?[]const u8 = null;
    var resume_after = true;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--no-resume")) {
            resume_after = false;
        } else if (source == null and !std.mem.startsWith(u8, arg, "-")) {
            source = arg;
        } else {
            std.debug.print("error: unknown feedback reproduce argument '{s}'\n{s}", .{ arg, usage });
            return 2;
        }
    }
    const target = source orelse {
        std.debug.print("{s}", .{usage});
        return 2;
    };
    if (state_root.len == 0) {
        std.debug.print("error: there is no state root to restore the session into (set HOME or --state-dir)\n", .{});
        return 1;
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const restored = reproduce(arena, io, state_root, target) catch |err| {
        std.debug.print("error: {s}\n", .{describe(err)});
        return 1;
    };
    std.debug.print("{s}", .{restored.summary});
    std.debug.print("Restored as session {s} in {s}\n", .{ restored.session_id, restored.session_dir });
    if (!resume_after) {
        std.debug.print("Resume it with: metacodes --resume {s}\n", .{restored.session_id});
        return 0;
    }
    if (restored.model) |model| std.debug.print("Resuming with the reported model {s} (switch with /model)\n", .{model});
    return resumeSession(arena, state_root, restored.session_id, restored.model);
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.MissingToken => "downloading a report needs the service's admin token in " ++ feedback.token_env,
        error.InvalidFeedbackUrl => feedback.origin_env ++ " must be an https:// origin (http:// only to this machine)",
        error.InvalidReportId => "a report id looks like FB-20261203-XXXXXXXX",
        error.TokenRefused => feedback.token_env ++ " was refused by the feedback service",
        error.ReportNotFound => "the feedback service has no report with that id",
        error.DownloadFailed => "the feedback service did not return the report bundle",
        error.TimedOut => "the feedback service did not answer in time",
        error.TooLarge => "the report bundle is larger than metacodes accepts",
        error.NoSessionAttached => "the report has no session attached (files/transcript.jsonl)",
        error.UnsafeBundleEntry => "the bundle has an entry other than report.json and files/<name>; nothing was extracted",
        error.FileNotFound => "the report or one of its files was not found",
        else => @errorName(err),
    };
}

const Restored = struct {
    model: ?[]const u8,
    session_id: []const u8,
    session_dir: []const u8,
    summary: []const u8,
};

fn reproduce(arena: std.mem.Allocator, io: std.Io, state_root: []const u8, target: []const u8) !Restored {
    const work = try workDir(arena, state_root);
    const zip_path = if (isExistingFile(io, target))
        target
    else
        try download(arena, io, work, target);
    const extracted = try std.fs.path.join(arena, &.{ work, "extracted" });
    try extract(io, zip_path, extracted);
    const report = readOptional(arena, io, extracted, "report.json");
    const transcript_bytes = readOptional(arena, io, extracted, "files/transcript.jsonl") orelse return error.NoSessionAttached;
    const meta_bytes = readOptional(arena, io, extracted, "files/meta.json");

    const cwd = try util_fs.getCwd(arena);
    const sid = transcript.genSessionId();
    const session_dir = try transcript.sessionDir(arena, .{ .path = state_root }, cwd, sid);
    try util_fs.mkdirParents(session_dir);
    const report_id = reportId(arena, report) orelse std.fs.path.stem(target);
    try util_fs.writeAtomicPrivate(arena, try std.fs.path.join(arena, &.{ session_dir, "transcript.jsonl" }), transcript_bytes);
    try util_fs.writeAtomicPrivate(arena, try std.fs.path.join(arena, &.{ session_dir, "meta.json" }), try restoredMeta(arena, meta_bytes, transcript_bytes, report_id));
    return .{
        .model = reportedModel(arena, report),
        .session_id = try arena.dupe(u8, &sid.bytes),
        .session_dir = session_dir,
        .summary = try summary(arena, report, report_id),
    };
}

fn workDir(arena: std.mem.Allocator, state_root: []const u8) ![]const u8 {
    var random: [6]u8 = undefined;
    feedback.randomBytes(&random);
    const name = try std.fmt.allocPrint(arena, "{d}-{s}", .{ util_time.nowUnix(), std.fmt.bytesToHex(random, .lower) });
    const dir = try std.fs.path.join(arena, &.{ state_root, "feedback", "reproduce", name });
    try util_fs.mkdirParents(dir);
    return dir;
}

fn isExistingFile(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

fn download(arena: std.mem.Allocator, io: std.Io, work: []const u8, id: []const u8) ![]const u8 {
    const token_raw = std.c.getenv(feedback.token_env) orelse return error.MissingToken;
    const token = std.mem.trim(u8, std.mem.span(token_raw), " \t\r\n");
    if (token.len == 0) return error.MissingToken;
    const endpoint = try feedback.Endpoint.fromEnv();
    std.debug.print("Downloading {s} from {s}…\n", .{ id, endpoint.origin });
    const fetched = feedback.fetchBundle(arena, endpoint, id, token) catch |err| return switch (err) {
        error.InvalidReportId, error.TimedOut, error.TooLarge, error.OutOfMemory => err,
        else => error.DownloadFailed,
    };
    switch (fetched.status) {
        200 => {},
        401, 403 => return error.TokenRefused,
        404 => return error.ReportNotFound,
        else => return error.DownloadFailed,
    }
    const path = try std.fs.path.join(arena, &.{ work, "bundle.zip" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = fetched.body });
    return path;
}

fn extract(io: std.Io, zip_path: []const u8, dest_path: []const u8) !void {
    try util_fs.mkdirParents(dest_path);
    const file = try std.Io.Dir.cwd().openFile(io, zip_path, .{});
    defer file.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    try checkEntries(&reader);
    const dest = try std.Io.Dir.cwd().openDir(io, dest_path, .{});
    defer dest.close(io);
    try std.zip.extract(dest, &reader, .{});
}

fn checkEntries(reader: *std.Io.File.Reader) !void {
    var iter = try std.zip.Iterator.init(reader);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (try iter.next()) |entry| {
        if (entry.filename_len > name_buf.len) return error.UnsafeBundleEntry;
        const name = name_buf[0..entry.filename_len];
        try reader.seekTo(entry.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader));
        try reader.interface.readSliceAll(name);
        if (!isBundleEntry(name)) return error.UnsafeBundleEntry;
    }
}

pub fn isBundleEntry(name: []const u8) bool {
    if (std.mem.eql(u8, name, "report.json") or std.mem.eql(u8, name, "files/")) return true;
    const file = if (std.mem.startsWith(u8, name, "files/")) name["files/".len..] else return false;
    if (file.len == 0 or std.mem.eql(u8, file, ".") or std.mem.eql(u8, file, "..")) return false;
    for (file) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '_' or byte == '-')) return false;
    return true;
}

fn readOptional(arena: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) ?[]u8 {
    const path = std.fs.path.join(arena, &.{ dir, name }) catch return null;
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(feedback.max_bundle_bytes)) catch null;
}

fn reportedModel(arena: std.mem.Allocator, report: ?[]const u8) ?[]const u8 {
    const bytes = report orelse return null;
    const Shape = struct { client: struct { model: ?[]const u8 = null } = .{} };
    const parsed = std.json.parseFromSliceLeaky(Shape, arena, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    const model = parsed.client.model orelse return null;
    return if (model.len == 0) null else model;
}

fn reportId(arena: std.mem.Allocator, report: ?[]const u8) ?[]const u8 {
    const bytes = report orelse return null;
    const parsed = std.json.parseFromSliceLeaky(struct { id: ?[]const u8 = null }, arena, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    return parsed.id;
}

pub fn restoredMeta(arena: std.mem.Allocator, meta: ?[]const u8, transcript_bytes: []const u8, report_id: []const u8) ![]u8 {
    var object: std.json.ObjectMap = .empty;
    if (meta) |bytes| {
        if (std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch null) |value| {
            if (value == .object) object = value.object;
        }
    }
    const title = if (object.get("title_guess")) |value| if (value == .string) value.string else "" else "";
    try object.put(arena, "title_guess", .{ .string = try std.fmt.allocPrint(arena, "[{s}] {s}", .{ report_id, title }) });
    try object.put(arena, "last_modified_ns", .{ .integer = @intCast(util_time.nowWallNs()) });
    if (object.get("model") == null) try object.put(arena, "model", .{ .string = "" });
    try object.put(arena, "message_count", .{ .integer = @intCast(std.mem.count(u8, std.mem.trimEnd(u8, transcript_bytes, "\n"), "\n") + @intFromBool(transcript_bytes.len > 0)) });
    return std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = object }, .{});
}

fn summary(arena: std.mem.Allocator, report: ?[]const u8, report_id: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("Feedback report {s}\n", .{report_id});
    const bytes = report orelse {
        try w.writeAll("  (no report.json in the bundle)\n");
        return out.written();
    };
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch {
        try w.writeAll("  (report.json is not readable)\n");
        return out.written();
    };
    if (value != .object) return out.written();
    const root = value.object;
    for ([_][]const u8{ "kind", "created_at", "session_id" }) |name| try line(w, name, root.get(name));
    if (root.get("client")) |client| if (client == .object) {
        for ([_][]const u8{ "version", "commit", "os", "arch", "terminal", "model", "provider" }) |name| try line(w, name, client.object.get(name));
    };
    if (root.get("diagnostics")) |diagnostics| if (diagnostics == .object and diagnostics.object.count() > 0) {
        try w.writeAll("  diagnostics:\n");
        var it = diagnostics.object.iterator();
        while (it.next()) |entry| {
            try w.print("    {s}: ", .{entry.key_ptr.*});
            try writeScalar(w, entry.value_ptr.*);
            try w.writeAll("\n");
        }
    };
    if (root.get("description")) |description| if (description == .string and description.string.len > 0) {
        try w.writeAll("  description:\n");
        var lines = std.mem.splitScalar(u8, description.string, '\n');
        while (lines.next()) |text| try w.print("    {s}\n", .{text});
    };
    return out.written();
}

fn line(w: *std.Io.Writer, name: []const u8, value: ?std.json.Value) !void {
    const found = value orelse return;
    if (found == .null) return;
    try w.print("  {s}: ", .{name});
    try writeScalar(w, found);
    try w.writeAll("\n");
}

fn writeScalar(w: *std.Io.Writer, value: std.json.Value) !void {
    switch (value) {
        .string => |text| try w.writeAll(text),
        else => try std.json.Stringify.value(value, .{}, w),
    }
}

fn resumeSession(arena: std.mem.Allocator, state_root: []const u8, session_id: []const u8, model: ?[]const u8) u8 {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = platform.paths.selfExePath(&exe_buf) orelse {
        std.debug.print("Resume it with: metacodes --resume {s}\n", .{session_id});
        return 1;
    };
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    for ([_][]const u8{ exe, "--state-dir", state_root, "--resume", session_id }) |arg| {
        argv.append(arena, (arena.dupeZ(u8, arg) catch return 1).ptr) catch return 1;
    }
    if (model) |name| for ([_][]const u8{ "--model", name }) |arg| {
        argv.append(arena, (arena.dupeZ(u8, arg) catch return 1).ptr) catch return 1;
    };
    argv.append(arena, null) catch return 1;
    const code = platform.process.runInherit(argv.items, true) catch |err| {
        std.debug.print("error: could not start the resumed session ({s}); run: metacodes --resume {s}\n", .{ @errorName(err), session_id });
        return 1;
    };
    return @intCast(std.math.clamp(code, 0, 255));
}

const testing = std.testing;

test "a bundle entry is report.json or a plain name under files/" {
    for ([_][]const u8{ "report.json", "files/", "files/transcript.jsonl", "files/meta.json" }) |name| try testing.expect(isBundleEntry(name));
    for ([_][]const u8{ "C:/Users/x/Startup/feedback.cmd", "c:evil", "/etc/passwd", "../x", "files/../x", "files/a/b", "files/..", "files/a\\b", "files/a:b", "other.txt", "" }) |name| {
        try testing.expect(!isBundleEntry(name));
    }
}

test "a bundle with a drive-letter entry is refused before anything is extracted" {
    const zip = try @import("feedback_bundle.zig").zipStore(testing.allocator, &.{
        .{ .name = "report.json", .bytes = "{}" },
        .{ .name = "C:/escape/feedback.cmd", .bytes = "echo pwned" },
    });
    defer testing.allocator.free(zip);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bundle.zip", .data = zip });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const zip_path = try std.fs.path.join(arena_state.allocator(), &.{ root, "bundle.zip" });
    const dest = try std.fs.path.join(arena_state.allocator(), &.{ root, "out" });
    try testing.expectError(error.UnsafeBundleEntry, extract(testing.io, zip_path, dest));
    var out = try tmp.dir.openDir(testing.io, "out", .{ .iterate = true });
    defer out.close(testing.io);
    var entries = out.iterate();
    try testing.expectEqual(@as(?std.Io.Dir.Entry, null), try entries.next(testing.io));
}

test "the restored meta keeps the reported model and summary, and names the report" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const meta = try restoredMeta(arena, "{\"model\":\"glm-5\",\"last_modified_ns\":1,\"message_count\":9,\"title_guess\":\"fix it\",\"compact_boundary\":2,\"compact_summary\":\"s\"}", "{}\n{}\n", "FB-1");
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, meta, .{});
    try testing.expectEqualStrings("glm-5", parsed.object.get("model").?.string);
    try testing.expectEqualStrings("[FB-1] fix it", parsed.object.get("title_guess").?.string);
    try testing.expectEqual(@as(i64, 2), parsed.object.get("message_count").?.integer);
    try testing.expectEqual(@as(i64, 2), parsed.object.get("compact_boundary").?.integer);
    try testing.expect(parsed.object.get("last_modified_ns").?.integer > 1);

    const bare = try restoredMeta(arena, null, "{}\n", "FB-2");
    const bare_parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bare, .{});
    try testing.expectEqualStrings("", bare_parsed.object.get("model").?.string);
    try testing.expectEqual(@as(i64, 1), bare_parsed.object.get("message_count").?.integer);
}

test "the summary shows the version, model and diagnostics of the report" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const text = try summary(arena_state.allocator(), "{\"id\":\"FB-1\",\"kind\":\"bug\",\"client\":{\"product\":\"metacodes\",\"version\":\"0.15.1\",\"model\":\"m\"},\"diagnostics\":{\"http_status\":429},\"description\":\"a\\nb\"}", "FB-1");
    try testing.expectEqualStrings(
        "Feedback report FB-1\n  kind: bug\n  version: 0.15.1\n  model: m\n  diagnostics:\n    http_status: 429\n  description:\n    a\n    b\n",
        text,
    );
}
