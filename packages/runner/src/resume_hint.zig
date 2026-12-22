const std = @import("std");
const builtin = @import("builtin");
const transcript = @import("metacodes-internal").core.transcript;
const session_query = @import("metacodes-internal").core.session_query;

pub const HintPlatform = enum {
    posix,
    windows,

    pub fn host() HintPlatform {
        return if (builtin.os.tag == .windows) .windows else .posix;
    }
};

pub const windows_fallback_note: []const u8 = "This title cannot be quoted for every Windows shell; pick the session from the list.";

pub const WriteError = std.Io.Writer.Error || error{ OutOfMemory, Unquotable };

pub const ResumeCommandOutcome = struct {
    fallback: bool = false,
};

pub const FormattedResumeCommand = struct {
    command: []u8,
    fallback: bool,

    pub fn deinit(self: FormattedResumeCommand, allocator: std.mem.Allocator) void {
        allocator.free(self.command);
    }
};

fn isWindowsDoubleQuotable(word: []const u8) bool {
    if (word.len == 0 or word[word.len - 1] == '\\') return false;
    var i: usize = 0;
    while (i < word.len) {
        const b = word[i];
        if (b < 0x80) {
            if (b < 0x20 or b == 0x7f) return false;
            if (std.mem.indexOfScalar(u8, "\"$`%!^", b) != null) return false;
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return false;
        if (i + seq_len > word.len) return false;
        const cp = std.unicode.utf8Decode(word[i .. i + seq_len]) catch return false;
        if (cp >= 0x80 and cp <= 0x9f) return false;
        if (cp == 0x201c or cp == 0x201d or cp == 0x201e) return false;
        i += seq_len;
    }
    return true;
}

pub fn writeShellWord(allocator: std.mem.Allocator, w: *std.Io.Writer, word: []const u8) WriteError!void {
    return writeShellWordForPlatform(allocator, w, HintPlatform.host(), word);
}

pub fn writeShellWordForPlatform(
    allocator: std.mem.Allocator,
    w: *std.Io.Writer,
    platform: HintPlatform,
    word: []const u8,
) WriteError!void {
    const extra: []const u8 = switch (platform) {
        .posix => "/._-+,:@%=",
        .windows => "/\\._-+,:@=",
    };
    const bare = word.len > 0 and for (word) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, extra, c) != null)) break false;
    } else true;
    if (bare) return w.writeAll(word);
    switch (platform) {
        .posix => {
            const clean = try session_query.sanitizeTerminalDisplay(allocator, word);
            defer allocator.free(clean);
            if (!std.mem.eql(u8, clean, word)) return error.Unquotable;
            try writeSingleQuoted(allocator, w, word);
        },
        .windows => try writeDoubleQuoted(w, word),
    }
}

pub fn writeSingleQuoted(allocator: std.mem.Allocator, w: *std.Io.Writer, word: []const u8) WriteError!void {
    const clean = try session_query.sanitizeTerminalDisplay(allocator, word);
    defer allocator.free(clean);
    try w.writeByte('\'');
    for (clean) |c| {
        if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    }
    try w.writeByte('\'');
}

pub fn writeDoubleQuoted(w: *std.Io.Writer, word: []const u8) WriteError!void {
    if (!isWindowsDoubleQuotable(word)) return error.Unquotable;
    try w.writeByte('"');
    try w.writeAll(word);
    try w.writeByte('"');
}

pub fn writeResumeCommand(
    allocator: std.mem.Allocator,
    w: *std.Io.Writer,
    command_name: []const u8,
    state_dir: ?[]const u8,
    sessions_dir: ?[]const u8,
    target_label: []const u8,
    model: ?[]const u8,
) WriteError!ResumeCommandOutcome {
    return writeResumeCommandForPlatform(
        allocator,
        w,
        HintPlatform.host(),
        command_name,
        state_dir,
        sessions_dir,
        target_label,
        model,
    );
}

