const std = @import("std");

pub const Key = enum(u8) { shift_enter, ctrl_j, backslash };

pub const Reason = enum { setup_available, restart_terminal, vscode_remote, tmux };

pub const State = union(Key) {
    shift_enter,
    ctrl_j: ?Reason,
    backslash: ?Reason,

    pub fn key(self: State) Key {
        return self;
    }

    pub fn reason(self: State) ?Reason {
        return switch (self) {
            .shift_enter => null,
            .ctrl_j, .backslash => |why| why,
        };
    }

    pub fn text(self: State) [:0]const u8 {
        switch (self) {
            .shift_enter => return comptime word("shift_enter"),
            inline .ctrl_j, .backslash => |why, tag| {
                const known = why orelse return comptime word(@tagName(tag));
                switch (known) {
                    inline else => |r| return comptime word(@tagName(tag)) ++ ":" ++ word(@tagName(r)),
                }
            },
        }
    }
};

fn word(comptime tag: []const u8) [:0]const u8 {
    comptime {
        var out: [tag.len:0]u8 = undefined;
        for (tag, out[0..tag.len]) |c, *o| o.* = if (c == '_') '-' else c;
        out[tag.len] = 0;
        const done = out;
        return &done;
    }
}

const testing = std.testing;

test "a newline state is spelled <key>[:<reason>] with dashes" {
    try testing.expectEqualStrings("shift-enter", (State{ .shift_enter = {} }).text());
    try testing.expectEqualStrings("ctrl-j", (State{ .ctrl_j = null }).text());
    try testing.expectEqualStrings("backslash", (State{ .backslash = null }).text());
    try testing.expectEqualStrings("ctrl-j:setup-available", (State{ .ctrl_j = .setup_available }).text());
    try testing.expectEqualStrings("ctrl-j:restart-terminal", (State{ .ctrl_j = .restart_terminal }).text());
    try testing.expectEqualStrings("ctrl-j:tmux", (State{ .ctrl_j = .tmux }).text());
    try testing.expectEqualStrings("ctrl-j:vscode-remote", (State{ .ctrl_j = .vscode_remote }).text());
    try testing.expectEqualStrings("backslash:setup-available", (State{ .backslash = .setup_available }).text());
    try testing.expectEqualStrings("backslash:vscode-remote", (State{ .backslash = .vscode_remote }).text());
}

test "key and reason read a state back" {
    const waiting: State = .{ .ctrl_j = .restart_terminal };
    try testing.expectEqual(Key.ctrl_j, waiting.key());
    try testing.expectEqual(@as(?Reason, .restart_terminal), waiting.reason());
    const live: State = .shift_enter;
    try testing.expectEqual(Key.shift_enter, live.key());
    try testing.expectEqual(@as(?Reason, null), live.reason());
}
