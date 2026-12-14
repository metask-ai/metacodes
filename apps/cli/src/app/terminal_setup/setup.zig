//! `/terminal-setup` and `metacodes terminal-setup` (metacodes#386): teach a
//! terminal that cannot report Shift+Enter on its own to send a sequence
//! metacodes reads as a newline.
//!
//! Terminals that speak the Kitty keyboard protocol need nothing (metacodes
//! turns it on, `repl/input.zig`, unless `METACODES_NO_KEYBOARD_ENHANCEMENT`
//! is set). Apple Terminal speaks no such protocol and
//! VS Code's xterm.js is on the protocol's deny-list, so on both Shift+Enter is
//! a plain Return. Their own configuration can bind it instead:
//! - Apple Terminal: Shift+Return in the profile's key map (`apple_terminal.zig`);
//! - VS Code and its forks: a `keybindings.json` entry (`vscode.zig`).
//!
//! Both send ESC CR (`newline_sequence`): the Meta+Return Claude Code's own
//! VS Code binding sends, which `KeyParser` reads as `.shift_enter`, and which
//! shells take for a line break rather than for a command to run.
//!
//! Every change is backed up first (`<state root>/terminal-setup/`) and
//! recorded (`installed.json` there), so `--restore` undoes exactly what this
//! command did and leaves the user's own settings alone.

const std = @import("std");
const builtin = @import("builtin");
const paths = @import("platform").paths;
const process = @import("platform").process;
const util_fs = @import("metacodes-base").util.fs;
const util_time = @import("metacodes-base").util.time;
const files = @import("files.zig");
const vscode = @import("vscode.zig");
const apple = @import("apple_terminal.zig");
pub const newline = @import("newline.zig");
const offer = @import("offer.zig");
const input = @import("../../repl/input.zig");
const TerminalEnv = @import("../../repl/tui/term.zig").TerminalEnv;

/// What Shift+Enter sends once set up: ESC CR.
pub const newline_sequence = "\x1b\r";

/// The process environment this module reads (one struct so detection is a
/// pure function of it in tests).
pub const Env = struct {
    terminal: TerminalEnv = .{},
    term_program_version: ?[]const u8 = null,
    /// `VSCODE_GIT_ASKPASS_MAIN`: a script inside the VS Code install.
    vscode_askpass_main: ?[]const u8 = null,
    path: ?[]const u8 = null,
    cursor_trace_id: bool = false,
    /// `__CFBundleIdentifier` (macOS: the app that started the shell).
    bundle_id: ?[]const u8 = null,
    vscode_portable: ?[]const u8 = null,
    vscode_appdata: ?[]const u8 = null,
    /// Codespaces, a dev container, or WSL: the editor window is elsewhere.
    remote_session: bool = false,
    appdata: ?[]const u8 = null,
    xdg_config_home: ?[]const u8 = null,
    home: ?[]const u8 = null,
    no_keyboard_enhancement: bool = false,
    no_probe: bool = false,
    os: Os = switch (builtin.os.tag) {
        .macos => .macos,
        .windows => .windows,
        else => .other,
    },

    pub const Os = enum { macos, windows, other };

    pub fn fromProcess(arena: std.mem.Allocator) error{OutOfMemory}!Env {
        const vars = try paths.environment(arena);
        const Lookup = struct {
            vars: []const [:0]const u8,
            fn get(self: @This(), name: []const u8) ?[]const u8 {
                for (self.vars) |entry| {
                    const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
                    if (eq == 0) continue; // Windows' per-drive `=C:` entries
                    const key = entry[0..eq];
                    const same = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(key, name) else std.mem.eql(u8, key, name);
                    if (same) return if (entry.len > eq + 1) entry[eq + 1 ..] else null;
                }
                return null;
            }
            fn has(self: @This(), name: []const u8) bool {
                for (self.vars) |entry| {
                    const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
                    if (eq == 0) continue;
                    const key = entry[0..eq];
                    if (if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(key, name) else std.mem.eql(u8, key, name)) return true;
                }
                return false;
            }
        };
        const env: Lookup = .{ .vars = vars };
        return .{
            .terminal = TerminalEnv.fromProcess(),
            .term_program_version = env.get("TERM_PROGRAM_VERSION"),
            .vscode_askpass_main = env.get("VSCODE_GIT_ASKPASS_MAIN"),
            .path = env.get("PATH"),
            .cursor_trace_id = env.get("CURSOR_TRACE_ID") != null,
            .bundle_id = env.get("__CFBundleIdentifier"),
            .vscode_portable = env.get("VSCODE_PORTABLE"),
            .vscode_appdata = env.get("VSCODE_APPDATA"),
            .remote_session = env.get("CODESPACES") != null or env.get("REMOTE_CONTAINERS") != null or env.get("WSL_DISTRO_NAME") != null,
            .appdata = env.get("APPDATA"),
            .xdg_config_home = env.get("XDG_CONFIG_HOME"),
            .home = paths.homeDir(),
            .no_keyboard_enhancement = input.keyboardEnhancementOptedOut(),
            .no_probe = env.has("METACODES_NO_PROBE"),
        };
    }
};

/// The terminal this session runs in, as far as setup goes.
pub const Host = union(enum) {
    apple_terminal,
    vscode,
    /// A VS Code window on another machine (Remote-SSH, WSL, a container).
    vscode_remote,
    /// Reports Shift+Enter distinctly already; the display name.
    native: []const u8,
    tmux,
    /// Anything else: `TERM_PROGRAM`, when set.
    other: ?[]const u8,
};

/// Terminals metacodes turns the Kitty keyboard protocol on for from their
/// environment alone (`input.classifyKittyKeyboard`'s allow-list; a test keeps
/// the two in step), with the names people know them by.
const native_term_programs = [_]struct { []const u8, []const u8 }{
    .{ "iTerm.app", "iTerm2" },
    .{ "WezTerm", "WezTerm" },
    .{ "ghostty", "Ghostty" },
    .{ "WarpTerminal", "Warp" },
};

pub fn detect(env: Env) Host {
    switch (env.terminal.innerMultiplexer()) {
        .tmux => return .tmux,
        .gnu_screen, .zellij, .remote_tmux => return .{ .other = null },
        .none => {},
    }
    // TERM is the terminal's own; TERM_PROGRAM may be inherited from the one
    // that started it (kitty opened from Terminal.app), as in input.zig.
    if (env.terminal.term) |term| {
        if (std.mem.indexOf(u8, term, "kitty") != null) return .{ .native = "kitty" };
        if (std.mem.eql(u8, term, "xterm-ghostty")) return .{ .native = "Ghostty" };
    }
    const tp = env.terminal.resolvedTermProgram() orelse return .{ .other = null };
    if (std.mem.eql(u8, tp, "Apple_Terminal")) return .apple_terminal;
    if (std.mem.eql(u8, tp, "vscode")) return if (vscode.isRemote(env)) .vscode_remote else .vscode;
    for (native_term_programs) |entry| if (std.mem.eql(u8, tp, entry[0])) return .{ .native = entry[1] };
    return .{ .other = tp };
}

// ── The install record ─────────────────────────────────────────────────────

pub const Record = struct {
    schema: u32 = 1,
    apple_terminal: ?AppleEntry = null,
    vscode: []const VscodeEntry = &.{},

    pub const AppleEntry = struct {
        domain: []const u8,
        profiles: []const apple.Installed,
        /// The Terminal process that was running when the mapping went in (or
        /// null: none was): it still sends a plain Return, a later one does not.
        terminal_pid: ?i32 = null,
        backups: []const []const u8 = &.{},
    };

    pub const VscodeEntry = struct {
        /// The path setup was given (a link stays a link; its file was changed).
        keybindings: []const u8,
        /// The build's user-data folder (`Code`, `Cursor`, …); null for a file
        /// named with `--keybindings`.
        product: ?[]const u8 = null,
        /// The file before the binding went in, by its name in
        /// `<state root>/terminal-setup/` (`backupPath`); null when there was no file.
        backup: ?[]const u8 = null,
    };
};

fn setupDir(arena: std.mem.Allocator, state_root: []const u8) error{OutOfMemory}![]const u8 {
    return std.fs.path.join(arena, &.{ state_root, "terminal-setup" });
}

fn recordPath(arena: std.mem.Allocator, state_root: []const u8) error{OutOfMemory}![]const u8 {
    return std.fs.path.join(arena, &.{ state_root, "terminal-setup", "installed.json" });
}

fn backupName(recorded: []const u8) []const u8 {
    const cut = std.mem.lastIndexOfAny(u8, recorded, "/\\") orelse return recorded;
    return recorded[cut + 1 ..];
}

fn backupPath(arena: std.mem.Allocator, state_root: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    return std.fs.path.join(arena, &.{ state_root, "terminal-setup", backupName(name) });
}

fn withBackupNames(arena: std.mem.Allocator, record: Record) error{OutOfMemory}!Record {
    var named = record;
    if (named.apple_terminal) |*entry| {
        const names = try arena.alloc([]const u8, entry.backups.len);
        for (entry.backups, names) |recorded, *name| name.* = backupName(recorded);
        entry.backups = names;
    }
    const entries = try arena.alloc(Record.VscodeEntry, record.vscode.len);
    for (record.vscode, entries) |recorded, *entry| {
        entry.* = recorded;
        if (recorded.backup) |backup| entry.backup = backupName(backup);
    }
    named.vscode = entries;
    return named;
}

pub const RecordError = error{ OutOfMemory, RecordUnreadable };

/// The record under `state_root`, empty when there is none. A record file that
/// cannot be read or parsed is `error.RecordUnreadable`: saving over it would
/// drop what it lists, so nothing changes until it is fixed. Backups come back
/// as names, whatever path an older record kept them under.
pub fn loadRecord(arena: std.mem.Allocator, state_root: []const u8) RecordError!Record {
    if (state_root.len == 0) return .{};
    const path = try recordPath(arena, state_root);
    const bytes = files.read(arena, path) catch |err| switch (err) {
        error.NotFound => return .{},
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.RecordUnreadable,
    };
    const record = std.json.parseFromSliceLeaky(Record, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.RecordUnreadable,
    };
    return withBackupNames(arena, record);
}

/// `loadRecord`, saying why it stops when the record cannot be read.
fn loadRecordOrSay(arena: std.mem.Allocator, state_root: []const u8, out: *std.Io.Writer) error{OutOfMemory}!?Record {
    return loadRecord(arena, state_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RecordUnreadable => {
            say(out, "The install record {s} cannot be read: nothing changed. Fix it or move it away, then run this again.", .{try recordPath(arena, state_root)});
            return null;
        },
    };
}

fn saveRecord(arena: std.mem.Allocator, state_root: []const u8, record: Record) !void {
    const path = try recordPath(arena, state_root);
    if (record.apple_terminal == null and record.vscode.len == 0) {
        files.remove(path);
        return;
    }
    const body = try std.json.Stringify.valueAlloc(arena, record, .{ .whitespace = .indent_2 });
    try files.writeAtomic(path, body, true);
}

// ── Running the command ────────────────────────────────────────────────────

pub const Action = enum {
    install,
    /// Undo what the record says this command did.
    restore,
    /// Say what `install` would change, and change nothing.
    preview,
};

/// What to configure when the user names it instead of detection.
pub const Target = union(enum) {
    apple_terminal,
    vscode: vscode.Product,
    /// A `keybindings.json` of a VS Code build (custom `--user-data-dir`, a profile).
    keybindings: []const u8,
};

pub const Request = struct {
    action: Action = .install,
    target: ?Target = null,
};

pub const Context = struct {
    env: Env,
    state_root: []const u8,
    apple: apple.Store = .{},
    now_unix: i64,
    /// The Terminal.app process running now (`apple.runningTerminalPid`).
    terminal_pid: ?i32 = null,
    /// The REPL turns the Kitty keyboard protocol on for this terminal
    /// (`input.shouldEnableKittyKeyboard`): Shift+Enter works without setup.
    keyboard_protocol: bool = false,
    /// How to spell the undo command where the report is read.
    restore_hint: []const u8 = "metacodes terminal-setup --restore",
};

pub const Outcome = enum { changed, unchanged, refused, failed };

pub const Report = struct {
    outcome: Outcome,
};

fn say(out: *std.Io.Writer, comptime fmt: []const u8, args: anytype) void {
    out.print(fmt ++ "\n", args) catch {};
}

