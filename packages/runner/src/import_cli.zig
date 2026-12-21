const std = @import("std");
const pfs = @import("metacodes-internal").platform.fs;
const util_fs = @import("metacodes-internal").util.fs;
const transcript = @import("metacodes-internal").core.transcript;
const session_import = @import("metacodes-internal").core.session_import;
const resume_hint = @import("resume_hint.zig");

pub const usage =
    \\usage: metacodes import <claude-code|codex|workbuddy|dsh> <session-file>
    \\
    \\Copies a session saved by another agent into this directory's sessions,
    \\so `metacodes --resume '<title>'` or /resume continues it.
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
            error.SessionTooLarge => "it is larger than a session metacodes can load (16 MiB per message, 128 MiB in all)",
            error.UnsupportedTranscriptFormat => "the target session uses a newer saved-session format version than this build supports; upgrade before continuing",
            else => @errorName(err),
        };
        std.debug.print("error: cannot import {s} as a {s} session: {s}\n", .{ path, source.name(), why });
        return 1;
    };
    const display = resume_hint.resolveSessionDisplay(allocator, sessions_dir, null, raw_cwd, imported.id.bytes[0..]) catch return 0;
    defer display.deinit(allocator);
    var hint_buf: [std.fs.max_path_bytes * 4 + 256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&hint_buf);
    w.print("imported {d} messages as '{s}'\nresume it here with: ", .{ imported.message_count, display.display_label }) catch return 0;
    resume_hint.writeResumeCommand(&w, command_name, explicit_state_dir, explicit_sessions_dir, display.hint_target, null) catch return 0;
    w.writeByte('\n') catch return 0;
    _ = pfs.writeAll(1, w.buffered());
    return 0;
}
