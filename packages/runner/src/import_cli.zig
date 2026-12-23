const std = @import("std");
const pfs = @import("metacodes-internal").platform.fs;
const util_fs = @import("metacodes-internal").util.fs;
const transcript = @import("metacodes-internal").core.transcript;
const session_query = @import("metacodes-internal").core.session_query;
const session_import = @import("metacodes-internal").core.session_import;
const state_root_mod = @import("metacodes-base").util.state_root;
const resume_hint = @import("resume_hint.zig");

pub const usage =
    \\usage: metacodes import <claude-code|codex|workbuddy|dsh> <session-file>
    \\
    \\Copies a session saved by another agent into this directory's sessions,
    \\so `metacodes --resume "<title>"` or /resume continues it.
    \\Where each agent keeps its sessions:
    \\  claude-code  ~/.claude/projects/<project>/<session>.jsonl
    \\  codex        ~/.codex/sessions/<yyyy>/<mm>/<dd>/rollout-*.jsonl
    \\  workbuddy    ~/.workbuddy/projects/<project>/<session>.jsonl (CodeBuddy Code: ~/.codebuddy/projects/...)
    \\  dsh          ~/.dsh/sessions/<project>/<session>/session.v<N>.jsonl[.zstd]
    \\Text, images, tool calls and their results are kept; thinking is not.
    \\
;

fn stdoutPrint(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = pfs.writeAll(1, line);
}

pub fn run(
    args: *std.process.Args.Iterator,
    allocator: std.mem.Allocator,
    sessions_dir: []const u8,
    explicit_state_dir: ?[]const u8,
    explicit_sessions_dir: ?[]const u8,
    command_name: []const u8,
) u8 {
    const source_name = args.next() orelse {
        std.debug.print("{s}", .{usage});
        return 2;
    };
    if (std.mem.eql(u8, source_name, "--help") or std.mem.eql(u8, source_name, "-h")) {
        stdoutPrint("{s}", .{usage});
        return 0;
    }
    const source = session_import.Source.fromName(source_name) orelse {
        std.debug.print("error: unknown source '{s}'\n{s}", .{ source_name, usage });
        return 2;
    };
    const path = args.next() orelse {
        std.debug.print("{s}", .{usage});
        return 2;
    };
    if (args.next()) |extra| {
        std.debug.print("error: unexpected argument '{s}'\n{s}", .{ extra, usage });
        return 2;
    }

    const raw_cwd = util_fs.getCwd(allocator) catch {
        std.debug.print("error: cannot read the current directory\n", .{});
        return 1;
    };
    defer allocator.free(raw_cwd);
    const canon_cwd = transcript.canonicalSessionCwd(allocator, raw_cwd) catch null;
    defer if (canon_cwd) |c| allocator.free(c);

    const imported = session_import.importFile(allocator, .{ .path = sessions_dir }, canon_cwd orelse raw_cwd, source, path) catch |err| {
        const why = switch (err) {
            error.FileNotReadable => "the file cannot be read",
            error.SessionFileTooLarge => "the file is larger than 256 MiB",
            error.InvalidSession => "it is not a session file this source writes",
            error.EmptySession => "it holds no messages",
            error.SessionTooLarge => "it is larger than a session metacodes can load (128 MiB in all, 16 MiB for one text, tool input or result)",
            error.UnsupportedTranscriptFormat => "the target session uses a newer saved-session format version than this build supports; upgrade before continuing",
            else => @errorName(err),
        };
        std.debug.print("error: cannot import {s} as a {s} session: {s}\n", .{ path, source.name(), why });
        return 1;
    };
    const legacy_root: ?transcript.StateRoot = if (state_root_mod.legacySessionsRoot()) |p| .{ .path = p } else null;
    var hint_buf: [std.fs.max_path_bytes * 4 + 256]u8 = undefined;
    const output = formatImportOutput(
        allocator,
        sessions_dir,
        legacy_root,
        raw_cwd,
        imported.id.bytes[0..],
        imported.message_count,
        command_name,
        explicit_state_dir,
        explicit_sessions_dir,
        &hint_buf,
    );
    _ = pfs.writeAll(1, output);
    return 0;
}