/// `bytes` with control characters spelled out (`\e`, `\r`, `\xNN`), for a
/// mapping's value in a message.
fn printable(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (bytes) |c| switch (c) {
        0x1b => try out.appendSlice(arena, "\\e"),
        '\r' => try out.appendSlice(arena, "\\r"),
        '\n' => try out.appendSlice(arena, "\\n"),
        '\t' => try out.appendSlice(arena, "\\t"),
        0x00...0x08, 0x0b, 0x0c, 0x0e...0x1a, 0x1c...0x1f, 0x7f => try out.print(arena, "\\x{x:0>2}", .{c}),
        else => try out.append(arena, c),
    };
    return out.items;
}

const effect_note = "Shift+Enter sends Esc+Return to every program there, not only to metacodes: zsh, for one, inserts a line break instead of running the command.";

/// Runs `req`, writing what it found, what it changes, where the backup goes
/// and what happened to `out`, in that order.
pub fn run(gpa: std.mem.Allocator, ctx: Context, req: Request, out: *std.Io.Writer) Report {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    apple.clearFailure();
    return runIn(arena, ctx, req, out) catch |err| {
        say(out, "Terminal setup failed: {s}.", .{@errorName(err)});
        return .{ .outcome = .failed };
    };
}

fn runIn(arena: std.mem.Allocator, ctx: Context, req: Request, out: *std.Io.Writer) !Report {
    if (req.action == .restore) return restoreAll(arena, ctx, req.target, out);
    if (ctx.env.no_keyboard_enhancement) say(out, "{s} is set: metacodes keeps the Kitty keyboard protocol and modifyOtherKeys off in every terminal.", .{input.no_keyboard_enhancement_env});
    const target: Target = req.target orelse switch (detect(ctx.env)) {
        .apple_terminal => .apple_terminal,
        .vscode => .{ .vscode = vscode.product(arena, ctx.env) },
        .vscode_remote => {
            say(out, "Terminal: VS Code, attached to another machine (remote, WSL or container).", .{});
            say(out, "Its key bindings live on the machine that shows the window, not here. There, open the Command Palette, run \"Preferences: Open Keyboard Shortcuts (JSON)\", and add:", .{});
            say(out, "{s}", .{vscode.manual_snippet});
            say(out, "(or run `metacodes terminal-setup` in a terminal on that machine).", .{});
            return .{ .outcome = .refused };
        },
        .native => |name| {
            if (ctx.env.no_keyboard_enhancement) {
                say(out, "Terminal: {s}. With the protocol off, Shift+Enter arrives as a plain Return and submits: unset the variable for a newline from Shift+Enter, or press Ctrl+J, or end a line with \\ and press Enter.", .{name});
                return .{ .outcome = .unchanged };
            }
            say(out, "Terminal: {s}. It reports Shift+Enter distinctly and metacodes turns its keyboard protocol on there: Shift+Enter already inserts a newline. Nothing to set up.", .{name});
            return .{ .outcome = .unchanged };
        },
        .tmux => {
            say(out, "Terminal: tmux. metacodes cannot configure tmux, and the terminal around it is not visible from here.", .{});
            say(out, "Run /terminal-setup in that terminal outside tmux if it needs setup. For Shift+Enter inside tmux, tmux must forward extended keys in CSI u form (see `extended-keys` and `extended-keys-format` in tmux(1)).", .{});
            say(out, "Without it, press Ctrl+J for a newline, or end a line with \\ and press Enter.", .{});
            return .{ .outcome = .refused };
        },
        .other => |name| {
            if (ctx.keyboard_protocol) {
                say(out, "Terminal: {s}. metacodes turns its keyboard protocol on for this terminal, so Shift+Enter already inserts a newline. Nothing to set up.", .{name orelse "not named (TERM_PROGRAM is not set)"});
                return .{ .outcome = .unchanged };
            }
            say(out, "Terminal: {s}. metacodes has no setup for it.", .{name orelse "not recognized (TERM_PROGRAM is not set)"});
            say(out, "To get a newline from Shift+Enter, bind Shift+Enter in the terminal's own settings to send Esc followed by Return (the bytes 1b 0d, often written \\e\\r or \\u001b\\r); metacodes reads that as a newline.", .{});
            say(out, "  Alacritty (alacritty.toml): [[keyboard.bindings]] key = \"Return\", mods = \"Shift\", chars = \"\\u001b\\r\"", .{});
            say(out, "Apple Terminal and VS Code (or Cursor, Windsurf, VSCodium) can be set up from here: metacodes terminal-setup --terminal apple-terminal|vscode|cursor|windsurf|vscodium.", .{});
            say(out, "Until then, press Ctrl+J for a newline, or end a line with \\ and press Enter.", .{});
            return .{ .outcome = .unchanged };
        },
    };
    if (ctx.state_root.len == 0) {
        say(out, "Terminal setup needs metacodes' state directory for its backup and record, and none is set (--state-dir / METACODES_HOME / HOME).", .{});
        return .{ .outcome = .refused };
    }
    const report: Report = switch (target) {
        .apple_terminal => try installApple(arena, ctx, req.action == .preview, out),
        .vscode => |p| blk: {
            const path = try vscode.keybindingsPath(arena, ctx.env, p) orelse {
                say(out, "Terminal: {s}. No home directory to find its keybindings.json under; pass it with --keybindings <file>.", .{p.display});
                break :blk .{ .outcome = .refused };
            };
            break :blk try installVscode(arena, ctx, p.display, p.data_folder, path, req.action == .preview, out);
        },
        .keybindings => |path| try installVscode(arena, ctx, "VS Code", null, path, req.action == .preview, out),
    };
    if (try offer.targetKey(arena, ctx.env, target)) |host| {
        if (req.action == .preview) {
            say(out, "{s}", .{try offer.status(arena, ctx.state_root, host)});
        } else {
            offer.settle(arena, ctx.state_root, host, .yes);
        }
    }
    return report;
}

pub fn appleProfilesToMap(arena: std.mem.Allocator, ctx: Context) []const []const u8 {
    if (builtin.os.tag != .macos or ctx.state_root.len == 0) return &.{};
    const dir = setupDir(arena, ctx.state_root) catch return &.{};
    util_fs.mkdirParents(dir) catch return &.{};
    const work = workPath(arena, dir, "ask") catch return &.{};
    defer files.remove(work);
    const prefs = apple.Prefs.exportTo(arena, ctx.apple, work) catch return &.{};
    const ready = switch (apple.plan(&prefs) catch return &.{}) {
        .ready => |ready| ready,
        .conflict, .not_saved, .unaddressable, .missing_profile => return &.{},
    };
    const names = arena.alloc([]const u8, ready.steps.len) catch return &.{};
    for (ready.steps, names) |step, *name| name.* = step.profile;
    return names;
}

/// The file a configuration path stands for: itself, or the file a link
/// resolves to (writing the link would replace it with a plain file). null
/// after saying why for a link to nothing.
fn resolveConfig(arena: std.mem.Allocator, path: []const u8, out: *std.Io.Writer) error{OutOfMemory}!?[]const u8 {
    return switch (try files.link(arena, path)) {
        .none => path,
        .to => |real| blk: {
            say(out, "{s} is a link to {s}: that file is the one changed, and the link stays.", .{ path, real });
            break :blk real;
        },
        .dangling => blk: {
            say(out, "{s} is a link to a file that does not exist: left unchanged. Fix the link, then run this again.", .{path});
            break :blk null;
        },
    };
}

fn sayWriteFailed(out: *std.Io.Writer, path: []const u8, real: []const u8, err: anyerror) void {
    if (std.mem.eql(u8, path, real)) {
        say(out, "Could not write {s} ({s}): left unchanged.", .{ path, @errorName(err) });
    } else {
        say(out, "Could not write {s} ({s}), the file {s} links to: left unchanged. If another tool manages that file (home-manager, a dotfiles repository), add the binding there.", .{ real, @errorName(err), path });
    }
}

/// Whether the binding is in every `keybindings.json` a window of this build
/// may read: the Default profile's (`default_installed`) and the file of each
/// profile with shortcuts of its own. Unknown profiles count as missing it.
fn inEveryProfile(arena: std.mem.Allocator, default_installed: bool, profiles: vscode.Profiles) bool {
    if (!default_installed) return false;
    switch (profiles) {
        .unknown => return false,
        .known => |list| for (list) |p| {
            const file = p.keybindings orelse return false;
            const src = files.read(arena, file) catch return false;
            if ((vscode.classify(arena, src) catch return false) != .installed) return false;
        },
    }
    return true;
}

/// `arg` as one word of a command for `os`'s shell. Windows: in double quotes,
/// one word for cmd.exe (which keeps single quotes as part of the word) and
/// for PowerShell unless the path holds `$` or a backtick; a Windows file name
/// cannot hold `"`. POSIX: in single quotes, each `'` written as `'\''`.
fn shellArg(arena: std.mem.Allocator, os: Env.Os, arg: []const u8) error{OutOfMemory}![]const u8 {
    if (os == .windows) return std.fmt.allocPrint(arena, "\"{s}\"", .{arg});
    return std.fmt.allocPrint(arena, "'{s}'", .{try std.mem.replaceOwned(u8, arena, arg, "'", "'\\''")});
}

/// Tells which profiles read a `keybindings.json` of their own, and how to
/// set each up.
fn sayProfiles(arena: std.mem.Allocator, out: *std.Io.Writer, os: Env.Os, display: []const u8, profiles: vscode.Profiles) void {
    switch (profiles) {
        .unknown => say(out, "{s}'s profile list (globalStorage/storage.json) could not be read. A window that uses a profile with keyboard shortcuts of its own reads that profile's keybindings.json: set it up with metacodes terminal-setup --keybindings <that file>.", .{display}),
        .known => |list| {
            if (list.len == 0) return;
            say(out, "{s} has profiles with keyboard shortcuts of their own; a window that uses one reads that profile's keybindings.json, not this one:", .{display});
            for (list) |p| {
                const file = p.keybindings orelse {
                    say(out, "  \"{s}\": its folder could not be placed; add the binding through Preferences: Open Keyboard Shortcuts (JSON) in a window that uses it.", .{p.name});
                    continue;
                };
                const has = blk: {
                    const src = files.read(arena, file) catch break :blk false;
                    break :blk (vscode.classify(arena, src) catch break :blk false) == .installed;
                };
                if (has) {
                    say(out, "  \"{s}\": set up already ({s}).", .{ p.name, file });
                } else {
                    const word = shellArg(arena, os, file) catch file;
                    say(out, "  \"{s}\": metacodes terminal-setup --keybindings {s}", .{ p.name, word });
                }
            }
        },
    }
}

