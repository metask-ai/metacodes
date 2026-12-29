const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const transcript = @import("metacodes-internal").core.transcript;
const session_query = @import("metacodes-internal").core.session_query;
const session_bundle = @import("metacodes-internal").core.session_bundle;
const state_root_mod = @import("metacodes-base").util.state_root;
const util_fs = @import("metacodes-internal").util.fs;
const util_time = @import("metacodes-internal").util.time;
const platform = @import("metacodes-internal").platform;
const feedback = @import("feedback.zig");
const feedback_send = @import("feedback_send.zig");
const resume_hint = @import("resume_hint.zig");

const usage =
    \\usage: metacodes feedback reproduce <FB-id | report.zip> [--no-resume]
    \\       metacodes feedback send | export [...]   (feedback send --help)
    \\
    \\Restores the session attached to a feedback report as a new local session
    \\of the current directory, prints the report's version, model and
    \\diagnostics, then resumes it. Downloading a report by id needs the
    \\service's admin token in METACODES_FEEDBACK_TOKEN.
    \\
;

pub const Outcome = union(enum) {
    exit: u8,
    resume_session: RestoredSession,
};

pub fn run(
    args: anytype,
    gpa: std.mem.Allocator,
    io: std.Io,
    state_root: []const u8,
    sessions_root: []const u8,
    explicit_state_dir: ?[]const u8,
    explicit_sessions_dir: ?[]const u8,
    command_name: []const u8,
) u8 {
    return switch (runWithOutcome(args, gpa, io, state_root, sessions_root, explicit_state_dir, explicit_sessions_dir, command_name, false)) {
        .exit => |code| code,
        .resume_session => 0,
    };
}