pub fn writeResumeCommandForPlatform(
    allocator: std.mem.Allocator,
    w: *std.Io.Writer,
    platform: HintPlatform,
    command_name: []const u8,
    state_dir: ?[]const u8,
    sessions_dir: ?[]const u8,
    target_label: []const u8,
    model: ?[]const u8,
) WriteError!ResumeCommandOutcome {
    try writeShellWordForPlatform(allocator, w, platform, command_name);
    if (state_dir) |dir| {
        if (dir.len > 0) {
            try w.writeAll(" --state-dir ");
            try writeShellWordForPlatform(allocator, w, platform, dir);
        }
    }
    if (sessions_dir) |dir| {
        if (dir.len > 0) {
            try w.writeAll(" --sessions-dir ");
            try writeShellWordForPlatform(allocator, w, platform, dir);
        }
    }
    const clean_target = try session_query.sanitizeTerminalDisplay(allocator, target_label);
    defer allocator.free(clean_target);
    var fallback = false;
    if (clean_target.len == 0) {
        try w.writeAll(" --resume");
    } else switch (platform) {
        .posix => {
            if (clean_target[0] == '-') {
                try w.writeAll(" --resume=");
                try writeSingleQuoted(allocator, w, clean_target);
            } else {
                try w.writeAll(" --resume ");
                try writeSingleQuoted(allocator, w, clean_target);
            }
        },
        .windows => {
            if (isWindowsDoubleQuotable(clean_target)) {
                if (clean_target[0] == '-') {
                    try w.writeAll(" --resume=");
                    try writeDoubleQuoted(w, clean_target);
                } else {
                    try w.writeAll(" --resume ");
                    try writeDoubleQuoted(w, clean_target);
                }
            } else {
                try w.writeAll(" --resume");
                fallback = true;
            }
        },
    }
    if (model) |name| {
        if (name.len > 0) {
            try w.writeAll(" --model ");
            try writeShellWordForPlatform(allocator, w, platform, name);
        }
    }
    return .{ .fallback = fallback };
}