pub fn formatImportOutput(
    allocator: std.mem.Allocator,
    sessions_dir: []const u8,
    legacy_root: ?transcript.StateRoot,
    raw_cwd: []const u8,
    sid: []const u8,
    message_count: usize,
    command_name: []const u8,
    explicit_state_dir: ?[]const u8,
    explicit_sessions_dir: ?[]const u8,
    out_buf: []u8,
) []const u8 {
    if (resume_hint.resolveSessionDisplay(allocator, sessions_dir, legacy_root, raw_cwd, sid)) |display| {
        defer display.deinit(allocator);
        if (session_query.sanitizeTerminalDisplay(allocator, display.display_label)) |clean_label| {
            defer allocator.free(clean_label);
            const shown = session_query.displayLabelOrUntitled(clean_label);
            var w: std.Io.Writer = .fixed(out_buf);
            const header_ok = blk: {
                w.print("imported {d} messages as '{s}'\n", .{ message_count, shown }) catch break :blk false;
                break :blk true;
            };
            if (header_ok) {
                const header_len = w.buffered().len;
                const hint_res = blk: {
                    w.writeAll("resume it here with: ") catch break :blk @as(?resume_hint.ResumeCommandOutcome, null);
                    const outcome = resume_hint.writeResumeCommand(
                        allocator,
                        &w,
                        command_name,
                        explicit_state_dir,
                        explicit_sessions_dir,
                        display.hint_target,
                        null,
                    ) catch |err| switch (err) {
                        error.Unquotable => return out_buf[0..header_len],
                        error.OutOfMemory, error.WriteFailed => break :blk @as(?resume_hint.ResumeCommandOutcome, null),
                    };
                    w.writeByte('\n') catch break :blk @as(?resume_hint.ResumeCommandOutcome, null);
                    if (outcome.fallback) {
                        w.print("{s}\n", .{resume_hint.windows_fallback_note}) catch break :blk @as(?resume_hint.ResumeCommandOutcome, null);
                    }
                    break :blk @as(?resume_hint.ResumeCommandOutcome, outcome);
                };
                if (hint_res != null) return w.buffered();
            }
        } else |_| {}
    } else |_| {}
    return std.fmt.bufPrint(
        out_buf,
        "imported {d} messages\nresume it here with: {s} --resume\n",
        .{ message_count, command_name },
    ) catch std.fmt.bufPrint(
        out_buf,
        "imported {d} messages\nresume it here with: metacodes --resume\n",
        .{message_count},
    ) catch "";
}

test "formatImportOutput falls back to bare --resume on OOM and strips malicious titles" {
    const a = std.testing.allocator;
    const session_id_mod = @import("metacodes-internal").core.session_id;
    var out_buf: [1024]u8 = undefined;

    const oom_out = formatImportOutput(
        std.testing.failing_allocator,
        "/nonexistent",
        null,
        "/work",
        "000001a287d8000000000201",
        3,
        "mc",
        null,
        null,
        &out_buf,
    );
    try std.testing.expectEqualStrings("imported 3 messages\nresume it here with: mc --resume\n", oom_out);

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

    const sid_str = "000001a287d8000000000202";
    const sid = session_id_mod.SessionId.fromSlice(sid_str).?;
    const canon = try transcript.canonicalSessionCwd(a, work);
    defer a.free(canon);
    const dir = try transcript.sessionDir(a, .{ .path = sessions }, canon, sid);
    defer a.free(dir);
    try util_fs.mkdirParents(dir);
    const meta = try std.json.Stringify.valueAlloc(a, .{
        .format_version = @as(u32, 1),
        .writer_product = "metacodes",
        .creator_product = "metacodes",
        .kernel_version = "0.23.0",
        .model = "m",
        .created_at_ms = @as(i64, 1_797_700_000_000),
        .last_modified_ns = @as(i64, 500),
        .message_count = @as(usize, 2),
        .title_guess = "a\x1b]0;pwn\x07\x1b[31mb",
        .custom_title = "",
        .archived = false,
    }, .{});
    defer a.free(meta);
    const meta_path = try std.fs.path.join(a, &.{ dir, "meta.json" });
    defer a.free(meta_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = meta_path, .data = meta });

    const normal_out = formatImportOutput(a, sessions, null, work, sid_str, 2, "metacodes", null, null, &out_buf);
    if (@import("builtin").os.tag == .windows) {
        try std.testing.expectEqualStrings("imported 2 messages as 'ab'\nresume it here with: metacodes --resume \"ab\"\n", normal_out);
    } else {
        try std.testing.expectEqualStrings("imported 2 messages as 'ab'\nresume it here with: metacodes --resume 'ab'\n", normal_out);
    }
    try std.testing.expect(std.mem.indexOfScalar(u8, normal_out, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, normal_out, 0x07) == null);
}

test "import usage spells the resume command with double quotes that cmd.exe, PowerShell and POSIX shells all accept" {
    try std.testing.expect(std.mem.indexOf(u8, usage, "metacodes --resume \"<title>\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "'<title>'") == null);
}
