const std = @import("std");

pub fn writeShellWord(w: *std.Io.Writer, word: []const u8) std.Io.Writer.Error!void {
    const bare = word.len > 0 and for (word) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/._-+,:@%=", c) != null)) break false;
    } else true;
    if (bare) return w.writeAll(word);
    try w.writeByte('\'');
    for (word) |c| {
        if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    }
    try w.writeByte('\'');
}

pub fn writeResumeCommand(
    w: *std.Io.Writer,
    command_name: []const u8,
    state_dir: ?[]const u8,
    sessions_dir: ?[]const u8,
    session_id: []const u8,
    model: ?[]const u8,
) std.Io.Writer.Error!void {
    try writeShellWord(w, command_name);
    if (state_dir) |dir| {
        if (dir.len > 0) {
            try w.writeAll(" --state-dir ");
            try writeShellWord(w, dir);
        }
    }
    if (sessions_dir) |dir| {
        if (dir.len > 0) {
            try w.writeAll(" --sessions-dir ");
            try writeShellWord(w, dir);
        }
    }
    try w.writeAll(" --resume ");
    try writeShellWord(w, session_id);
    if (model) |name| {
        if (name.len > 0) {
            try w.writeAll(" --model ");
            try writeShellWord(w, name);
        }
    }
}

test "writeResumeCommand formats flags and shell quoting" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeResumeCommand(&w, "metacodes", null, null, "019a2b3c4d5e6f7a8b9c0d1e", null);
    try std.testing.expectEqualStrings("metacodes --resume 019a2b3c4d5e6f7a8b9c0d1e", w.buffered());

    w = .fixed(&buf);
    try writeResumeCommand(&w, "mc", "/srv/my state", "/srv/it's sessions", "019a2b3c4d5e6f7a8b9c0d1e", "claude sonnet");
    try std.testing.expectEqualStrings(
        "mc --state-dir '/srv/my state' --sessions-dir '/srv/it'\\''s sessions' --resume 019a2b3c4d5e6f7a8b9c0d1e --model 'claude sonnet'",
        w.buffered(),
    );
}