fn installVscode(arena: std.mem.Allocator, ctx: Context, display: []const u8, product: ?[]const u8, path: []const u8, preview: bool, out: *std.Io.Writer) !Report {
    say(out, "Terminal: {s} (integrated terminal).", .{display});
    const user_dir = std.fs.path.dirname(path) orelse path;
    if (!files.exists(user_dir)) {
        say(out, "Its settings folder is not at {s}. For an install started with --user-data-dir, a portable one, or a profile with its own shortcuts, name the file: metacodes terminal-setup --keybindings <path to keybindings.json>.", .{user_dir});
        return .{ .outcome = .refused };
    }
    var record = try loadRecordOrSay(arena, ctx.state_root, out) orelse return .{ .outcome = .refused };
    const real = try resolveConfig(arena, path, out) orelse return .{ .outcome = .refused };
    const src: ?[]const u8 = files.read(arena, real) catch |err| switch (err) {
        error.NotFound => null,
        else => {
            say(out, "Could not read {s} ({s}).", .{ real, @errorName(err) });
            return .{ .outcome = .failed };
        },
    };
    const status = vscode.classify(arena, src) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJsonc, error.NotAnArray => {
            say(out, "{s} is not a list of key bindings ({s}): left unchanged. Fix it in {s}, then run this again.", .{ real, if (err == error.NotAnArray) "its top level is not an array" else "it does not parse", display });
            return .{ .outcome = .refused };
        },
    };
    // Profiles matter for the build's own file; a file named with
    // --keybindings is the one the user means.
    const profiles: vscode.Profiles = if (product != null) try vscode.ownShortcutProfiles(arena, user_dir) else .{ .known = &.{} };
    switch (status) {
        .installed => {
            say(out, "Already set up: {s} makes Shift+Enter send Esc+Return in the terminal, which metacodes reads as a newline. Nothing changed.", .{real});
            sayProfiles(arena, out, ctx.env.os, display, profiles);
            return .{ .outcome = .unchanged };
        },
        .conflict => |text| {
            say(out, "{s} already binds Shift+Enter in the terminal:", .{real});
            say(out, "{s}", .{text});
            say(out, "Left unchanged. Remove that binding, or give it a \"when\" that leaves the terminal out (\"editorTextFocus\"), then run this again.", .{});
            return .{ .outcome = .refused };
        },
        .absent => {},
    }
    say(out, "Adds to {s}{s}:", .{ real, if (src == null) " (a new file)" else "" });
    say(out, "  shift+enter -> workbench.action.terminal.sendSequence \"\\u001b\\r\" (when terminalFocus)", .{});
    const dir = try setupDir(arena, ctx.state_root);
    const stem = try std.fmt.allocPrint(arena, "{s}-keybindings", .{try fileStem(arena, product orelse "vscode")});
    const backup: ?[]const u8 = if (src != null) try files.freshName(arena, dir, stem, ".json", ctx.now_unix) else null;
    if (backup) |b| say(out, "Backup: {s}", .{b});
    if (preview) {
        say(out, "Dry run: nothing changed.", .{});
        sayProfiles(arena, out, ctx.env.os, display, profiles);
        return .{ .outcome = .unchanged };
    }
    const updated = try vscode.withBinding(arena, src);
    if (backup) |b| files.writeAtomic(b, src.?, true) catch |err| {
        say(out, "Could not write the backup ({s}): left unchanged.", .{@errorName(err)});
        return .{ .outcome = .failed };
    };
    // The record first: the file changes only once the record lists the change,
    // so --restore always knows what it has to undo.
    const before = record;
    var entries: std.ArrayList(Record.VscodeEntry) = .empty;
    for (record.vscode) |e| if (!std.mem.eql(u8, e.keybindings, path)) try entries.append(arena, e);
    try entries.append(arena, .{ .keybindings = path, .product = product, .backup = if (backup) |b| backupName(b) else null });
    record.vscode = entries.items;
    saveRecord(arena, ctx.state_root, record) catch |err| {
        say(out, "Could not save the install record ({s}): left unchanged.", .{@errorName(err)});
        return .{ .outcome = .failed };
    };
    files.writeAtomic(real, updated, false) catch |err| {
        saveRecord(arena, ctx.state_root, before) catch {};
        sayWriteFailed(out, path, real, err);
        return .{ .outcome = .failed };
    };
    const written = files.read(arena, real) catch null;
    if (written == null or (vscode.classify(arena, written) catch Status.absent) != .installed) {
        say(out, "{s} did not read back with the binding in it. The record keeps the change: {s} undoes it.", .{ real, ctx.restore_hint });
        return .{ .outcome = .failed };
    }

    const everywhere = inEveryProfile(arena, true, profiles);
    if (everywhere) {
        say(out, "Done. {s} reloads keybindings.json by itself: Shift+Enter inserts a newline in metacodes now.", .{display});
    } else {
        say(out, "Done for windows that use the Default profile: {s} reloads keybindings.json by itself.", .{display});
        sayProfiles(arena, out, ctx.env.os, display, profiles);
    }
    say(out, "{s}", .{effect_note});
    say(out, "Undo: {s}", .{ctx.restore_hint});
    return .{ .outcome = .changed };
}

const Status = vscode.Status;

/// A name safe as part of a file name.
fn fileStem(arena: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    const out = try arena.dupe(u8, name);
    for (out) |*c| {
        if (!std.ascii.isAlphanumeric(c.*) and c.* != '-' and c.* != '_' and c.* != '.') c.* = '-';
    }
    return out;
}

fn workPath(arena: std.mem.Allocator, dir: []const u8, what: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{s}{s}apple-terminal.{s}-{d}.plist", .{ dir, std.fs.path.sep_str, what, process.currentPid() });
}

fn installApple(arena: std.mem.Allocator, ctx: Context, preview: bool, out: *std.Io.Writer) !Report {
    say(out, "Terminal: Apple Terminal.", .{});
    if (builtin.os.tag != .macos) {
        say(out, "Its settings are on the Mac it runs on: run `metacodes terminal-setup` there.", .{});
        return .{ .outcome = .refused };
    }
    var record = try loadRecordOrSay(arena, ctx.state_root, out) orelse return .{ .outcome = .refused };
    const dir = try setupDir(arena, ctx.state_root);
    util_fs.mkdirParents(dir) catch {
        say(out, "Could not create {s} for the backup: left unchanged.", .{dir});
        return .{ .outcome = .failed };
    };
    const work = try workPath(arena, dir, "work");
    defer files.remove(work);
    const prefs = apple.Prefs.exportTo(arena, ctx.apple, work) catch {
        say(out, "Could not read Terminal's settings: left unchanged. {s}", .{apple.lastFailure()});
        return .{ .outcome = .failed };
    };
    const plan = try apple.plan(&prefs);
    const ready = switch (plan) {
        .ready => |r| r,
        .not_saved => {
            say(out, "Terminal has not saved any profiles yet. Quit Terminal (Cmd+Q), open it again, then run this again.", .{});
            return .{ .outcome = .refused };
        },
        .unaddressable => |name| {
            say(out, "The settings tools cannot address the profile \"{s}\" (a backslash in its name, or an @ at its start): left unchanged. Rename the profile in Terminal > Settings > Profiles, then run this again.", .{name});
            return .{ .outcome = .refused };
        },
        .missing_profile => |name| {
            say(out, "Terminal's settings name the profile \"{s}\", which is not among its saved profiles: left unchanged. Pick a default profile in Terminal > Settings > Profiles, then run this again.", .{name});
            return .{ .outcome = .refused };
        },
        .conflict => |c| {
            say(out, "Shift+Return in the profile \"{s}\" already sends {s}: left unchanged.", .{ c.profile, try printable(arena, c.value) });
            say(out, "Remove that key in Terminal > Settings > Profiles > {s} > Keyboard, then run this again.", .{c.profile});
            return .{ .outcome = .refused };
        },
    };
    const previous = record.apple_terminal;
    if (ready.steps.len == 0) {
        say(out, "Already set up: Shift+Return in the profile{s} {s} sends Esc+Return, which metacodes reads as a newline. Nothing changed.", .{ if (ready.already.len > 1) "s" else "", try quotedList(arena, ready.already) });
        if (previous) |p| if (p.terminal_pid != null and ctx.terminal_pid != null and p.terminal_pid.? == ctx.terminal_pid.?)
            say(out, "The Terminal running now was running when it was set up: quit it (Cmd+Q) now and open it again — before changing Terminal's settings or profiles — for Shift+Return to send the newline.", .{});
        return .{ .outcome = .unchanged };
    }

    say(out, "Changes Terminal's settings (the {s} domain), only Shift+Return in:", .{ctx.apple.domain});
    for (ready.steps) |step| {
        if (step.seed) {
            say(out, "  the profile \"{s}\": it has no key map of its own, so it gets a copy of Terminal's built-in one (a profile's own map replaces the built-in one) with Shift+Return -> Esc+Return added", .{step.profile});
        } else {
            say(out, "  the profile \"{s}\": Shift+Return -> Esc+Return added to its key map", .{step.profile});
        }
    }
    const backup = try files.freshName(arena, dir, "apple-terminal", ".plist", ctx.now_unix);
    say(out, "Backup (the whole of Terminal's settings): {s}", .{backup});
    if (preview) {
        say(out, "Dry run: nothing changed.", .{});
        return .{ .outcome = .unchanged };
    }
    const snapshot = try files.read(arena, work);
    files.writeAtomic(backup, snapshot, true) catch |err| {
        say(out, "Could not write the backup ({s}): left unchanged.", .{@errorName(err)});
        return .{ .outcome = .failed };
    };

    // The record first, as for VS Code.
    const before = record;
    var installed: std.ArrayList(apple.Installed) = .empty;
    var backups: std.ArrayList([]const u8) = .empty;
    if (previous) |p| {
        try installed.appendSlice(arena, p.profiles);
        try backups.appendSlice(arena, p.backups);
    }
    for (ready.steps) |step| {
        for (installed.items) |*seen| {
            if (std.mem.eql(u8, seen.profile, step.profile)) {
                seen.seeded = seen.seeded or step.seed;
                break;
            }
        } else try installed.append(arena, .{ .profile = step.profile, .seeded = step.seed });
    }
    try backups.append(arena, backupName(backup));
    record.apple_terminal = .{ .domain = ctx.apple.domain, .profiles = installed.items, .terminal_pid = ctx.terminal_pid, .backups = backups.items };
    saveRecord(arena, ctx.state_root, record) catch |err| {
        say(out, "Could not save the install record ({s}): left unchanged.", .{@errorName(err)});
        return .{ .outcome = .failed };
    };

    const names = try arena.alloc([]const u8, ready.steps.len);
    for (ready.steps, names) |step, *n| n.* = step.profile;
    const verify_path = try workPath(arena, dir, "verify");
    defer files.remove(verify_path);
    const applied = blk: {
        apple.apply(&prefs, ready.steps) catch break :blk false;
        break :blk apple.verify(arena, ctx.apple, verify_path, names) catch false;
    };
    if (!applied) {
        const why = try arena.dupe(u8, apple.lastFailure());
        const rolled_back = rollback(arena, ctx.apple, backup);
        if (rolled_back) saveRecord(arena, ctx.state_root, before) catch {};
        say(out, "Terminal's settings did not take the change; {s}.", .{if (rolled_back) "they are back as they were" else "restoring them failed too"});
        if (why.len > 0) say(out, "  {s}", .{why});
        say(out, "To put them back by hand: defaults import {s} {s}", .{ ctx.apple.domain, try shellArg(arena, .macos, backup) });
        return .{ .outcome = .failed };
    }

    say(out, "Done. Quit Terminal (Cmd+Q) now and open it again — before changing Terminal's settings or profiles, which can write its in-memory profiles back over this change. Terminal reads its profiles when it starts, so its windows keep sending a plain Return until then.", .{});
    say(out, "{s}", .{effect_note});
    say(out, "Undo: {s}. To put back all of Terminal's settings as they were: defaults import {s} {s} (with Terminal quit).", .{ ctx.restore_hint, ctx.apple.domain, try shellArg(arena, .macos, try backupPath(arena, ctx.state_root, backups.items[0])) });
    return .{ .outcome = .changed };
}

fn rollback(arena: std.mem.Allocator, store: apple.Store, backup: []const u8) bool {
    const prefs: apple.Prefs = .{ .arena = arena, .store = store, .path = backup };
    prefs.importBack() catch return false;
    return true;
}

fn quotedList(arena: std.mem.Allocator, names: []const []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (names, 0..) |n, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.print(arena, "\"{s}\"", .{n});
    }
    return out.items;
}

/// Whether a recorded VS Code entry is the one `target` names: the same file
/// for `--keybindings`; for a build, an entry recorded for it, or for its
/// default file.
fn entryMatches(arena: std.mem.Allocator, ctx: Context, entry: Record.VscodeEntry, target: ?Target) error{OutOfMemory}!bool {
    const t = target orelse return true;
    return switch (t) {
        .apple_terminal => false,
        .keybindings => |path| std.mem.eql(u8, path, entry.keybindings),
        .vscode => |p| blk: {
            if (entry.product) |folder| break :blk std.mem.eql(u8, folder, p.data_folder);
            const default_file = try vscode.keybindingsPath(arena, ctx.env, p) orelse break :blk false;
            break :blk std.mem.eql(u8, default_file, entry.keybindings);
        },
    };
}