pub fn runWithOutcome(
    args: anytype,
    gpa: std.mem.Allocator,
    io: std.Io,
    state_root: []const u8,
    sessions_root: []const u8,
    explicit_state_dir: ?[]const u8,
    explicit_sessions_dir: ?[]const u8,
    command_name: []const u8,
    resume_when_done: bool,
) Outcome {
    const action = args.next() orelse {
        std.debug.print("{s}", .{usage});
        return .{ .exit = 2 };
    };
    if (std.mem.eql(u8, action, "--help") or std.mem.eql(u8, action, "-h")) {
        std.debug.print("{s}", .{usage});
        return .{ .exit = 0 };
    }
    if (std.mem.eql(u8, action, "--draft-stdio")) {
        if (args.next() != null) return .{ .exit = 2 };
        return .{ .exit = feedback_send.runDraft(gpa, io, state_root) catch 1 };
    }
    if (std.meta.stringToEnum(feedback_send.Action, action)) |sending| return .{ .exit = feedback_send.run(sending, args, gpa, io, state_root) };
    if (!std.mem.eql(u8, action, "reproduce")) {
        std.debug.print("error: unknown feedback command '{s}'\n{s}", .{ action, usage });
        return .{ .exit = 2 };
    }
    var source: ?[]const u8 = null;
    var restored_json: ?[]const u8 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--no-resume")) {
            continue;
        } else if (std.mem.eql(u8, arg, "--restored-json")) {
            restored_json = args.next() orelse {
                std.debug.print("error: --restored-json needs a file\n{s}", .{usage});
                return .{ .exit = 2 };
            };
        } else if (source == null and !std.mem.startsWith(u8, arg, "-")) {
            source = arg;
        } else {
            std.debug.print("error: unknown feedback reproduce argument '{s}'\n{s}", .{ arg, usage });
            return .{ .exit = 2 };
        }
    }
    const target = source orelse {
        std.debug.print("{s}", .{usage});
        return .{ .exit = 2 };
    };
    const effective_sessions = if (sessions_root.len > 0) sessions_root else state_root;
    if (state_root.len == 0 or effective_sessions.len == 0) {
        std.debug.print("error: there is no state root to restore the session into (set HOME or --state-dir)\n", .{});
        return .{ .exit = 1 };
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const restored = reproduce(arena, io, state_root, effective_sessions, target) catch |err| {
        std.debug.print("error: {s}\n", .{describe(err)});
        return .{ .exit = 1 };
    };
    std.debug.print("{s}", .{restored.summary});
    if (formatRestoredNotice(arena, restored.display_label, restored.cwd)) |notice| {
        std.debug.print("{s}\n", .{notice});
    } else |_| {
        std.debug.print("Restored session in {s}\n", .{restored.cwd});
    }
    if (resume_when_done and restored_json == null) {
        const session_id = gpa.dupe(u8, restored.session_id) catch return .{ .exit = 1 };
        const display_label = gpa.dupe(u8, restored.display_label) catch return .{ .exit = 1 };
        const hint_target = gpa.dupe(u8, restored.hint_target) catch return .{ .exit = 1 };
        const owned_state = gpa.dupe(u8, state_root) catch return .{ .exit = 1 };
        const owned_sessions = gpa.dupe(u8, effective_sessions) catch return .{ .exit = 1 };
        const owned_model = if (restored.model) |model| gpa.dupe(u8, model) catch return .{ .exit = 1 } else null;
        return .{ .resume_session = .{
            .session_id = session_id,
            .display_label = display_label,
            .hint_target = hint_target,
            .state_root = owned_state,
            .sessions_root = owned_sessions,
            .model = owned_model,
        } };
    }
    const json_path = restored_json orelse {
        var hint_buf: [std.fs.max_path_bytes * 4 + 256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&hint_buf);
        const outcome = resume_hint.writeResumeCommand(arena, &w, command_name, explicit_state_dir, explicit_sessions_dir, restored.hint_target, null) catch |err| switch (err) {
            error.Unquotable => return .{ .exit = 0 },
            else => blk: {
                var fallback_buf: [512]u8 = undefined;
                var fw: std.Io.Writer = .fixed(&fallback_buf);
                const fb_out = resume_hint.writeResumeCommand(arena, &fw, command_name, null, null, restored.hint_target, null) catch |fb_err| switch (fb_err) {
                    error.Unquotable => return .{ .exit = 0 },
                    else => {
                        std.debug.print("Resume it with: {s} --resume\n", .{command_name});
                        return .{ .exit = 0 };
                    },
                };
                std.debug.print("Resume it with: {s}\n", .{fw.buffered()});
                if (fb_out.fallback) std.debug.print("{s}\n", .{resume_hint.windows_fallback_note});
                break :blk null;
            },
        };
        if (outcome) |ok| {
            std.debug.print("Resume it with: {s}\n", .{w.buffered()});
            if (ok.fallback) std.debug.print("{s}\n", .{resume_hint.windows_fallback_note});
        }
        return .{ .exit = 0 };
    };
    const RestoredJson = struct {
        session_id: []const u8,
        state_root: []const u8,
        sessions_root: []const u8 = "",
        model: ?[]const u8,
    };
    const restored_line = std.json.Stringify.valueAlloc(arena, RestoredJson{
        .session_id = restored.session_id,
        .state_root = state_root,
        .sessions_root = effective_sessions,
        .model = restored.model,
    }, .{}) catch return .{ .exit = 1 };
    util_fs.writeAtomicPrivate(arena, json_path, restored_line) catch |err| {
        std.debug.print("error: cannot write {s} ({s})\n", .{ json_path, @errorName(err) });
        return .{ .exit = 1 };
    };
    return .{ .exit = 0 };
}

