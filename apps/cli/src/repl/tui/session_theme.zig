const std = @import("std");
const theme_mod = @import("theme.zig");
const term = @import("term.zig");
const color_probe = @import("color_probe.zig");
const config = @import("config.zig");
const bg_probe = @import("bg_probe.zig");
const input = @import("../input.zig");

pub var theme: theme_mod.Theme = theme_mod.no_color;
pub var variant: theme_mod.Variant = .auto;

pub fn use(chosen: theme_mod.Variant) void {
    variant = chosen;
    theme = theme_mod.select(chosen, color_probe.detect(1));
}

pub fn set(chosen: theme_mod.Variant, state_root: []const u8) !bool {
    use(chosen);
    if (state_root.len == 0) return false;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    try config.saveTheme(arena.allocator(), state_root, chosen);
    return true;
}

/// The TUI theme for this terminal: monochrome under `--no-theme`; otherwise
/// the `theme` persisted in `<state root>/config.json`, else auto. Auto on a
/// colour terminal asks the terminal for its background (OSC 11, a short
/// raw-mode read of stdin) and settles on dark or light (as mecode does). A
/// persisted variant wins over the probe; `METACODES_NO_PROBE` and a terminal
/// without colour skip it.
///
/// The interactive REPL must also know before it first takes the terminal
/// whether to turn on the Kitty keyboard protocol (Shift+Enter as a newline).
/// A terminal `input.keyboardPolicy` cannot place from its environment is
/// asked in the same round trip as its background (#327), and one whose
/// environment does not tell whether it re-wraps on a resize is asked its
/// name (XTVERSION, DA2: `term.reflowFromEnv`); `METACODES_NO_PROBE` skips
/// every question, leaving the protocol off.
pub fn resolveInteractiveTerminal(allocator: std.mem.Allocator, no_theme: bool, state_root: []const u8) theme_mod.Variant {
    const persisted = if (no_theme or state_root.len == 0) null else config.loadTheme(allocator, state_root);
    const resolved: theme_mod.Variant = if (no_theme) .monochrome else persisted orelse .auto;
    if (std.c.getenv("METACODES_NO_PROBE") != null) return resolved;
    const want: bg_probe.Want = .{
        .background = resolved == .auto and color_probe.detect(1) != .none,
        .keyboard = input.keyboardPolicy() == .probe,
        .identity = term.reflowNeedsProbe(),
    };
    if (!want.any()) return resolved;
    // The interactive REPL takes the terminal next: a round its deadline cut
    // short keeps reading its answers until then (`bg_probe.handOver`).
    const answer = bg_probe.probe(want, true);
    if (want.keyboard) input.recordKeyboardProbe(answer.keyboard == .supported);
    if (want.identity) term.recordProbeAnswers(answer.xtversion.text(), answer.da2.text());
    if (resolved != .auto) return resolved;
    const bg = answer.background orelse return resolved;
    return if (bg_probe.isLight(bg)) .light else .dark;
}