fn restoreAll(arena: std.mem.Allocator, ctx: Context, target: ?Target, out: *std.Io.Writer) !Report {
    var record = try loadRecordOrSay(arena, ctx.state_root, out) orelse return .{ .outcome = .failed };
    const want_apple = if (target) |t| t == .apple_terminal else true;
    const has_apple = want_apple and record.apple_terminal != null;
    var matched: usize = 0;
    for (record.vscode) |entry| {
        if (try entryMatches(arena, ctx, entry, target)) matched += 1;
    }
    try stopAsking(arena, ctx, target, record, has_apple);
    if (!has_apple and matched == 0) {
        const where = if (ctx.state_root.len > 0) try recordPath(arena, ctx.state_root) else "(no state directory)";
        if (target) |t| {
            // A named terminal with nothing recorded is a mistake worth a non-zero exit.
            const what: []const u8 = switch (t) {
                .apple_terminal => "Apple Terminal",
                .vscode => |p| p.display,
                .keybindings => |path| path,
            };
            say(out, "Nothing to undo for {s}: no terminal setup of it is recorded in {s}.", .{ what, where });
            return .{ .outcome = .refused };
        }
        say(out, "Nothing to undo: no terminal setup is recorded in {s}.", .{where});
        return .{ .outcome = .unchanged };
    }
    var outcome: Outcome = .unchanged;

    if (has_apple) apple_blk: {
        const entry = record.apple_terminal.?;
        say(out, "Apple Terminal: undoing Shift+Return in {s}.", .{try quotedList(arena, try profileNames(arena, entry.profiles))});
        if (builtin.os.tag != .macos) {
            say(out, "  Its settings are on the Mac it runs on: run `metacodes terminal-setup --restore` there.", .{});
            outcome = .refused;
            break :apple_blk;
        }
        const store: apple.Store = .{ .domain = entry.domain, .app = ctx.apple.app };
        const dir = try setupDir(arena, ctx.state_root);
        const work = try workPath(arena, dir, "work");
        defer files.remove(work);
        const undone = blk: {
            const prefs = apple.Prefs.exportTo(arena, store, work) catch break :blk null;
            break :blk apple.restore(&prefs, entry.profiles) catch null;
        } orelse {
            say(out, "  Could not change Terminal's settings: left as they are. {s}", .{apple.lastFailure()});
            if (entry.backups.len > 0) {
                say(out, "  The settings from before setup: defaults import {s} {s}", .{ entry.domain, try shellArg(arena, .macos, try backupPath(arena, ctx.state_root, entry.backups[0])) });
            } else say(out, "  No backup of the settings from before setup is recorded.", .{});
            outcome = .failed;
            break :apple_blk;
        };
        var any = false;
        for (entry.profiles, undone) |p, u| {
            switch (u) {
                .removed_map => say(out, "  \"{s}\": the key map setup added is gone; the profile uses Terminal's built-in one again.", .{p.profile}),
                .removed_key => say(out, "  \"{s}\": Shift+Return removed from its key map.", .{p.profile}),
                .changed_since => say(out, "  \"{s}\": Shift+Return sends something else now: left alone.", .{p.profile}),
                .gone => say(out, "  \"{s}\": no Shift+Return mapping any more: nothing to undo.", .{p.profile}),
            }
            if (u == .removed_map or u == .removed_key) any = true;
        }
        record.apple_terminal = null;
        if (any) {
            outcome = .changed;
            say(out, "  Quit Terminal (Cmd+Q) now and open it again — before changing Terminal's settings or profiles — for this to take effect.", .{});
        }
        if (entry.backups.len > 0) say(out, "  Backups kept in {s}.", .{dir});
    }

    var kept: std.ArrayList(Record.VscodeEntry) = .empty;
    for (record.vscode) |entry| {
        if (!try entryMatches(arena, ctx, entry, target)) {
            try kept.append(arena, entry);
            continue;
        }
        const real = switch (try files.link(arena, entry.keybindings)) {
            .none => entry.keybindings,
            .to => |file| file,
            .dangling => {
                say(out, "{s}: a link to a file that does not exist; left as it is (the record keeps it).", .{entry.keybindings});
                try kept.append(arena, entry);
                outcome = .failed;
                continue;
            },
        };
        const src = files.read(arena, real) catch |err| {
            if (err == error.NotFound) {
                say(out, "{s}: gone; nothing to undo.", .{entry.keybindings});
            } else {
                say(out, "{s}: could not read it ({s}); left as it is (the record keeps it).", .{ real, @errorName(err) });
                try kept.append(arena, entry);
                outcome = .failed;
            }
            continue;
        };
        const updated = vscode.withoutBinding(arena, src) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidJsonc, error.NotAnArray => {
                say(out, "{s}: {s}, so the binding cannot be taken out; left as it is (the record keeps it). Fix the file, then run this again.", .{ real, if (err == error.NotAnArray) "its top level is not an array" else "it does not parse" });
                try kept.append(arena, entry);
                outcome = .failed;
                continue;
            },
        } orelse {
            say(out, "{s}: the binding setup added is not in it any more; nothing to undo.", .{entry.keybindings});
            continue;
        };
        files.writeAtomic(real, updated, false) catch |err| {
            sayWriteFailed(out, entry.keybindings, real, err);
            try kept.append(arena, entry);
            outcome = .failed;
            continue;
        };
        say(out, "{s}: the Shift+Enter binding setup added is removed.", .{real});
        if (entry.backup) |b| say(out, "  The file as it was before setup: {s}", .{try backupPath(arena, ctx.state_root, b)});
        if (outcome != .failed) outcome = .changed;
    }
    record.vscode = kept.items;
    if (ctx.state_root.len > 0) saveRecord(arena, ctx.state_root, record) catch |err| {
        say(out, "Could not update the install record ({s}).", .{@errorName(err)});
        outcome = .failed;
    };
    return .{ .outcome = outcome };
}

fn stopAsking(arena: std.mem.Allocator, ctx: Context, target: ?Target, record: Record, has_apple: bool) error{OutOfMemory}!void {
    const named = if (target) |t| try offer.targetKey(arena, ctx.env, t) else try offer.hostKey(arena, ctx.env);
    if (named) |host| offer.settle(arena, ctx.state_root, host, .never);
    if (has_apple) offer.settle(arena, ctx.state_root, offer.apple_terminal_key, .never);
    for (record.vscode) |entry| {
        const folder = entry.product orelse continue;
        if (try entryMatches(arena, ctx, entry, target)) offer.settle(arena, ctx.state_root, try offer.productKey(arena, folder), .never);
    }
}

fn profileNames(arena: std.mem.Allocator, profiles: []const apple.Installed) error{OutOfMemory}![]const []const u8 {
    const names = try arena.alloc([]const u8, profiles.len);
    for (profiles, names) |p, *n| n.* = p.profile;
    return names;
}

// ── The newline key ────────────────────────────────────────────────────────

pub const NewlineQuery = struct {
    env: Env,
    state_root: []const u8,
    apple: apple.Store = .{},
    terminal_pid: ?i32 = null,
    reader: apple.Reader = .{},

    pub fn here(arena: std.mem.Allocator, state_root: []const u8) error{OutOfMemory}!NewlineQuery {
        return .{ .env = try Env.fromProcess(arena), .state_root = state_root, .terminal_pid = apple.terminalPid(), .reader = .at_startup };
    }
};

pub fn newlineState(gpa: std.mem.Allocator, query: NewlineQuery) newline.State {
    if (query.env.no_probe or query.state_root.len == 0) return .{ .backslash = null };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    return switch (detect(query.env)) {
        .vscode => if (vscodeBound(arena, query.env)) .shift_enter else unboundState(query.env.os, .setup_available),
        .vscode_remote => .{ .backslash = .vscode_remote },
        .apple_terminal => appleNewlineState(arena, query),
        .tmux => .{ .ctrl_j = .tmux },
        .native, .other => .{ .ctrl_j = null },
    };
}

pub fn newlineStateHere(gpa: std.mem.Allocator, state_root: []const u8) newline.State {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const query = NewlineQuery.here(arena_state.allocator(), state_root) catch return .{ .backslash = null };
    return newlineState(gpa, query);
}

fn unboundState(os: Env.Os, reason: newline.Reason) newline.State {
    return switch (os) {
        .macos => .{ .ctrl_j = reason },
        .windows, .other => .{ .backslash = reason },
    };
}

fn vscodeBound(arena: std.mem.Allocator, env: Env) bool {
    const path = (vscode.keybindingsPath(arena, env, vscode.product(arena, env)) catch return false) orelse return false;
    const src = files.read(arena, path) catch return false;
    const installed = (vscode.classify(arena, src) catch return false) == .installed;
    const user_dir = std.fs.path.dirname(path) orelse return false;
    const profiles = vscode.ownShortcutProfiles(arena, user_dir) catch return false;
    return inEveryProfile(arena, installed, profiles);
}

fn appleNewlineState(arena: std.mem.Allocator, query: NewlineQuery) newline.State {
    const unknown: newline.State = .{ .ctrl_j = null };
    if (builtin.os.tag != .macos) return unknown;
    const reading = query.reader.begin();
    const record = loadRecord(arena, query.state_root) catch return unknown;
    if (record.apple_terminal) |entry| recorded: {
        const file = (prefsFile(arena, entry.domain, query.env.home) catch return unknown) orelse break :recorded;
        const names = profileNames(arena, entry.profiles) catch return unknown;
        if (!(apple.mappedWithin(arena, reading, file, names) catch return unknown)) break :recorded;
        const pid = query.terminal_pid orelse return unknown;
        if (entry.terminal_pid) |running_then| if (running_then == pid) return .{ .ctrl_j = .restart_terminal };
        return .shift_enter;
    }
    const file = (prefsFile(arena, query.apple.domain, query.env.home) catch return unknown) orelse return unknown;
    const mapped = apple.defaultProfilesMappedWithin(arena, reading, file) catch return unknown;
    return if (mapped) unknown else .{ .ctrl_j = .setup_available };
}

/// The preferences file behind a `defaults` domain: an absolute domain is a
/// file path without its `.plist`; a name lives in `~/Library/Preferences`.
fn prefsFile(arena: std.mem.Allocator, domain: []const u8, home: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    if (std.fs.path.isAbsolute(domain)) return try std.fmt.allocPrint(arena, "{s}.plist", .{domain});
    const h = home orelse return null;
    return try std.fs.path.join(arena, &.{ h, "Library", "Preferences", try std.fmt.allocPrint(arena, "{s}.plist", .{domain}) });
}

// ── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

fn expectState(want: newline.State, got: newline.State) !void {
    try testing.expectEqualStrings(want.text(), got.text());
}

test "the newline sequence is what KeyParser reads as Shift+Enter" {
    var parser: input.KeyParser = .{};
    var keys: std.ArrayList(input.Key) = .empty;
    defer keys.deinit(testing.allocator);
    // A terminal writes the binding's two bytes at once.
    for (newline_sequence, 0..) |b, i| {
        if (parser.feedQueued(b, i + 1 < newline_sequence.len)) |k| try keys.append(testing.allocator, k);
        while (parser.drain()) |k| try keys.append(testing.allocator, k);
    }
    try testing.expectEqual(@as(usize, 1), keys.items.len);
    try testing.expect(keys.items[0] == .shift_enter);
    try testing.expect(!parser.pendingEsc());
}

test "detect: the terminals with a setup, the native ones, and the rest" {
    try testing.expect(detect(.{ .terminal = .{ .term_program = "Apple_Terminal", .term = "xterm-256color" } }) == .apple_terminal);
    try testing.expect(detect(.{ .terminal = .{ .term_program = "vscode", .term = "xterm-256color" } }) == .vscode);
    try testing.expect(detect(.{ .terminal = .{ .term_program = "vscode" }, .remote_session = true }) == .vscode_remote);
    try testing.expectEqualStrings("iTerm2", detect(.{ .terminal = .{ .term_program = "iTerm.app" } }).native);
    try testing.expectEqualStrings("Warp", detect(.{ .terminal = .{ .term_program = "WarpTerminal" } }).native);
    try testing.expectEqualStrings("Ghostty", detect(.{ .terminal = .{ .term_program = "ghostty" } }).native);
    try testing.expectEqualStrings("WezTerm", detect(.{ .terminal = .{ .term_program = "WezTerm" } }).native);
    // TERM is the terminal's own: kitty started from Terminal.app is kitty.
    try testing.expectEqualStrings("kitty", detect(.{ .terminal = .{ .term_program = "Apple_Terminal", .term = "xterm-kitty" } }).native);
    try testing.expect(detect(.{ .terminal = .{ .term_program = "Apple_Terminal", .tmux = true } }) == .tmux);
    try testing.expectEqualStrings("Hyper", detect(.{ .terminal = .{ .term_program = "Hyper" } }).other.?);
    try testing.expect(detect(.{}).other == null);
}

test "detect: the native terminals are the ones input.zig turns the keyboard protocol on for" {
    for (native_term_programs) |entry| try testing.expect(input.classifyKittyKeyboard(entry[0], "xterm-256color", .none) == .enable);
    try testing.expect(input.classifyKittyKeyboard(null, "xterm-kitty", .none) == .enable);
    try testing.expect(input.classifyKittyKeyboard(null, "xterm-ghostty", .none) == .enable);
    // The two this command sets up are the ones it leaves off, without asking
    // the terminal.
    try testing.expect(input.classifyKittyKeyboard("Apple_Terminal", "xterm-256color", .none) == .disable);
    try testing.expect(input.classifyKittyKeyboard("vscode", "xterm-256color", .none) == .disable);
}