pub const RestoredSession = struct {
    session_id: []const u8,
    display_label: []const u8 = "",
    hint_target: []const u8 = "",
    state_root: []const u8,
    sessions_root: []const u8 = "",
    model: ?[]const u8,
};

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
        error.InvalidSession => "the attached transcript is not a session metacodes can load; nothing was restored",
        error.UnsupportedTranscriptFormat => "the attached session uses a newer saved-session format version than this build supports; upgrade metacodes before restoring it",
        error.EmptySession => "the attached session holds no messages; nothing was restored",
        error.SessionTooLarge, error.SessionFileTooLarge => "the attached session is larger than metacodes can load (128 MiB)",
        error.FileNotReadable => "the attached session could not be read after extraction",
        error.WriteFailed => "the restored session could not be saved under the state root",
        error.NoSpace => "there is not enough disk space to restore the session; nothing was restored",
        error.UnsafeBundleEntry => "the bundle has an entry other than report.json and files/<name>; nothing was extracted",
        error.FileNotFound => "the report or one of its files was not found",
        else => @errorName(err),
    };
}

const Restored = struct {
    model: ?[]const u8,
    session_id: []const u8,
    display_label: []const u8,
    hint_target: []const u8,
    cwd: []const u8,
    summary: []const u8,
};

pub fn formatRestoredNotice(allocator: std.mem.Allocator, display_label: []const u8, cwd: []const u8) error{OutOfMemory}![]u8 {
    const clean = try session_query.sanitizeTerminalDisplay(allocator, display_label);
    defer allocator.free(clean);
    const shown = session_query.displayLabelOrUntitled(clean);
    return std.fmt.allocPrint(allocator, "Restored '{s}' in {s}", .{ shown, cwd });
}

