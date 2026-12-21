const std = @import("std");
const transcript = @import("metacodes-internal").core.transcript;
const session_query = @import("metacodes-internal").core.session_query;

pub fn writeShellWord(w: *std.Io.Writer, word: []const u8) std.Io.Writer.Error!void {
    const bare = word.len > 0 and for (word) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/._-+,:@%=", c) != null)) break false;
    } else true;
    if (bare) return w.writeAll(word);
    try writeSingleQuoted(w, word);
}

pub fn writeSingleQuoted(w: *std.Io.Writer, word: []const u8) std.Io.Writer.Error!void {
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
    target_label: []const u8,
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
    if (target_label.len == 0) {
        try w.writeAll(" --resume");
    } else if (target_label[0] == '-') {
        try w.writeAll(" --resume=");
        try writeSingleQuoted(w, target_label);
    } else {
        try w.writeAll(" --resume ");
        try writeSingleQuoted(w, target_label);
    }
    if (model) |name| {
        if (name.len > 0) {
            try w.writeAll(" --model ");
            try writeShellWord(w, name);
        }
    }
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
            .display_label = try allocator.dupe(u8, "(untitled session)"),
            .hint_target = try allocator.dupe(u8, ""),
        };
    };
    defer transcript.freeSessionList(list, allocator);

    const labels = try session_query.computeDisplayLabels(allocator, list, false, null);
    defer session_query.freeDisplayLabels(allocator, labels);

    for (labels) |info| {
        const entry = list[info.entry_index];
        if (!std.mem.eql(u8, entry.id, sid)) continue;
        const label = if (info.display_label.len > 0) info.display_label else "(untitled session)";
        const owned_label = try allocator.dupe(u8, label);
        errdefer allocator.free(owned_label);

        if (info.display_label.len == 0) {
            return .{
                .display_label = owned_label,
                .hint_target = try allocator.dupe(u8, ""),
            };
        }

        var direct = try session_query.resolve(allocator, list, .{ .query = info.display_label });
        defer direct.deinit(allocator);
        switch (direct) {
            .one => |cand| {
                if (std.mem.eql(u8, cand.entry.id, sid)) {
                    return .{
                        .display_label = owned_label,
                        .hint_target = try allocator.dupe(u8, info.display_label),
                    };
                }
            },
            .ambiguous => |amb| {
                if (amb.cross_source) {
                    const scoped = try std.fmt.allocPrint(allocator, "{s} [{s}]", .{ info.display_label, info.source });
                    errdefer allocator.free(scoped);
                    var scoped_res = try session_query.resolve(allocator, list, .{ .query = scoped });
                    defer scoped_res.deinit(allocator);
                    if (scoped_res == .one and std.mem.eql(u8, scoped_res.one.entry.id, sid)) {
                        return .{
                            .display_label = owned_label,
                            .hint_target = scoped,
                        };
                    }
                    allocator.free(scoped);
                }
            },
            else => {},
        }

        return .{
            .display_label = owned_label,
            .hint_target = try allocator.dupe(u8, ""),
        };
    }

    return .{
        .display_label = try allocator.dupe(u8, "(untitled session)"),
        .hint_target = try allocator.dupe(u8, ""),
    };
}

test "writeResumeCommand formats flags and shell quoting" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeResumeCommand(&w, "metacodes", null, null, "fix the build", null);
    try std.testing.expectEqualStrings("metacodes --resume 'fix the build'", w.buffered());

    w = .fixed(&buf);
    try writeResumeCommand(&w, "mc", "/srv/my state", "/srv/it's sessions", "it's broken · 12-19 16:56", "claude sonnet");
    try std.testing.expectEqualStrings(
        "mc --state-dir '/srv/my state' --sessions-dir '/srv/it'\\''s sessions' --resume 'it'\\''s broken · 12-19 16:56' --model 'claude sonnet'",
        w.buffered(),
    );

    w = .fixed(&buf);
    try writeResumeCommand(&w, "metacodes", null, null, "-leading-dash", null);
    try std.testing.expectEqualStrings("metacodes --resume='-leading-dash'", w.buffered());

    w = .fixed(&buf);
    try writeResumeCommand(&w, "metacodes", null, null, "", "claude sonnet");
    try std.testing.expectEqualStrings("metacodes --resume --model 'claude sonnet'", w.buffered());
}