test "terminal environment agrees across setup, keyboard, color and reflow" {
    const term = @import("../../repl/tui/term.zig");
    const cases = [_]TerminalEnv{
        .{ .term = "screen-256color", .term_program = "Apple_Terminal" },
        .{ .sty = true, .term = "xterm-256color", .term_program = "vscode" },
        .{ .zellij = true, .term = "xterm-256color", .term_program = "Apple_Terminal" },
        .{ .zellij = true, .term = "xterm-256color", .term_program = "vscode" },
    };
    for (cases) |terminal| {
        try testing.expect(detect(.{ .terminal = terminal }).other == null);
        try testing.expectEqual(input.KeyboardPolicy.disable, input.keyboardPolicyFor(terminal));
        if (terminal.insideGnuScreen()) {
            try testing.expect(terminal.wrappedByGnuScreen());
            try testing.expect(!term.reflowFor(terminal, false));
            try testing.expect(!term.reflowNeedsProbeFor(terminal));
        }
    }
    const nested: TerminalEnv = .{ .sty = true, .tmux = true, .term = "tmux-256color", .term_program = "vscode" };
    try testing.expect(nested.wrappedByGnuScreen());
    try testing.expect(!nested.insideGnuScreen());
    try testing.expect(term.effectiveColorterm("truecolor", nested.sty, nested.tmux, nested.term) == null);
    try testing.expect(term.reflowFor(nested, true));
    try testing.expect(!term.reflowNeedsProbeFor(nested));
    try testing.expectEqual(input.KeyboardPolicy.enable, input.keyboardPolicyFor(nested));
    try testing.expect(detect(.{ .terminal = nested }) == .tmux);
    const iterm: TerminalEnv = .{ .lc_terminal = "iTerm2", .term = "xterm-256color" };
    try testing.expectEqual(input.KeyboardPolicy.enable, input.keyboardPolicyFor(iterm));
    try testing.expectEqualStrings("iTerm2", detect(.{ .terminal = iterm }).native);
}

test "SSH terminal signals reach the process consumers and screen never enables mouse reporting" {
    const term = @import("../../repl/tui/term.zig");
    const copy = @import("../../repl/tui/copy_select.zig");
    const names = [_][*:0]const u8{ "TMUX", "STY", "ZELLIJ", "TERM", "TERM_PROGRAM", "LC_TERMINAL", "XTERM_VERSION", input.no_keyboard_enhancement_env, copy.no_mouse_env };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var previous: [names.len]?[:0]u8 = undefined;
    for (names, &previous) |name, *saved| saved.* = if (std.c.getenv(name)) |raw| try arena.dupeZ(u8, std.mem.span(raw)) else null;
    defer for (names, previous) |name, saved| {
        if (saved) |value| paths.setEnv(name, value.ptr) else paths.unsetEnv(name);
    };
    for (names) |name| paths.unsetEnv(name);
    paths.setEnv("TERM", "screen-256color");
    paths.setEnv("TERM_PROGRAM", "vscode");
    const screen = try Env.fromProcess(arena);
    try testing.expect(screen.terminal.insideGnuScreen());
    try testing.expect(input.insideGnuScreen());
    try testing.expectEqual(input.KeyboardPolicy.disable, input.keyboardPolicy());
    try testing.expect(!term.reflowNeedsProbe());
    if (@import("platform").terminal.console_reflows == null) try testing.expect(!term.reflowFromEnv());
    try testing.expect(detect(screen).other == null);
    const was_mouse = input.mouseSelectionOn();
    defer input.recordMouseSelection(was_mouse);
    input.recordMouseSelection(false);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{\"mouse\": true}" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const state_root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    try testing.expect(copy.turnedOn(testing.allocator, state_root));
    copy.enable(testing.allocator, state_root, -1);
    try testing.expect(!input.mouseSelectionOn());
    paths.setEnv("TERM", "xterm-256color");
    paths.unsetEnv("TERM_PROGRAM");
    paths.setEnv("LC_TERMINAL", "iTerm2");
    try testing.expectEqual(input.KeyboardPolicy.enable, input.keyboardPolicy());
    try testing.expectEqualStrings("iTerm2", detect(try Env.fromProcess(arena)).native);
}

const Harness = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    out: std.Io.Writer.Allocating,

    fn init() !*Harness {
        const h = try testing.allocator.create(Harness);
        h.* = .{ .arena_state = std.heap.ArenaAllocator.init(testing.allocator), .tmp = testing.tmpDir(.{}), .root = undefined, .out = .init(testing.allocator) };
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        h.root = try h.arena_state.allocator().dupe(u8, buf[0..try h.tmp.dir.realPath(testing.io, &buf)]);
        return h;
    }

    fn deinit(h: *Harness) void {
        h.out.deinit();
        h.tmp.cleanup();
        h.arena_state.deinit();
        testing.allocator.destroy(h);
    }

    fn join(h: *Harness, parts: []const []const u8) ![]const u8 {
        var all: std.ArrayList([]const u8) = .empty;
        try all.append(h.arena_state.allocator(), h.root);
        try all.appendSlice(h.arena_state.allocator(), parts);
        return std.fs.path.join(h.arena_state.allocator(), all.items);
    }

    fn ctx(h: *Harness, env: Env) !Context {
        return .{ .env = env, .state_root = try h.join(&.{"state"}), .now_unix = 1_793_240_134 };
    }

    fn report(h: *Harness) []const u8 {
        return h.out.written();
    }

    fn state(_: *Harness, in: Context) newline.State {
        return newlineState(testing.allocator, .{ .env = in.env, .state_root = in.state_root, .apple = in.apple, .terminal_pid = in.terminal_pid });
    }

    fn reset(h: *Harness) void {
        h.out.clearRetainingCapacity();
    }
};

test "run vscode: a missing file is created, a second run changes nothing, restore removes the binding" {
    const h = try Harness.init();
    defer h.deinit();
    try h.tmp.dir.createDirPath(testing.io, "appdata/Code/User");
    const env: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .windows, .home = h.root, .appdata = try h.join(&.{"appdata"}) };
    const ctx = try h.ctx(env);
    const file = try h.join(&.{ "appdata", "Code", "User", "keybindings.json" });

    const first = run(testing.allocator, ctx, .{}, &h.out.writer);
    try testing.expectEqual(Outcome.changed, first.outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "(a new file)") != null);
    // No file before, so no backup.
    try testing.expect(std.mem.indexOf(u8, h.report(), "Backup:") == null);
    try expectState(.shift_enter, h.state(ctx));
    const written = try files.read(h.arena_state.allocator(), file);
    try testing.expectEqual(Status.installed, try vscode.classify(testing.allocator, written));

    h.reset();
    try testing.expectEqual(Outcome.unchanged, run(testing.allocator, ctx, .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "Already set up") != null);

    h.reset();
    const undo = run(testing.allocator, ctx, .{ .action = .restore }, &h.out.writer);
    try testing.expectEqual(Outcome.changed, undo.outcome);
    const after = try files.read(h.arena_state.allocator(), file);
    try testing.expectEqual(Status.absent, try vscode.classify(testing.allocator, after));
    try expectState(.{ .backslash = .setup_available }, h.state(ctx));
    // The record is gone with the last entry.
    try testing.expect((try loadRecord(h.arena_state.allocator(), ctx.state_root)).vscode.len == 0);
    h.reset();
    try testing.expectEqual(Outcome.unchanged, run(testing.allocator, ctx, .{ .action = .restore }, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "Nothing to undo") != null);
}

test "run vscode: comments and trailing commas survive, the backup is the file before, restore gives it back" {
    const h = try Harness.init();
    defer h.deinit();
    const original =
        \\// Place your key bindings in this file to override the defaults
        \\[
        \\    // copy line
        \\    { "key": "ctrl+shift+d", "command": "editor.action.copyLinesDownAction" },
        \\]
    ;
    try h.tmp.dir.createDirPath(testing.io, "cfg/Cursor/User");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "cfg/Cursor/User/keybindings.json", .data = original });
    const env: Env = .{ .terminal = .{ .term_program = "vscode" }, .cursor_trace_id = true, .os = .other, .home = h.root, .xdg_config_home = try h.join(&.{"cfg"}) };
    const ctx = try h.ctx(env);
    const file = try h.join(&.{ "cfg", "Cursor", "User", "keybindings.json" });

    // A dry run says where things go and touches nothing.
    try testing.expectEqual(Outcome.unchanged, run(testing.allocator, ctx, .{ .action = .preview }, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "Terminal: Cursor") != null);
    try testing.expect(std.mem.indexOf(u8, h.report(), "Dry run") != null);
    try testing.expectEqualStrings(original, try files.read(h.arena_state.allocator(), file));

    h.reset();
    const installed = run(testing.allocator, ctx, .{}, &h.out.writer);
    if (installed.outcome != .changed) std.debug.print("report:\n{s}\n", .{h.report()});
    try testing.expectEqual(Outcome.changed, installed.outcome);
    const backup = try h.join(&.{ "state", "terminal-setup", "Cursor-keybindings-20261029-021534.json" });
    try testing.expect(std.mem.indexOf(u8, h.report(), backup) != null);
    try testing.expectEqualStrings(original, try files.read(h.arena_state.allocator(), backup));
    const changed = try files.read(h.arena_state.allocator(), file);
    try testing.expect(std.mem.indexOf(u8, changed, "// copy line") != null);

    h.reset();
    try testing.expectEqual(Outcome.changed, run(testing.allocator, ctx, .{ .action = .restore }, &h.out.writer).outcome);
    try testing.expectEqualStrings(original, try files.read(h.arena_state.allocator(), file));
}

test "run vscode: a conflicting binding and a broken file are left alone, without a backup" {
    const h = try Harness.init();
    defer h.deinit();
    const conflicting =
        \\[{ "key": "shift+enter", "command": "workbench.action.terminal.sendSequence", "args": { "text": "\n" }, "when": "terminalFocus" }]
    ;
    try h.tmp.dir.createDirPath(testing.io, "home/Library/Application Support/Code/User");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "home/Library/Application Support/Code/User/keybindings.json", .data = conflicting });
    const env: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .macos, .home = try h.join(&.{"home"}) };
    const ctx = try h.ctx(env);
    const file = try h.join(&.{ "home", "Library", "Application Support", "Code", "User", "keybindings.json" });

    try testing.expectEqual(Outcome.refused, run(testing.allocator, ctx, .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "already binds Shift+Enter") != null);
    try testing.expect(std.mem.indexOf(u8, h.report(), "\"text\": \"\\n\"") != null);
    try testing.expectEqualStrings(conflicting, try files.read(h.arena_state.allocator(), file));
    var kept = try h.tmp.dir.openDir(testing.io, "state/terminal-setup", .{ .iterate = true });
    defer kept.close(testing.io);
    var kept_files = kept.iterate();
    while (try kept_files.next(testing.io)) |entry| try testing.expectEqualStrings("offer.json", entry.name);
    try expectState(.{ .ctrl_j = .setup_available }, h.state(ctx));

    h.reset();
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "home/Library/Application Support/Code/User/keybindings.json", .data = "[{" });
    try testing.expectEqual(Outcome.refused, run(testing.allocator, ctx, .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "does not parse") != null);

    // A settings folder that is not there is not created.
    h.reset();
    const nowhere: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .macos, .home = try h.join(&.{"nobody"}) };
    try testing.expectEqual(Outcome.refused, run(testing.allocator, try h.ctx(nowhere), .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "--keybindings") != null);
}

test "run vscode: a keybindings.json that is a link: the file it links to changes, the link stays" {
    const h = try Harness.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    const original = "[\n]\n";
    try h.tmp.dir.createDirPath(testing.io, "dotfiles");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "dotfiles/keybindings.json", .data = original });
    try h.tmp.dir.createDirPath(testing.io, "cfg/Code/User");
    const target = try h.join(&.{ "dotfiles", "keybindings.json" });
    try @import("platform").test_support.symlinkOrSkip(h.tmp.dir, testing.io, target, "cfg/Code/User/keybindings.json", .{});
    const env: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .other, .home = h.root, .xdg_config_home = try h.join(&.{"cfg"}) };
    const ctx = try h.ctx(env);
    const link_path = try h.join(&.{ "cfg", "Code", "User", "keybindings.json" });

    try testing.expectEqual(Outcome.changed, run(testing.allocator, ctx, .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "is a link to") != null);
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    @memcpy(buf[0..link_path.len], link_path);
    buf[link_path.len] = 0;
    try testing.expect(@import("platform").fs.isSymlink(buf[0..link_path.len :0]));
    try testing.expectEqual(Status.installed, try vscode.classify(arena, try files.read(arena, target)));

    h.reset();
    try testing.expectEqual(Outcome.changed, run(testing.allocator, ctx, .{ .action = .restore }, &h.out.writer).outcome);
    try testing.expect(@import("platform").fs.isSymlink(buf[0..link_path.len :0]));
    try testing.expectEqualStrings(original, try files.read(arena, target));

    // A link to nothing is refused, and nothing is created behind it.
    h.reset();
    try h.tmp.dir.createDirPath(testing.io, "cfg2/Code/User");
    try @import("platform").test_support.symlinkOrSkip(h.tmp.dir, testing.io, try h.join(&.{ "dotfiles", "gone.json" }), "cfg2/Code/User/keybindings.json", .{});
    const dangling: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .other, .home = h.root, .xdg_config_home = try h.join(&.{"cfg2"}) };
    try testing.expectEqual(Outcome.refused, run(testing.allocator, try h.ctx(dangling), .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "does not exist") != null);
    try testing.expect(!files.exists(try h.join(&.{ "dotfiles", "gone.json" })));
}