pub fn formatResumeCommandForPlatform(
    allocator: std.mem.Allocator,
    platform: HintPlatform,
    command_name: []const u8,
    state_dir: ?[]const u8,
    sessions_dir: ?[]const u8,
    target_label: []const u8,
    model: ?[]const u8,
) error{OutOfMemory}!?FormattedResumeCommand {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const outcome = writeResumeCommandForPlatform(
        allocator,
        &aw.writer,
        platform,
        command_name,
        state_dir,
        sessions_dir,
        target_label,
        model,
    ) catch |err| switch (err) {
        error.Unquotable => {
            aw.deinit();
            return null;
        },
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return .{
        .command = try aw.toOwnedSlice(),
        .fallback = outcome.fallback,
    };
}

pub const SessionDisplay = struct {
    display_label: []u8,
    hint_target: []u8,

    pub fn deinit(self: SessionDisplay, allocator: std.mem.Allocator) void {
        allocator.free(self.display_label);
        allocator.free(self.hint_target);
    }
};

pub fn resolveSessionDisplay(
    allocator: std.mem.Allocator,
    sessions_dir: []const u8,
    legacy_root: ?transcript.StateRoot,
    cwd: []const u8,
    sid: []const u8,
) error{OutOfMemory}!SessionDisplay {
    const list = transcript.listSessionsMerged(cwd, .{ .path = sessions_dir }, legacy_root, allocator) catch {
        return .{
            .display_label = try allocator.dupe(u8, session_query.untitled_session_label),
            .hint_target = try allocator.dupe(u8, ""),
        };
    };
    defer transcript.freeSessionList(list, allocator);

    const labels = try session_query.computeDisplayLabels(allocator, list, false, null);
    defer session_query.freeDisplayLabels(allocator, labels);

    for (labels) |info| {
        const entry = list[info.entry_index];
        if (!std.mem.eql(u8, entry.id, sid)) continue;
        const clean_label = try session_query.sanitizeTerminalDisplay(allocator, info.display_label);
        errdefer allocator.free(clean_label);

        if (clean_label.len == 0) {
            allocator.free(clean_label);
            return .{
                .display_label = try allocator.dupe(u8, session_query.untitled_session_label),
                .hint_target = try allocator.dupe(u8, ""),
            };
        }

        var direct = try session_query.resolve(allocator, list, .{ .query = clean_label });
        defer direct.deinit(allocator);
        switch (direct) {
            .one => |cand| {
                if (std.mem.eql(u8, cand.entry.id, sid)) {
                    return .{
                        .display_label = clean_label,
                        .hint_target = try allocator.dupe(u8, clean_label),
                    };
                }
            },
            .ambiguous => |amb| {
                if (amb.cross_source) {
                    const clean_source = try session_query.sanitizeTerminalDisplay(allocator, info.source);
                    defer allocator.free(clean_source);
                    const scoped = try std.fmt.allocPrint(allocator, "{s} [{s}]", .{ clean_label, clean_source });
                    errdefer allocator.free(scoped);
                    var scoped_res = try session_query.resolve(allocator, list, .{ .query = scoped });
                    defer scoped_res.deinit(allocator);
                    if (scoped_res == .one and std.mem.eql(u8, scoped_res.one.entry.id, sid)) {
                        return .{
                            .display_label = clean_label,
                            .hint_target = scoped,
                        };
                    }
                    allocator.free(scoped);
                }
            },
            else => {},
        }

        return .{
            .display_label = clean_label,
            .hint_target = try allocator.dupe(u8, ""),
        };
    }

    return .{
        .display_label = try allocator.dupe(u8, session_query.untitled_session_label),
        .hint_target = try allocator.dupe(u8, ""),
    };
}

test "writeResumeCommand formats flags and shell quoting" {
    const a = std.testing.allocator;
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const r1 = try writeResumeCommandForPlatform(a, &w, .posix, "metacodes", null, null, "fix the build", null);
    try std.testing.expect(!r1.fallback);
    try std.testing.expectEqualStrings("metacodes --resume 'fix the build'", w.buffered());

    w = .fixed(&buf);
    const r2 = try writeResumeCommandForPlatform(a, &w, .posix, "mc", "/srv/my state", "/srv/it's sessions", "it's broken · 12-19 16:56", "claude sonnet");
    try std.testing.expect(!r2.fallback);
    try std.testing.expectEqualStrings(
        "mc --state-dir '/srv/my state' --sessions-dir '/srv/it'\\''s sessions' --resume 'it'\\''s broken · 12-19 16:56' --model 'claude sonnet'",
        w.buffered(),
    );

    w = .fixed(&buf);
    const r3 = try writeResumeCommandForPlatform(a, &w, .posix, "metacodes", null, null, "-leading-dash", null);
    try std.testing.expect(!r3.fallback);
    try std.testing.expectEqualStrings("metacodes --resume='-leading-dash'", w.buffered());

    w = .fixed(&buf);
    const r4 = try writeResumeCommandForPlatform(a, &w, .posix, "metacodes", null, null, "", "claude sonnet");
    try std.testing.expect(!r4.fallback);
    try std.testing.expectEqualStrings("metacodes --resume --model 'claude sonnet'", w.buffered());
}

test "POSIX resume hint keeps directories byte for byte and drops the hint when one would need rewriting" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "/tmp/my  state", "/tmp/a\x1b[2Jb", "/srv/\u{200b}x", " /srv/lead" }) |dir| {
        try std.testing.expect((try formatResumeCommandForPlatform(a, .posix, "metacodes", dir, null, "fix the build", null)) == null);
        try std.testing.expect((try formatResumeCommandForPlatform(a, .posix, "metacodes", null, dir, "fix the build", null)) == null);
    }
    const kept = (try formatResumeCommandForPlatform(a, .posix, "metacodes", "/tmp/my state", null, "fix\x1b[2J build", null)).?;
    defer kept.deinit(a);
    try std.testing.expectEqualStrings("metacodes --state-dir '/tmp/my state' --resume 'fix build'", kept.command);
}