fn reproduce(arena: std.mem.Allocator, io: std.Io, state_root: []const u8, sessions_root: []const u8, target: []const u8) !Restored {
    const work = try workDir(arena, state_root);
    const zip_path = if (isExistingFile(io, target))
        target
    else
        try download(arena, io, work, target);
    const extracted = try std.fs.path.join(arena, &.{ work, "extracted" });
    try extract(io, zip_path, extracted);
    const report = readOptional(arena, io, extracted, "report.json");
    const transcript_path = try std.fs.path.join(arena, &.{ extracted, "files", session_bundle.transcript_name });
    if (!isExistingFile(io, transcript_path)) return error.NoSessionAttached;

    const raw_cwd = try util_fs.getCwd(arena);
    const cwd = transcript.canonicalSessionCwd(arena, raw_cwd) catch raw_cwd;
    const report_id = reportId(arena, report) orelse std.fs.path.stem(target);
    const sessions: transcript.StateRoot = .{ .path = sessions_root };
    const restored = try session_bundle.restore(arena, sessions, cwd, transcript_path, report_id);
    const legacy_root: ?transcript.StateRoot = if (state_root_mod.legacySessionsRoot()) |p| .{ .path = p } else null;
    const display = try resume_hint.resolveSessionDisplay(arena, sessions_root, legacy_root, raw_cwd, &restored.id.bytes);
    return .{
        .model = reportedModel(arena, report),
        .session_id = try arena.dupe(u8, &restored.id.bytes),
        .display_label = display.display_label,
        .hint_target = display.hint_target,
        .cwd = cwd,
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
    const token_owned = try @import("metacodes-internal").platform.paths.envUtf8(arena, feedback.token_env);
    const token = std.mem.trim(u8, token_owned orelse return error.MissingToken, " \t\r\n");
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

fn summary(arena: std.mem.Allocator, report: ?[]const u8, report_id: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("Feedback report {s}\n", .{try session_query.sanitizeTerminalDisplay(arena, report_id)});
    const bytes = report orelse {
        try w.writeAll("  (no report.json in the bundle)\n");
        return out.written();
    };
    const value = json_depth.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch {
        try w.writeAll("  (report.json is not readable)\n");
        return out.written();
    };
    if (value != .object) return out.written();
    const root = value.object;
    for ([_][]const u8{ "kind", "created_at", "session_id" }) |name| try line(arena, w, name, root.get(name));
    if (root.get("client")) |client| if (client == .object) {
        for ([_][]const u8{ "version", "commit", "os", "arch", "terminal", "model", "provider" }) |name| try line(arena, w, name, client.object.get(name));
    };
    if (root.get("diagnostics")) |diagnostics| if (diagnostics == .object and diagnostics.object.count() > 0) {
        try w.writeAll("  diagnostics:\n");
        var it = diagnostics.object.iterator();
        while (it.next()) |entry| {
            try w.print("    {s}: ", .{try session_query.sanitizeTerminalDisplay(arena, entry.key_ptr.*)});
            try writeScalar(arena, w, entry.value_ptr.*);
            try w.writeAll("\n");
        }
    };
    if (root.get("description")) |description| if (description == .string and description.string.len > 0) {
        try w.writeAll("  description:\n");
        var lines = std.mem.splitScalar(u8, description.string, '\n');
        while (lines.next()) |text| try w.print("    {s}\n", .{try session_query.sanitizeTerminalDisplay(arena, text)});
    };
    return out.written();
}

fn line(arena: std.mem.Allocator, w: *std.Io.Writer, name: []const u8, value: ?std.json.Value) !void {
    const found = value orelse return;
    if (found == .null) return;
    try w.print("  {s}: ", .{name});
    try writeScalar(arena, w, found);
    try w.writeAll("\n");
}

fn writeScalar(arena: std.mem.Allocator, w: *std.Io.Writer, value: std.json.Value) !void {
    switch (value) {
        .string => |text| try w.writeAll(try session_query.sanitizeTerminalDisplay(arena, text)),
        else => try json_depth.write(value, .{}, w),
    }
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

test "the summary shows the version, model and diagnostics of the report" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const text = try summary(arena_state.allocator(), "{\"id\":\"FB-1\",\"kind\":\"bug\",\"client\":{\"product\":\"metacodes\",\"version\":\"0.15.1\",\"model\":\"m\"},\"diagnostics\":{\"http_status\":429},\"description\":\"a\\nb\"}", "FB-1");
    try testing.expectEqualStrings(
        "Feedback report FB-1\n  kind: bug\n  version: 0.15.1\n  model: m\n  diagnostics:\n    http_status: 429\n  description:\n    a\n    b\n",
        text,
    );
}

test "the summary strips terminal escape sequences from every report field it prints" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const text = try summary(
        arena_state.allocator(),
        "{\"kind\":\"bug\\u001b[2J\",\"client\":{\"version\":\"1\\u001b]0;pwn\\u0007.0\"},\"diagnostics\":{\"k\\u001b[31m\":\"v\\u001b[0m\"},\"description\":\"lost\\u001b]0;pwn\\u0007 it\\nline\\u001b[2J two\"}",
        "FB-\x1b]0;x\x072",
    );
    try testing.expect(std.mem.indexOfScalar(u8, text, 0x1b) == null);
    try testing.expect(std.mem.indexOfScalar(u8, text, 0x07) == null);
    try testing.expectEqualStrings(
        "Feedback report FB-2\n  kind: bug\n  version: 1.0\n  diagnostics:\n    k: v\n  description:\n    lost it\n    line two\n",
        text,
    );
}

test "formatRestoredNotice strips terminal escape sequences from display labels" {
    const a = testing.allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, "tests/fixtures/terminal_title_sanitize_vectors.json", a, .limited(64 * 1024));
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();

    for (parsed.value.array.items) |vec_v| {
        const obj = vec_v.object;
        const input = obj.get("input").?.string;
        const expected = obj.get("expected").?.string;
        const notice = try formatRestoredNotice(a, input, "/work");
        defer a.free(notice);
        try testing.expect(std.mem.indexOfScalar(u8, notice, 0x1b) == null);
        try testing.expect(std.mem.indexOfScalar(u8, notice, 0x07) == null);
        const want = try std.fmt.allocPrint(a, "Restored '{s}' in /work", .{expected});
        defer a.free(want);
        try testing.expectEqualStrings(want, notice);
    }

    const empty_only = try formatRestoredNotice(a, "\x1b]0;pwn\x07", "/work");
    defer a.free(empty_only);
    try testing.expectEqualStrings("Restored '(untitled session)' in /work", empty_only);
}