/// A non-empty directory at `sub_path`: no file can be created there and it
/// cannot be unlinked. At `<file>.metacodes-tmp` it makes `files.writeAtomic`
/// of `<file>` fail where it creates its temporary file, as a directory that
/// takes no new files (the Nix store) does.
fn occupy(h: *Harness, sub_path: []const u8) !void {
    try h.tmp.dir.createDirPath(testing.io, sub_path);
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(h.arena_state.allocator(), "{s}/keep", .{sub_path}), .data = "x" });
}

test "run vscode: a keybindings.json that cannot be written is left alone, and the record put back" {
    const h = try Harness.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    try h.tmp.dir.createDirPath(testing.io, "cfg/Code/User");
    try h.tmp.dir.createDirPath(testing.io, "cfg/Cursor/User");
    const code_env: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .other, .home = h.root, .xdg_config_home = try h.join(&.{"cfg"}) };
    var cursor_env = code_env;
    cursor_env.cursor_trace_id = true;
    // The record lists Cursor's file already.
    try testing.expectEqual(Outcome.changed, run(testing.allocator, try h.ctx(cursor_env), .{}, &h.out.writer).outcome);
    const record_file = try h.join(&.{ "state", "terminal-setup", "installed.json" });
    const record_before = try files.read(arena, record_file);
    const original = "// mine\n[\n]\n";
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "cfg/Code/User/keybindings.json", .data = original });
    try occupy(h, "cfg/Code/User/keybindings.json.metacodes-tmp");

    h.reset();
    try testing.expectEqual(Outcome.failed, run(testing.allocator, try h.ctx(code_env), .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "Could not write") != null);
    // A plain file: no word about a tool that manages it.
    try testing.expect(std.mem.indexOf(u8, h.report(), "home-manager") == null);
    try testing.expectEqualStrings(original, try files.read(arena, try h.join(&.{ "cfg", "Code", "User", "keybindings.json" })));
    // Cursor's entry and nothing for Code, byte for byte as before.
    try testing.expectEqualStrings(record_before, try files.read(arena, record_file));
    try expectState(.{ .backslash = .setup_available }, h.state(try h.ctx(code_env)));
}

test "run vscode: a link to a file that cannot be written says to add the binding where it is managed" {
    const h = try Harness.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    try h.tmp.dir.createDirPath(testing.io, "store");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "store/keybindings.json", .data = "[\n]\n" });
    try h.tmp.dir.createDirPath(testing.io, "cfg/Code/User");
    const target = try h.join(&.{ "store", "keybindings.json" });
    try @import("platform").test_support.symlinkOrSkip(h.tmp.dir, testing.io, target, "cfg/Code/User/keybindings.json", .{});
    try occupy(h, "store/keybindings.json.metacodes-tmp");
    const env: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .other, .home = h.root, .xdg_config_home = try h.join(&.{"cfg"}) };
    const link_path = try h.join(&.{ "cfg", "Code", "User", "keybindings.json" });

    try testing.expectEqual(Outcome.failed, run(testing.allocator, try h.ctx(env), .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "home-manager") != null);
    try testing.expect(std.mem.indexOf(u8, h.report(), target) != null);
    try testing.expect(std.mem.indexOf(u8, h.report(), link_path) != null);
    try testing.expectEqualStrings("[\n]\n", try files.read(arena, target));
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    @memcpy(buf[0..link_path.len], link_path);
    buf[link_path.len] = 0;
    try testing.expect(@import("platform").fs.isSymlink(buf[0..link_path.len :0]));
    // There was no record before, and there is none now.
    try testing.expect(!files.exists(try h.join(&.{ "state", "terminal-setup", "installed.json" })));
}

test "shellArg: double quotes for Windows, single quotes with ' escaped for POSIX" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("'/home/a/k.json'", try shellArg(arena, .other, "/home/a/k.json"));
    try testing.expectEqualStrings("'/Users/o'\\''brien/k.json'", try shellArg(arena, .macos, "/Users/o'brien/k.json"));
    try testing.expectEqualStrings("\"C:\\Users\\O'Brien\\k.json\"", try shellArg(arena, .windows, "C:\\Users\\O'Brien\\k.json"));
}

test "run vscode: the command for a profile quotes its file for the shell it is typed in" {
    const h = try Harness.init();
    defer h.deinit();
    const storage =
        \\{"userDataProfiles":[{"location":"1d77a59e","name":"tsprobe"}]}
    ;
    // POSIX: a ' in the path.
    try h.tmp.dir.createDirPath(testing.io, "it's/Code/User/globalStorage");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "it's/Code/User/globalStorage/storage.json", .data = storage });
    const posix: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .other, .home = h.root, .xdg_config_home = try h.join(&.{"it's"}) };
    try testing.expectEqual(Outcome.unchanged, run(testing.allocator, try h.ctx(posix), .{ .action = .preview }, &h.out.writer).outcome);
    const posix_file = try h.join(&.{ "it's", "Code", "User", "profiles", "1d77a59e", "keybindings.json" });
    const posix_cmd = try std.fmt.allocPrint(h.arena_state.allocator(), "--keybindings {s}\n", .{try shellArg(h.arena_state.allocator(), .other, posix_file)});
    try testing.expect(std.mem.indexOf(u8, posix_cmd, "'\\''") != null);
    try testing.expect(std.mem.indexOf(u8, h.report(), posix_cmd) != null);

    // Windows: cmd.exe keeps single quotes, so double ones.
    h.reset();
    try h.tmp.dir.createDirPath(testing.io, "app data/Code/User/globalStorage");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "app data/Code/User/globalStorage/storage.json", .data = storage });
    const windows: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .windows, .home = h.root, .appdata = try h.join(&.{"app data"}) };
    try testing.expectEqual(Outcome.unchanged, run(testing.allocator, try h.ctx(windows), .{ .action = .preview }, &h.out.writer).outcome);
    const windows_file = try h.join(&.{ "app data", "Code", "User", "profiles", "1d77a59e", "keybindings.json" });
    const windows_cmd = try std.fmt.allocPrint(h.arena_state.allocator(), "--keybindings \"{s}\"\n", .{windows_file});
    try testing.expect(std.mem.indexOf(u8, h.report(), windows_cmd) != null);
}

test "run vscode: --restore --terminal undoes only that build; a named file with nothing recorded fails" {
    const h = try Harness.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    try h.tmp.dir.createDirPath(testing.io, "cfg/Code/User");
    try h.tmp.dir.createDirPath(testing.io, "cfg/Cursor/User");
    const code_env: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .other, .home = h.root, .xdg_config_home = try h.join(&.{"cfg"}) };
    var cursor_env = code_env;
    cursor_env.cursor_trace_id = true;
    try testing.expectEqual(Outcome.changed, run(testing.allocator, try h.ctx(code_env), .{}, &h.out.writer).outcome);
    try testing.expectEqual(Outcome.changed, run(testing.allocator, try h.ctx(cursor_env), .{}, &h.out.writer).outcome);
    const code_file = try h.join(&.{ "cfg", "Code", "User", "keybindings.json" });
    const cursor_file = try h.join(&.{ "cfg", "Cursor", "User", "keybindings.json" });

    h.reset();
    const undo = run(testing.allocator, try h.ctx(code_env), .{ .action = .restore, .target = .{ .vscode = vscode.cursor } }, &h.out.writer);
    try testing.expectEqual(Outcome.changed, undo.outcome);
    try testing.expectEqual(Status.absent, try vscode.classify(arena, try files.read(arena, cursor_file)));
    try testing.expectEqual(Status.installed, try vscode.classify(arena, try files.read(arena, code_file)));
    const left = try loadRecord(arena, (try h.ctx(code_env)).state_root);
    try testing.expectEqual(@as(usize, 1), left.vscode.len);
    try testing.expectEqualStrings("Code", left.vscode[0].product.?);

    // Undoing Cursor again, or a file never set up: said, and not a success.
    h.reset();
    try testing.expectEqual(Outcome.refused, run(testing.allocator, try h.ctx(code_env), .{ .action = .restore, .target = .{ .vscode = vscode.cursor } }, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "Nothing to undo for Cursor") != null);
    h.reset();
    const other = try h.join(&.{ "elsewhere", "keybindings.json" });
    try testing.expectEqual(Outcome.refused, run(testing.allocator, try h.ctx(code_env), .{ .action = .restore, .target = .{ .keybindings = other } }, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), other) != null);
    try testing.expectEqual(Status.installed, try vscode.classify(arena, try files.read(arena, code_file)));
}

test "run vscode: restore keeps the record when the file does not parse, and finishes once it does" {
    const h = try Harness.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    try h.tmp.dir.createDirPath(testing.io, "cfg/Code/User");
    const env: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .other, .home = h.root, .xdg_config_home = try h.join(&.{"cfg"}) };
    const ctx = try h.ctx(env);
    try testing.expectEqual(Outcome.changed, run(testing.allocator, ctx, .{}, &h.out.writer).outcome);
    const file = try h.join(&.{ "cfg", "Code", "User", "keybindings.json" });
    const good = try files.read(arena, file);
    // The user leaves a stray comma before the end.
    const broken = try std.mem.concat(arena, u8, &.{ good[0..std.mem.lastIndexOfScalar(u8, good, ']').?], ",,]\n" });
    try files.writeAtomic(file, broken, false);

    h.reset();
    try testing.expectEqual(Outcome.failed, run(testing.allocator, ctx, .{ .action = .restore }, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "does not parse") != null);
    try testing.expectEqualStrings(broken, try files.read(arena, file));
    try testing.expectEqual(@as(usize, 1), (try loadRecord(arena, ctx.state_root)).vscode.len);

    try files.writeAtomic(file, good, false);
    h.reset();
    try testing.expectEqual(Outcome.changed, run(testing.allocator, ctx, .{ .action = .restore }, &h.out.writer).outcome);
    try testing.expectEqual(Status.absent, try vscode.classify(arena, try files.read(arena, file)));
    try testing.expectEqual(@as(usize, 0), (try loadRecord(arena, ctx.state_root)).vscode.len);
}

test "run: a record that cannot be read stops install and restore before anything changes" {
    const h = try Harness.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    try h.tmp.dir.createDirPath(testing.io, "cfg/Code/User");
    try h.tmp.dir.createDirPath(testing.io, "state/terminal-setup");
    const garbage = "{\"vscode\": [ {\"keybindings\": \"/other/file\"";
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/terminal-setup/installed.json", .data = garbage });
    const env: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .other, .home = h.root, .xdg_config_home = try h.join(&.{"cfg"}) };
    const ctx = try h.ctx(env);

    try testing.expectEqual(Outcome.refused, run(testing.allocator, ctx, .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "cannot be read") != null);
    try testing.expect(!files.exists(try h.join(&.{ "cfg", "Code", "User", "keybindings.json" })));
    h.reset();
    try testing.expectEqual(Outcome.failed, run(testing.allocator, ctx, .{ .action = .restore }, &h.out.writer).outcome);
    // The record is left exactly as it was.
    try testing.expectEqualStrings(garbage, try files.read(arena, try h.join(&.{ "state", "terminal-setup", "installed.json" })));
}

