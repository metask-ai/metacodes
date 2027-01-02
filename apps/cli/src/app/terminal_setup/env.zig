const std = @import("std");

pub const EnvLookup = *const fn (name: [*:0]const u8) ?[]const u8;

pub fn processEnv(name: [*:0]const u8) ?[]const u8 {
    return switch (@import("platform").paths.envInterned(std.mem.span(name))) {
        .value => |value| value,
        .unset => null,
        .table_full => |last| last,
    };
}

fn nonEmpty(value: ?[]const u8) bool {
    return if (value) |raw| raw.len > 0 else false;
}

pub const no_keyboard_enhancement_env = "METACODES_NO_KEYBOARD_ENHANCEMENT";

pub fn keyboardEnhancementOptedOut() bool {
    return processEnv(no_keyboard_enhancement_env) != null;
}

pub const TerminalEnv = struct {
    term: ?[]const u8 = null,
    term_program: ?[]const u8 = null,
    lc_terminal: ?[]const u8 = null,
    tmux: bool = false,
    sty: bool = false,
    zellij: bool = false,
    xterm: bool = false,
    kitty_window: bool = false,

    pub const Multiplexer = enum { none, tmux, gnu_screen, zellij, remote_tmux };

    pub fn fromProcess() TerminalEnv {
        return fromLookup(processEnv);
    }

    pub fn fromLookup(lookup: EnvLookup) TerminalEnv {
        return .{
            .term = lookup("TERM"),
            .term_program = lookup("TERM_PROGRAM"),
            .lc_terminal = lookup("LC_TERMINAL"),
            .tmux = nonEmpty(lookup("TMUX")),
            .sty = nonEmpty(lookup("STY")),
            .zellij = lookup("ZELLIJ") != null,
            .xterm = nonEmpty(lookup("XTERM_VERSION")),
            .kitty_window = nonEmpty(lookup("KITTY_WINDOW_ID")),
        };
    }

    pub fn innerMultiplexer(self: TerminalEnv) Multiplexer {
        if (self.tmux) return .tmux;
        if (self.wrappedByGnuScreen()) return .gnu_screen;
        if (self.zellij) return .zellij;
        if (self.term) |term| if (std.mem.startsWith(u8, term, "tmux")) return .remote_tmux;
        return .none;
    }

    pub fn insideTmux(self: TerminalEnv) bool {
        return self.innerMultiplexer() == .tmux;
    }

    pub fn insideGnuScreen(self: TerminalEnv) bool {
        return self.innerMultiplexer() == .gnu_screen;
    }

    pub fn wrappedByGnuScreen(self: TerminalEnv) bool {
        if (self.sty) return true;
        const term = self.term orelse return false;
        return !self.tmux and std.mem.startsWith(u8, term, "screen");
    }

    pub fn resolvedTermProgram(self: TerminalEnv) ?[]const u8 {
        if (self.term_program) |program| if (program.len > 0) return program;
        if (self.lc_terminal) |terminal| if (std.mem.eql(u8, terminal, "iTerm2")) return "iTerm.app";
        return null;
    }
};

const testing = std.testing;

test "multiplexer layers and terminal program resolution" {
    const screen: TerminalEnv = .{ .term = "screen-256color" };
    try testing.expect(screen.insideGnuScreen());
    try testing.expect(screen.wrappedByGnuScreen());
    const nested: TerminalEnv = .{ .tmux = true, .sty = true, .term = "tmux-256color" };
    try testing.expect(nested.insideTmux());
    try testing.expect(!nested.insideGnuScreen());
    try testing.expect(nested.wrappedByGnuScreen());
    try testing.expectEqual(TerminalEnv.Multiplexer.zellij, (TerminalEnv{ .zellij = true }).innerMultiplexer());
    try testing.expectEqual(TerminalEnv.Multiplexer.remote_tmux, (TerminalEnv{ .term = "tmux-256color" }).innerMultiplexer());
    try testing.expectEqualStrings("iTerm.app", (TerminalEnv{ .lc_terminal = "iTerm2" }).resolvedTermProgram().?);
    try testing.expectEqualStrings("vscode", (TerminalEnv{ .term_program = "vscode", .lc_terminal = "iTerm2" }).resolvedTermProgram().?);
    try testing.expectEqualStrings("iTerm.app", (TerminalEnv{ .term_program = "", .lc_terminal = "iTerm2" }).resolvedTermProgram().?);
}