test "B1 resume_hint_quote_vectors.json matches every POSIX and Windows vector" {
    const a = std.testing.allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "tests/fixtures/resume_hint_quote_vectors.json", a, .limited(64 * 1024));
    defer a.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings(windows_fallback_note, root.get("fallback_note").?.string);

    const cases = root.get("cases").?.array.items;
    try std.testing.expectEqual(@as(usize, 30), cases.len);

    for (cases) |case_v| {
        const obj = case_v.object;
        const plat_str = obj.get("platform").?.string;
        const platform: HintPlatform = if (std.mem.eql(u8, plat_str, "windows")) .windows else .posix;
        const label = obj.get("label").?.string;
        const state_dir: ?[]const u8 = if (obj.get("state_dir")) |v| if (v == .string) v.string else null else null;
        const sessions_dir: ?[]const u8 = if (obj.get("sessions_dir")) |v| if (v == .string) v.string else null else null;
        const want_fallback = obj.get("fallback").?.bool;
        const want_cmd = obj.get("command").?;

        const got = try formatResumeCommandForPlatform(a, platform, "metacodes", state_dir, sessions_dir, label, null);
        if (want_cmd == .null) {
            try std.testing.expect(got == null);
            continue;
        }
        try std.testing.expect(got != null);
        defer got.?.deinit(a);
        try std.testing.expectEqualStrings(want_cmd.string, got.?.command);
        try std.testing.expectEqual(want_fallback, got.?.fallback);
    }
}

test "B1 Windows resume hints split into the arguments metacodes.exe receives" {
    const a = std.testing.allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "tests/fixtures/resume_hint_quote_vectors.json", a, .limited(64 * 1024));
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();

    var checked: usize = 0;
    for (parsed.value.object.get("cases").?.array.items) |case_v| {
        const obj = case_v.object;
        if (!std.mem.eql(u8, obj.get("platform").?.string, "windows")) continue;
        const command = obj.get("command").?;
        if (command == .null) continue;

        var want: std.ArrayList([]const u8) = .empty;
        defer want.deinit(a);
        try want.append(a, "metacodes");
        if (obj.get("state_dir")) |v| try want.appendSlice(a, &.{ "--state-dir", v.string });
        if (obj.get("sessions_dir")) |v| try want.appendSlice(a, &.{ "--sessions-dir", v.string });
        const label = obj.get("label").?.string;
        var joined: ?[]u8 = null;
        defer if (joined) |j| a.free(j);
        if (obj.get("fallback").?.bool or label.len == 0) {
            try want.append(a, "--resume");
        } else if (label[0] == '-') {
            joined = try std.fmt.allocPrint(a, "--resume={s}", .{label});
            try want.append(a, joined.?);
        } else {
            try want.appendSlice(a, &.{ "--resume", label });
        }

        const line_w = try std.unicode.utf8ToUtf16LeAlloc(a, command.string);
        defer a.free(line_w);
        var it = try std.process.Args.Iterator.Windows.init(a, line_w);
        defer it.deinit();
        for (want.items) |expected| {
            const got = it.next() orelse return error.TestExpectedEqual;
            try std.testing.expectEqualStrings(expected, got);
        }
        try std.testing.expect(it.next() == null);
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 18), checked);
}