test "run vscode: profiles with their own shortcuts are named, and the footer waits for all of them" {
    const h = try Harness.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    try h.tmp.dir.createDirPath(testing.io, "cfg/Code/User/globalStorage");
    try h.tmp.dir.createDirPath(testing.io, "cfg/Code/User/profiles/1d77a59e");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "cfg/Code/User/globalStorage/storage.json", .data =
        \\{"userDataProfiles":[{"location":"1d77a59e","name":"tsprobe"},{"location":"5c2e","name":"shared","useDefaultFlags":{"keybindings":true}}]}
    });
    const env: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .other, .home = h.root, .xdg_config_home = try h.join(&.{"cfg"}) };
    const ctx = try h.ctx(env);
    const profile_file = try h.join(&.{ "cfg", "Code", "User", "profiles", "1d77a59e", "keybindings.json" });

    const first = run(testing.allocator, ctx, .{}, &h.out.writer);
    try testing.expectEqual(Outcome.changed, first.outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "Done for windows that use the Default profile") != null);
    try testing.expect(std.mem.indexOf(u8, h.report(), profile_file) != null);
    // The profile that shares the Default's shortcuts is not listed.
    try testing.expect(std.mem.indexOf(u8, h.report(), "\"shared\"") == null);
    try expectState(.{ .backslash = .setup_available }, h.state(ctx));

    // Setting up the profile's own file as told; now every window has it.
    h.reset();
    try testing.expectEqual(Outcome.changed, run(testing.allocator, ctx, .{ .target = .{ .keybindings = profile_file } }, &h.out.writer).outcome);
    try expectState(.shift_enter, h.state(ctx));
    h.reset();
    try testing.expectEqual(Outcome.unchanged, run(testing.allocator, ctx, .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "set up already") != null);
    try testing.expectEqual(@as(usize, 2), (try loadRecord(arena, ctx.state_root)).vscode.len);
}

test "run: native terminals, tmux and unknown ones change nothing" {
    const h = try Harness.init();
    defer h.deinit();
    try testing.expectEqual(Outcome.unchanged, run(testing.allocator, try h.ctx(.{ .terminal = .{ .term_program = "iTerm.app" } }), .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "iTerm2") != null);
    try testing.expect(std.mem.indexOf(u8, h.report(), "Nothing to set up") != null);
    h.reset();
    try testing.expectEqual(Outcome.refused, run(testing.allocator, try h.ctx(.{ .terminal = .{ .tmux = true } }), .{}, &h.out.writer).outcome);
    h.reset();
    try testing.expectEqual(Outcome.unchanged, run(testing.allocator, try h.ctx(.{ .terminal = .{ .term_program = "Hyper" } }), .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "\\e\\r") != null);
    // A terminal the startup probe found speaking the keyboard protocol needs nothing.
    h.reset();
    var probed = try h.ctx(.{ .terminal = .{ .term_program = "SomeNewTerminal" } });
    probed.keyboard_protocol = true;
    try testing.expectEqual(Outcome.unchanged, run(testing.allocator, probed, .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "already inserts a newline") != null);
    h.reset();
    try testing.expectEqual(Outcome.refused, run(testing.allocator, try h.ctx(.{ .terminal = .{ .term_program = "vscode" }, .remote_session = true }), .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "workbench.action.terminal.sendSequence") != null);
    try testing.expect(!files.exists(try h.join(&.{"state"})));
}

test "run: with METACODES_NO_KEYBOARD_ENHANCEMENT set the report names it and no terminal is said to insert a newline" {
    const h = try Harness.init();
    defer h.deinit();
    for ([_][]const u8{ "iTerm.app", "ghostty", "WezTerm", "WarpTerminal", "Hyper" }) |term_program| {
        h.reset();
        try testing.expectEqual(Outcome.unchanged, run(testing.allocator, try h.ctx(.{ .terminal = .{ .term_program = term_program }, .no_keyboard_enhancement = true }), .{}, &h.out.writer).outcome);
        try testing.expect(std.mem.startsWith(u8, h.report(), input.no_keyboard_enhancement_env ++ " is set"));
        try testing.expect(std.mem.indexOf(u8, h.report(), "already inserts a newline") == null);
    }
    try testing.expect(std.mem.indexOf(u8, h.report(), "\\e\\r") != null);
    h.reset();
    _ = run(testing.allocator, try h.ctx(.{ .terminal = .{ .term = "xterm-kitty" }, .no_keyboard_enhancement = true }), .{}, &h.out.writer);
    try testing.expect(std.mem.indexOf(u8, h.report(), "Terminal: kitty. With the protocol off, Shift+Enter arrives as a plain Return and submits") != null);
    h.reset();
    _ = run(testing.allocator, try h.ctx(.{ .terminal = .{ .term = "xterm-kitty" } }), .{}, &h.out.writer);
    try testing.expect(std.mem.indexOf(u8, h.report(), input.no_keyboard_enhancement_env) == null);
    try testing.expect(std.mem.indexOf(u8, h.report(), "already inserts a newline") != null);
}

test "Env.fromProcess reads METACODES_NO_KEYBOARD_ENHANCEMENT the way the REPL does" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const previous = if (std.c.getenv(input.no_keyboard_enhancement_env)) |raw| try arena_state.allocator().dupeZ(u8, std.mem.span(raw)) else null;
    defer if (previous) |value| paths.setEnv(input.no_keyboard_enhancement_env, value.ptr) else paths.unsetEnv(input.no_keyboard_enhancement_env);
    const values: []const ?[*:0]const u8 = if (builtin.os.tag == .windows) &.{ null, "1", "0" } else &.{ null, "1", "0", "" };
    for (values) |value| {
        if (value) |v| paths.setEnv(input.no_keyboard_enhancement_env, v) else paths.unsetEnv(input.no_keyboard_enhancement_env);
        const env = try Env.fromProcess(arena_state.allocator());
        try testing.expectEqual(value != null, env.no_keyboard_enhancement);
        try testing.expectEqual(input.keyboardEnhancementOptedOut(), env.no_keyboard_enhancement);
    }
}

test "prefsFile: a named domain lives in the home's preferences, a path domain is its own file" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("/nonexistent/terminal.plist", (try prefsFile(arena, "/nonexistent/terminal", null)).?);
    const want = try std.fs.path.join(arena, &.{ "/Users/a", "Library", "Preferences", "com.apple.Terminal.plist" });
    try testing.expectEqualStrings(want, (try prefsFile(arena, "com.apple.Terminal", "/Users/a")).?);
    try testing.expect((try prefsFile(arena, "com.apple.Terminal", null)) == null);
}

test "record: round trip, and an empty record removes the file" {
    const h = try Harness.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    const root = try h.join(&.{"state"});
    const rec: Record = .{
        .apple_terminal = .{ .domain = "com.apple.Terminal", .profiles = &.{.{ .profile = "Clear Dark", .seeded = true }}, .terminal_pid = 4064, .backups = &.{"/b/apple-terminal-1.plist"} },
        .vscode = &.{.{ .keybindings = "/k.json", .backup = null }},
    };
    try saveRecord(arena, root, rec);
    const back = try loadRecord(arena, root);
    try testing.expectEqualStrings("Clear Dark", back.apple_terminal.?.profiles[0].profile);
    try testing.expect(back.apple_terminal.?.profiles[0].seeded);
    try testing.expectEqual(@as(?i32, 4064), back.apple_terminal.?.terminal_pid);
    try testing.expectEqualStrings("/k.json", back.vscode[0].keybindings);
    try testing.expectEqualStrings("apple-terminal-1.plist", back.apple_terminal.?.backups[0]);
    try saveRecord(arena, root, .{});
    try testing.expect(!files.exists(try recordPath(arena, root)));
    // A record that cannot be read is an error, never an empty record a save would overwrite.
    try h.tmp.dir.createDirPath(testing.io, "state/terminal-setup");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/terminal-setup/installed.json", .data = "{nope" });
    try testing.expectError(error.RecordUnreadable, loadRecord(arena, root));
}

test "printable spells out control characters" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("\\e[13;2u", try printable(arena_state.allocator(), "\x1b[13;2u"));
    try testing.expectEqualStrings("\\e\\r\\x01", try printable(arena_state.allocator(), "\x1b\r\x01"));
}

/// A path domain under the temporary directory, never the runner's own, holding
/// `profiles` (JSON) and, as Terminal's colours and fonts are, a data value.
fn seedTerminalDomain(h: *Harness, profiles: []const u8) !apple.Store {
    const arena = h.arena_state.allocator();
    try h.tmp.dir.createDirPath(testing.io, "domain");
    const store: apple.Store = .{ .domain = try h.join(&.{ "domain", "terminal" }) };
    const seed_json = try h.join(&.{"seed.json"});
    const seed_plist = try h.join(&.{"seed.plist"});
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "seed.json", .data = profiles });
    const plist_ok = (try process.capture(&.{ "/usr/bin/plutil", "-convert", "binary1", "-o", (try arena.dupeZ(u8, seed_plist)).ptr, (try arena.dupeZ(u8, seed_json)).ptr, null }, arena, .{})).exit_code == 0;
    try testing.expect(plist_ok);
    // JSON cannot hold data, so it goes in afterwards.
    const data_ok = (try process.capture(&.{ "/usr/bin/plutil", "-insert", "NSWindow Data", "-data", "AAEC", (try arena.dupeZ(u8, seed_plist)).ptr, null }, arena, .{})).exit_code == 0;
    try testing.expect(data_ok);
    const import_ok = (try process.capture(&.{ "/usr/bin/defaults", "import", (try arena.dupeZ(u8, store.domain)).ptr, (try arena.dupeZ(u8, seed_plist)).ptr, null }, arena, .{ .inherit_env = true })).exit_code == 0;
    try testing.expect(import_ok);
    return store;
}

/// Everything in `domain`, as `defaults export` writes it.
fn exportDomain(h: *Harness, domain: []const u8) ![]const u8 {
    const arena = h.arena_state.allocator();
    const r = try process.capture(&.{ "/usr/bin/defaults", "export", (try arena.dupeZ(u8, domain)).ptr, "-", null }, arena, .{ .inherit_env = true });
    try testing.expectEqual(@as(i32, 0), r.exit_code);
    return r.stdout;
}

test "run apple terminal (macOS): set up, a dry run, a second run, the record, restore" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const h = try Harness.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    const store = try seedTerminalDomain(h,
        \\{"Default Window Settings":"Basic","Startup Window Settings":"Basic","Window Settings":{"Basic":{"name":"Basic"}}}
    );

    var ctx = try h.ctx(.{ .terminal = .{ .term_program = "Apple_Terminal" }, .home = h.root });
    ctx.apple = store;
    ctx.terminal_pid = 4242;
    var reopened = ctx;
    reopened.terminal_pid = 4343;
    var elsewhere = ctx;
    elsewhere.terminal_pid = null;

    try testing.expectEqual(Outcome.unchanged, run(testing.allocator, ctx, .{ .action = .preview }, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "copy of Terminal's built-in one") != null);
    try testing.expect((try loadRecord(arena, ctx.state_root)).apple_terminal == null);
    try expectState(.{ .ctrl_j = .setup_available }, h.state(ctx));
    try expectState(.{ .ctrl_j = .setup_available }, h.state(elsewhere));

    h.reset();
    const r = run(testing.allocator, ctx, .{}, &h.out.writer);
    try testing.expectEqual(Outcome.changed, r.outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "Quit Terminal (Cmd+Q) now and open it again — before changing Terminal's settings or profiles, which can write its in-memory profiles back over this change.") != null);
    const backup = try h.join(&.{ "state", "terminal-setup", "apple-terminal-20261029-021534.plist" });
    try testing.expect(files.exists(backup));
    const rec = (try loadRecord(arena, ctx.state_root)).apple_terminal.?;
    try testing.expectEqualStrings("Basic", rec.profiles[0].profile);
    try testing.expect(rec.profiles[0].seeded);
    try testing.expectEqual(@as(?i32, 4242), rec.terminal_pid);
    // No work files left behind.
    try testing.expect(!files.exists(try workPath(arena, try setupDir(arena, ctx.state_root), "work")));

    try testing.expectEqualStrings("apple-terminal-20261029-021534.plist", rec.backups[0]);
    try testing.expect(std.mem.indexOf(u8, h.report(), try std.fmt.allocPrint(arena, "defaults import {s} '{s}'", .{ store.domain, backup })) != null);

    // The same Terminal still sends Return; a reopened one maps it; outside
    // Terminal's process tree there is no telling.
    try expectState(.{ .ctrl_j = .restart_terminal }, h.state(ctx));
    try expectState(.shift_enter, h.state(reopened));
    try expectState(.{ .ctrl_j = null }, h.state(elsewhere));
    var no_probe = reopened;
    no_probe.env.no_probe = true;
    try expectState(.{ .backslash = null }, h.state(no_probe));
    var stateless = reopened;
    stateless.state_root = "";
    try expectState(.{ .backslash = null }, h.state(stateless));

    const record_file = try recordPath(arena, ctx.state_root);
    const record_bytes = try files.read(arena, record_file);
    files.remove(record_file);
    try expectState(.{ .ctrl_j = null }, h.state(reopened));
    try files.writeAtomic(record_file, record_bytes, false);
    try expectState(.shift_enter, h.state(reopened));

    h.reset();
    try testing.expectEqual(Outcome.unchanged, run(testing.allocator, ctx, .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "Already set up") != null);
    try testing.expect(std.mem.indexOf(u8, h.report(), "was running when it was set up") != null);
    try testing.expect(std.mem.indexOf(u8, h.report(), "before changing Terminal's settings or profiles") != null);

    h.reset();
    try testing.expectEqual(Outcome.changed, run(testing.allocator, ctx, .{ .action = .restore }, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "built-in one again") != null);
    try testing.expect(std.mem.indexOf(u8, h.report(), "Quit Terminal (Cmd+Q) now and open it again — before changing Terminal's settings or profiles — for this to take effect.") != null);
    try testing.expect((try loadRecord(arena, ctx.state_root)).apple_terminal == null);
    try expectState(.{ .ctrl_j = .setup_available }, h.state(reopened));
    try testing.expect(files.exists(backup));
}

test "run apple terminal (macOS): a change that does not take is rolled back, and the record with it" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const h = try Harness.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    // The record lists a VS Code file already; that entry has to come through.
    try h.tmp.dir.createDirPath(testing.io, "cfg/Code/User");
    const code_env: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .other, .home = h.root, .xdg_config_home = try h.join(&.{"cfg"}) };
    try testing.expectEqual(Outcome.changed, run(testing.allocator, try h.ctx(code_env), .{}, &h.out.writer).outcome);
    const record_file = try h.join(&.{ "state", "terminal-setup", "installed.json" });
    const record_before = try files.read(arena, record_file);
    const store = try seedTerminalDomain(h,
        \\{"Default Window Settings":"Basic","Startup Window Settings":"Basic","Window Settings":{"Basic":{"name":"Basic"}}}
    );
    const prefs_before = try exportDomain(h, store.domain);
    var ctx = try h.ctx(.{ .terminal = .{ .term_program = "Apple_Terminal" }, .home = h.root });
    ctx.terminal_pid = 4242;

    // The edit fails before anything is imported: this Terminal.app has no
    // built-in key map to copy into the profile.
    ctx.apple = .{ .domain = store.domain, .app = try h.join(&.{"NoSuch.app"}) };
    h.reset();
    try testing.expectEqual(Outcome.failed, run(testing.allocator, ctx, .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "they are back as they were") != null);
    try testing.expect(std.mem.indexOf(u8, h.report(), "plutil -convert json") != null);
    try testing.expectEqualStrings(record_before, try files.read(arena, record_file));
    try testing.expectEqualStrings(prefs_before, try exportDomain(h, store.domain));

    // The change is imported, and reading it back fails (a directory sits where
    // the read-back export goes, so the mapping is not found there): the backup
    // is imported over it.
    ctx.apple = store;
    const verify_path = try workPath(arena, try setupDir(arena, ctx.state_root), "verify");
    try occupy(h, try std.fmt.allocPrint(arena, "state/terminal-setup/{s}", .{std.fs.path.basename(verify_path)}));
    h.reset();
    try testing.expectEqual(Outcome.failed, run(testing.allocator, ctx, .{}, &h.out.writer).outcome);
    try testing.expect(std.mem.indexOf(u8, h.report(), "they are back as they were") != null);
    // No edit and no import failed (either would be named, as above): the
    // change went in before the read-back.
    try testing.expect(std.mem.indexOf(u8, h.report(), "/usr/bin/plutil") == null);
    try testing.expect(std.mem.indexOf(u8, h.report(), "/usr/bin/defaults import") == null);
    try testing.expectEqualStrings(record_before, try files.read(arena, record_file));
    try testing.expectEqualStrings(prefs_before, try exportDomain(h, store.domain));
}

test "newlineState vscode: the binding gives shift-enter, a profile without it takes that back, by OS" {
    const h = try Harness.init();
    defer h.deinit();
    try h.tmp.dir.createDirPath(testing.io, "data/Code/User/globalStorage");
    try h.tmp.dir.createDirPath(testing.io, "data/Code/User/profiles/1d77a59e");
    var env: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .macos, .home = h.root, .vscode_appdata = try h.join(&.{"data"}) };
    const ctx = try h.ctx(env);

    try expectState(.{ .ctrl_j = .setup_available }, h.state(ctx));
    env.os = .windows;
    try expectState(.{ .backslash = .setup_available }, h.state(try h.ctx(env)));
    env.os = .other;
    try expectState(.{ .backslash = .setup_available }, h.state(try h.ctx(env)));

    try testing.expectEqual(Outcome.changed, run(testing.allocator, ctx, .{}, &h.out.writer).outcome);
    for ([_]Env.Os{ .macos, .windows, .other }) |os| {
        env.os = os;
        try expectState(.shift_enter, h.state(try h.ctx(env)));
    }
    var no_probe = env;
    no_probe.no_probe = true;
    try expectState(.{ .backslash = null }, h.state(try h.ctx(no_probe)));

    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "data/Code/User/globalStorage/storage.json", .data =
        \\{"userDataProfiles":[{"location":"1d77a59e","name":"tsprobe"}]}
    });
    env.os = .macos;
    try expectState(.{ .ctrl_j = .setup_available }, h.state(try h.ctx(env)));
    env.os = .other;
    try expectState(.{ .backslash = .setup_available }, h.state(try h.ctx(env)));

    h.reset();
    const profile_file = try h.join(&.{ "data", "Code", "User", "profiles", "1d77a59e", "keybindings.json" });
    try testing.expectEqual(Outcome.changed, run(testing.allocator, ctx, .{ .target = .{ .keybindings = profile_file } }, &h.out.writer).outcome);
    try expectState(.shift_enter, h.state(try h.ctx(env)));
}

test "newlineState: a remote VS Code window, tmux, and terminals with no setup" {
    const h = try Harness.init();
    defer h.deinit();
    const remote: Env = .{ .terminal = .{ .term_program = "vscode" }, .remote_session = true, .os = .other, .home = h.root };
    for ([_]Env.Os{ .macos, .windows, .other }) |remote_os| {
        var on = remote;
        on.os = remote_os;
        try expectState(.{ .backslash = .vscode_remote }, h.state(try h.ctx(on)));
    }
    try expectState(.{ .ctrl_j = .tmux }, h.state(try h.ctx(.{ .terminal = .{ .term_program = "Apple_Terminal", .tmux = true } })));
    try expectState(.{ .ctrl_j = null }, h.state(try h.ctx(.{ .terminal = .{ .term_program = "iTerm.app" } })));
    try expectState(.{ .ctrl_j = null }, h.state(try h.ctx(.{ .terminal = .{ .term_program = "Hyper" } })));
    try expectState(.{ .ctrl_j = null }, h.state(try h.ctx(.{ .terminal = .{ .sty = true, .term = "screen-256color" } })));
    try expectState(.{ .ctrl_j = null }, h.state(try h.ctx(.{})));
    try expectState(.{ .backslash = null }, h.state(try h.ctx(.{ .terminal = .{ .term_program = "Hyper" }, .no_probe = true })));
    var stateless = try h.ctx(.{ .terminal = .{ .term_program = "Hyper" } });
    stateless.state_root = "";
    try expectState(.{ .backslash = null }, h.state(stateless));
    if (builtin.os.tag != .macos) try expectState(.{ .ctrl_j = null }, h.state(try h.ctx(.{ .terminal = .{ .term_program = "Apple_Terminal" }, .home = h.root })));
}

test "newlineState apple terminal (macOS): no saved settings and an unreadable record" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const h = try Harness.init();
    defer h.deinit();
    var ctx = try h.ctx(.{ .terminal = .{ .term_program = "Apple_Terminal" }, .home = h.root });
    ctx.terminal_pid = 4242;
    try expectState(.{ .ctrl_j = .setup_available }, h.state(ctx));
    try h.tmp.dir.createDirPath(testing.io, "state/terminal-setup");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/terminal-setup/installed.json", .data = "{nope" });
    try expectState(.{ .ctrl_j = null }, h.state(ctx));
}

test "Env.fromProcess reads METACODES_NO_PROBE as the rest of startup does: set, even to nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const name = "METACODES_NO_PROBE";
    const previous = if (std.c.getenv(name)) |raw| try arena.dupeZ(u8, std.mem.span(raw)) else null;
    defer if (previous) |value| paths.setEnv(name, value.ptr) else paths.unsetEnv(name);
    const values: []const ?[*:0]const u8 = if (builtin.os.tag == .windows) &.{ null, "1", "0" } else &.{ null, "1", "0", "" };
    for (values) |value| {
        if (value) |v| paths.setEnv(name, v) else paths.unsetEnv(name);
        try testing.expectEqual(value != null, (try Env.fromProcess(arena)).no_probe);
        try testing.expectEqual(std.c.getenv(name) != null, (try Env.fromProcess(arena)).no_probe);
    }
}

test "record: a backup recorded by its path under another state directory is found in this one" {
    const h = try Harness.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    try h.tmp.dir.createDirPath(testing.io, "cfg/Code/User");
    try h.tmp.dir.createDirPath(testing.io, "state/terminal-setup");
    const env: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .other, .home = h.root, .xdg_config_home = try h.join(&.{"cfg"}) };
    const ctx = try h.ctx(env);
    const file = try h.join(&.{ "cfg", "Code", "User", "keybindings.json" });
    try files.writeAtomic(file, try vscode.withBinding(arena, "[\n]\n"), false);
    const name = "Code-keybindings-20261029-021534.json";
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/terminal-setup/" ++ name, .data = "[\n]\n" });
    const old_dir = try h.join(&.{ "opt", "metacodes", "state", "terminal-setup" });
    const legacy = try std.json.Stringify.valueAlloc(arena, .{
        .schema = 1,
        .apple_terminal = .{ .domain = "com.apple.Terminal", .profiles = .{.{ .profile = "Basic", .seeded = true }}, .terminal_pid = 4064, .backups = .{try std.fs.path.join(arena, &.{ old_dir, "apple-terminal-20261029-021534.plist" })} },
        .vscode = .{.{ .keybindings = file, .product = "Code", .backup = try std.fs.path.join(arena, &.{ old_dir, name }) }},
    }, .{});
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/terminal-setup/installed.json", .data = legacy });

    const loaded = try loadRecord(arena, ctx.state_root);
    try testing.expectEqualStrings(name, loaded.vscode[0].backup.?);
    try testing.expectEqualStrings("apple-terminal-20261029-021534.plist", loaded.apple_terminal.?.backups[0]);

    const undo = run(testing.allocator, ctx, .{ .action = .restore, .target = .{ .vscode = vscode.vscode } }, &h.out.writer);
    try testing.expectEqual(Outcome.changed, undo.outcome);
    const here = try h.join(&.{ "state", "terminal-setup", name });
    try testing.expect(std.mem.indexOf(u8, h.report(), try std.fmt.allocPrint(arena, "The file as it was before setup: {s}\n", .{here})) != null);
    try testing.expect(std.mem.indexOf(u8, h.report(), old_dir) == null);
    try testing.expect(files.exists(here));
    const rewritten = try files.read(arena, try recordPath(arena, ctx.state_root));
    try testing.expect(std.mem.indexOf(u8, rewritten, "\"apple-terminal-20261029-021534.plist\"") != null);
}

test "record: backups made here are recorded by name and follow the state directory when it moves" {
    const h = try Harness.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    try h.tmp.dir.createDirPath(testing.io, "cfg/Code/User");
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "cfg/Code/User/keybindings.json", .data = "// mine\n[\n]\n" });
    const env: Env = .{ .terminal = .{ .term_program = "vscode" }, .os = .other, .home = h.root, .xdg_config_home = try h.join(&.{"cfg"}) };
    const ctx = try h.ctx(env);
    try testing.expectEqual(Outcome.changed, run(testing.allocator, ctx, .{}, &h.out.writer).outcome);
    const name = "Code-keybindings-20261029-021534.json";
    try testing.expectEqualStrings(name, (try loadRecord(arena, ctx.state_root)).vscode[0].backup.?);
    const on_disk = try files.read(arena, try recordPath(arena, ctx.state_root));
    try testing.expect(std.mem.indexOf(u8, on_disk, "\"backup\": \"" ++ name ++ "\"") != null);

    try h.tmp.dir.rename("state", h.tmp.dir, "moved", testing.io);
    var moved = ctx;
    moved.state_root = try h.join(&.{"moved"});
    h.reset();
    try testing.expectEqual(Outcome.changed, run(testing.allocator, moved, .{ .action = .restore }, &h.out.writer).outcome);
    const there = try h.join(&.{ "moved", "terminal-setup", name });
    try testing.expect(std.mem.indexOf(u8, h.report(), try std.fmt.allocPrint(arena, "The file as it was before setup: {s}\n", .{there})) != null);
    try testing.expectEqualStrings("// mine\n[\n]\n", try files.read(arena, there));
}