test "B1 resume_hint sanitizes terminal escapes in writeSingleQuoted, writeResumeCommand, and resolveSessionDisplay with round-trip and fallback" {
    const a = std.testing.allocator;
    const util_fs = @import("metacodes-internal").util.fs;
    const session_id_mod = @import("metacodes-internal").core.session_id;

    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "tests/fixtures/terminal_title_sanitize_vectors.json", a, .limited(64 * 1024));
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();

    var buf: [512]u8 = undefined;
    for (parsed.value.array.items) |vec_v| {
        const obj = vec_v.object;
        const input = obj.get("input").?.string;
        const expected = obj.get("expected").?.string;

        var w: std.Io.Writer = .fixed(&buf);
        try writeSingleQuoted(a, &w, input);
        const quoted = w.buffered();
        try std.testing.expect(std.mem.indexOfScalar(u8, quoted, 0x1b) == null);
        try std.testing.expect(std.mem.indexOfScalar(u8, quoted, 0x07) == null);
        const want_quoted = try std.fmt.allocPrint(a, "'{s}'", .{expected});
        defer a.free(want_quoted);
        try std.testing.expectEqualStrings(want_quoted, quoted);
    }

    var only_esc_w: std.Io.Writer = .fixed(&buf);
    const esc_res = try writeResumeCommandForPlatform(a, &only_esc_w, .posix, "metacodes", null, null, "\x1b]0;pwn\x07", null);
    try std.testing.expect(!esc_res.fallback);
    try std.testing.expectEqualStrings("metacodes --resume", only_esc_w.buffered());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const sessions = try std.fs.path.join(a, &.{ root, "sessions" });
    defer a.free(sessions);
    const work = try std.fs.path.join(a, &.{ root, "work" });
    defer a.free(work);
    try util_fs.mkdirParents(sessions);
    try util_fs.mkdirParents(work);

    const seed = struct {
        fn write(
            alloc: std.mem.Allocator,
            sessions_root: []const u8,
            cwd: []const u8,
            id: []const u8,
            title_guess: []const u8,
            created_ms: i64,
            modified_ns: i64,
        ) !void {
            const sid = session_id_mod.SessionId.fromSlice(id).?;
            const canon = try transcript.canonicalSessionCwd(alloc, cwd);
            defer alloc.free(canon);
            const dir = try transcript.sessionDir(alloc, .{ .path = sessions_root }, canon, sid);
            defer alloc.free(dir);
            try util_fs.mkdirParents(dir);
            const meta = try std.json.Stringify.valueAlloc(alloc, .{
                .format_version = @as(u32, 1),
                .writer_product = "metacodes",
                .creator_product = "metacodes",
                .kernel_version = "0.23.0",
                .model = "m",
                .created_at_ms = created_ms,
                .last_modified_ns = modified_ns,
                .message_count = @as(usize, 2),
                .title_guess = title_guess,
                .custom_title = "",
                .archived = false,
            }, .{});
            defer alloc.free(meta);
            const meta_path = try std.fs.path.join(alloc, &.{ dir, "meta.json" });
            defer alloc.free(meta_path);
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = meta_path, .data = meta });
        }
    }.write;

    const sid_unique = "000001a287d8000000000101";
    const sid_sec1 = "000001a287d8000000000102";
    const sid_sec2 = "000001a287d8000000000103";
    const sid_empty = "000001a287d8000000000104";
    try seed(a, sessions, work, sid_unique, "fix\x1b[2J \x1b]0;pwn\x07the\x1b[31;1m build\x1b[0m", 1_797_700_000_000, 400);
    try seed(a, sessions, work, sid_sec1, "dup\x1b]0;pwn\x07sec", 1_797_784_200_000, 300);
    try seed(a, sessions, work, sid_sec2, "dup\x1b[2Jsec", 1_797_784_200_000, 200);
    try seed(a, sessions, work, sid_empty, "\x1b]0;pwn\x07", 1_797_600_000_000, 100);

    const disp_unique = try resolveSessionDisplay(a, sessions, null, work, sid_unique);
    defer disp_unique.deinit(a);
    try std.testing.expectEqualStrings("fix the build", disp_unique.display_label);
    try std.testing.expectEqualStrings("fix the build", disp_unique.hint_target);

    const list = try transcript.listSessionsMerged(work, .{ .path = sessions }, null, a);
    defer transcript.freeSessionList(list, a);
    var roundtrip = try session_query.resolve(a, list, .{ .query = disp_unique.hint_target });
    defer roundtrip.deinit(a);
    try std.testing.expect(roundtrip == .one);
    try std.testing.expectEqualStrings(sid_unique, roundtrip.one.entry.id);

    const disp_collided = try resolveSessionDisplay(a, sessions, null, work, sid_sec1);
    defer disp_collided.deinit(a);
    try std.testing.expect(std.mem.indexOfScalar(u8, disp_collided.display_label, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, disp_collided.display_label, 0x07) == null);
    try std.testing.expectEqualStrings("", disp_collided.hint_target);

    var fallback_w: std.Io.Writer = .fixed(&buf);
    const fb_res = try writeResumeCommandForPlatform(a, &fallback_w, .posix, "metacodes", null, null, disp_collided.hint_target, null);
    try std.testing.expect(!fb_res.fallback);
    try std.testing.expectEqualStrings("metacodes --resume", fallback_w.buffered());

    const disp_empty = try resolveSessionDisplay(a, sessions, null, work, sid_empty);
    defer disp_empty.deinit(a);
    try std.testing.expectEqualStrings(session_query.untitled_session_label, disp_empty.display_label);
    try std.testing.expectEqualStrings("", disp_empty.hint_target);
}
