const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const version = @import("metacodes-base").version;
const util_time = @import("metacodes-base").util.time;
const files = @import("files.zig");
const setup = @import("setup.zig");
const vscode = @import("vscode.zig");
const apple = @import("apple_terminal.zig");
const newline = @import("newline.zig");

pub const opt_out_env = "METACODES_NO_TERMINAL_SETUP_OFFER";
pub const ask_again_command = "metacodes terminal-setup --ask-again";

pub const Answer = enum { yes, later, never };

pub const Entry = struct {
    answer: Answer,
    asked: u32 = 1,
    version: []const u8 = "",
};

pub const Record = struct {
    schema: u32 = 1,
    hosts: std.json.ArrayHashMap(Entry) = .{},
};

pub const max_asks = 2;

pub const Loaded = union(enum) {
    record: Record,
    unreadable,

    pub fn entry(self: Loaded, host: []const u8) ?Entry {
        return switch (self) {
            .record => |record| record.hosts.map.get(host),
            .unreadable => null,
        };
    }

    pub fn due(self: Loaded, host: []const u8) bool {
        if (self == .unreadable) return false;
        const known = self.entry(host) orelse return true;
        return switch (known.answer) {
            .yes, .never => false,
            .later => known.asked < max_asks,
        };
    }
};

pub fn path(arena: std.mem.Allocator, state_root: []const u8) error{OutOfMemory}![]const u8 {
    return std.fs.path.join(arena, &.{ state_root, "terminal-setup", "offer.json" });
}

pub fn load(arena: std.mem.Allocator, state_root: []const u8) error{OutOfMemory}!Loaded {
    if (state_root.len == 0) return .unreadable;
    const bytes = files.read(arena, try path(arena, state_root)) catch |err| switch (err) {
        error.NotFound => return .{ .record = .{} },
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unreadable,
    };
    const record = std.json.parseFromSliceLeaky(Record, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unreadable,
    };
    return .{ .record = record };
}

pub const PutError = error{ OutOfMemory, RecordUnreadable, WriteFailed };

pub fn put(arena: std.mem.Allocator, state_root: []const u8, host: []const u8, entry: Entry) PutError!void {
    var record = switch (try load(arena, state_root)) {
        .record => |record| record,
        .unreadable => return error.RecordUnreadable,
    };
    try record.hosts.map.put(arena, host, entry);
    const body = try std.json.Stringify.valueAlloc(arena, record, .{ .whitespace = .indent_2 });
    files.writeAtomic(try path(arena, state_root), body, true) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.WriteFailed,
    };
}

pub const Forgot = enum { forgotten, nothing_recorded, still_there };

pub fn forget(arena: std.mem.Allocator, state_root: []const u8) error{OutOfMemory}!Forgot {
    if (state_root.len == 0) return .nothing_recorded;
    const file = try path(arena, state_root);
    if (!files.exists(file)) return .nothing_recorded;
    files.remove(file);
    return if (files.exists(file)) .still_there else .forgotten;
}

pub const apple_terminal_key = "apple-terminal";

pub fn productKey(arena: std.mem.Allocator, data_folder: []const u8) error{OutOfMemory}![]const u8 {
    var key: std.ArrayList(u8) = .empty;
    try key.appendSlice(arena, "vscode:");
    var word_open = false;
    for (data_folder) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            try key.append(arena, std.ascii.toLower(c));
            word_open = true;
        } else if (word_open) {
            try key.append(arena, '-');
            word_open = false;
        }
    }
    return std.mem.trimEnd(u8, key.items, "-");
}

pub fn hostKey(arena: std.mem.Allocator, env: setup.Env) error{OutOfMemory}!?[]const u8 {
    return switch (setup.detect(env)) {
        .apple_terminal => apple_terminal_key,
        .vscode => try productKey(arena, vscode.product(arena, env).data_folder),
        .vscode_remote, .native, .tmux, .other => null,
    };
}

pub fn targetKey(arena: std.mem.Allocator, env: setup.Env, target: setup.Target) error{OutOfMemory}!?[]const u8 {
    return switch (target) {
        .apple_terminal => apple_terminal_key,
        .vscode => |product| try productKey(arena, product.data_folder),
        .keybindings => if (setup.detect(env) == .vscode) hostKey(arena, env) else null,
    };
}

pub fn settle(arena: std.mem.Allocator, state_root: []const u8, host: []const u8, answer: Answer) void {
    const loaded = load(arena, state_root) catch return;
    const asked = if (loaded.entry(host)) |known| known.asked else 0;
    put(arena, state_root, host, .{ .answer = answer, .asked = asked, .version = version.semver }) catch {};
}

pub fn status(arena: std.mem.Allocator, state_root: []const u8, host: []const u8) error{OutOfMemory}![]const u8 {
    const loaded = try load(arena, state_root);
    if (loaded == .unreadable) {
        if (state_root.len == 0) return "Startup question: not asked, there is no state directory to keep the answer in.";
        return std.fmt.allocPrint(arena, "Startup question: not asked, its record {s} cannot be read. {s} removes the record.", .{ try path(arena, state_root), ask_again_command });
    }
    const known = loaded.entry(host) orelse return "Startup question: not asked in this terminal yet.";
    return switch (known.answer) {
        .yes => "Startup question: answered, not asked again. To be asked again: " ++ ask_again_command,
        .never => "Startup question: switched off for this terminal. To be asked again: " ++ ask_again_command,
        .later => if (loaded.due(host))
            "Startup question: put off once, asked one more time."
        else
            "Startup question: put off twice, not asked again. To be asked again: " ++ ask_again_command,
    };
}

pub const Start = struct {
    repl_session: bool,
    stdin_tty: bool,
    stdout_tty: bool,
    term: ?[]const u8,
};

pub fn interactiveStart(start: Start) bool {
    if (!start.repl_session or !start.stdin_tty or !start.stdout_tty) return false;
    const term = start.term orelse return true;
    return !std.mem.eql(u8, term, "dumb");
}

pub const Launch = struct {
    start: Start,
    stderr_tty: bool,
    ssh_session: bool,
    opted_out: bool,
};

pub fn wanted(launch: Launch) bool {
    return interactiveStart(launch.start) and launch.stderr_tty and !launch.ssh_session and !launch.opted_out;
}

pub const Session = struct {
    env: setup.Env,
    state_root: []const u8,
    io: std.Io,
    apple: apple.Store = .{},
    reader: apple.Reader = .at_startup,
    terminal_pid: ?i32 = null,
    now_unix: i64,
    command: []const u8 = "metacodes",

    pub fn here(arena: std.mem.Allocator, io: std.Io, state_root: []const u8, command: []const u8) error{OutOfMemory}!Session {
        return .{
            .env = try setup.Env.fromProcess(arena),
            .state_root = state_root,
            .io = io,
            .terminal_pid = apple.terminalPid(),
            .now_unix = util_time.nowUnix(),
            .command = command,
        };
    }

    fn query(self: Session) setup.NewlineQuery {
        return .{ .env = self.env, .state_root = self.state_root, .apple = self.apple, .terminal_pid = self.terminal_pid, .reader = self.reader };
    }

    fn context(self: Session, arena: std.mem.Allocator, restore_hint: []const u8) setup.Context {
        return .{
            .env = self.env,
            .state_root = self.state_root,
            .apple = self.apple,
            .now_unix = self.now_unix,
            .terminal_pid = self.terminal_pid orelse apple.runningTerminalPid(arena, self.io),
            .restore_hint = restore_hint,
        };
    }
};

pub const Console = struct {
    in: c_int = 0,
    out: c_int = 2,
};

pub const Result = struct {
    state: newline.State,
    answer: ?Answer = null,
};

pub fn atStart(gpa: std.mem.Allocator, launch: Launch, session: Session, console: Console) Result {
    const before = setup.newlineState(gpa, session.query());
    if (!wanted(launch) or before.reason() != .setup_available) return .{ .state = before };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const asked = (ask(gpa, arena_state.allocator(), session, console) catch null) orelse return .{ .state = before };
    return .{ .state = asked.state orelse before, .answer = asked.answer };
}

const Asked = struct {
    answer: Answer,
    state: ?newline.State = null,
};

fn ask(gpa: std.mem.Allocator, arena: std.mem.Allocator, session: Session, console: Console) error{OutOfMemory}!?Asked {
    const host = try hostKey(arena, session.env) orelse return null;
    const loaded = try load(arena, session.state_root);
    if (!loaded.due(host)) return null;
    const restore_hint = try std.fmt.allocPrint(arena, "{s} terminal-setup --restore", .{session.command});
    const text = try question(arena, session, restore_hint) orelse return null;
    const shown_before = if (loaded.entry(host)) |known| known.asked else 0;
    put(arena, session.state_root, host, .{ .answer = .later, .asked = shown_before + 1, .version = version.semver }) catch return null;
    if (!pfs.writeAll(console.out, text)) return .{ .answer = .later };
    var line_buf: [16]u8 = undefined;
    const answer = parseAnswer(readLine(console.in, &line_buf));
    switch (answer) {
        .yes => {
            const after = setUp(gpa, arena, session, console, restore_hint);
            settle(arena, session.state_root, host, .yes);
            return .{ .answer = .yes, .state = after };
        },
        .never => {
            settle(arena, session.state_root, host, .never);
            _ = pfs.writeAll(console.out, "OK, not asking again. /terminal-setup sets it up whenever you want.\n");
        },
        .later => {},
    }
    return .{ .answer = answer };
}

const choices = "  1. Set it up\n  2. Not now\n  3. Don't ask again\nChoice [1]: ";

fn question(arena: std.mem.Allocator, session: Session, restore_hint: []const u8) error{OutOfMemory}!?[]const u8 {
    switch (setup.detect(session.env)) {
        .apple_terminal => {
            const profiles = setup.appleProfilesToMap(arena, session.context(arena, restore_hint));
            const where: []const u8 = switch (profiles.len) {
                0 => "your default Terminal profile",
                1 => try std.fmt.allocPrint(arena, "your default profile \"{s}\"", .{profiles[0]}),
                else => try std.fmt.allocPrint(arena, "your profiles \"{s}\" and \"{s}\"", .{ profiles[0], profiles[1] }),
            };
            return try std.fmt.allocPrint(arena,
                \\Shift+Enter does not insert a newline in Apple Terminal yet.
                \\metacodes can map Shift+Return in {s}.
                \\Terminal's settings are backed up first; undo with: {s}
                \\{s}
            , .{ where, restore_hint, choices });
        },
        .vscode => {
            const product = vscode.product(arena, session.env);
            const keybindings = try vscode.keybindingsPath(arena, session.env, product) orelse return null;
            const undo: []const u8 = if (files.exists(keybindings)) "That file is backed up first; undo with:" else "Undo with:";
            return try std.fmt.allocPrint(arena,
                \\Shift+Enter does not insert a newline in {s} yet.
                \\metacodes can add a Shift+Enter key binding to {s}.
                \\{s} {s}
                \\{s}
            , .{ product.display, keybindings, undo, restore_hint, choices });
        },
        .vscode_remote, .native, .tmux, .other => return null,
    }
}

const apple_done =
    \\Done. Quit Terminal (Cmd+Q) now and open it again — before changing Terminal's settings or profiles — so Shift+Enter inserts a newline.
    \\In this window, Ctrl+J inserts a newline.
    \\
;
const vscode_done =
    \\Done. Shift+Enter inserts a newline in this terminal now.
    \\
;

fn setUp(gpa: std.mem.Allocator, arena: std.mem.Allocator, session: Session, console: Console, restore_hint: []const u8) newline.State {
    var report: std.Io.Writer.Allocating = .init(gpa);
    defer report.deinit();
    const outcome = setup.run(gpa, session.context(arena, restore_hint), .{}, &report.writer).outcome;
    const after = setup.newlineState(gpa, session.query());
    const done: ?[]const u8 = if (outcome != .changed) null else switch (setup.detect(session.env)) {
        .apple_terminal => apple_done,
        .vscode => if (after == .shift_enter) vscode_done else null,
        .vscode_remote, .native, .tmux, .other => null,
    };
    _ = pfs.writeAll(console.out, done orelse report.written());
    return after;
}

const Line = union(enum) {
    text: []const u8,
    closed,
};

fn readLine(fd: c_int, buf: []u8) Line {
    var len: usize = 0;
    while (true) {
        var byte: [1]u8 = undefined;
        const n = pfs.read(fd, &byte);
        if (n < 0 and builtin.os.tag != .windows and pfs.lastErrnoIs(.INTR)) continue;
        if (n <= 0) return .closed;
        if (byte[0] == '\n' or byte[0] == '\r') return .{ .text = buf[0..len] };
        if (len == buf.len) continue;
        buf[len] = byte[0];
        len += 1;
    }
}

fn parseAnswer(line: Line) Answer {
    const typed = switch (line) {
        .text => |text| std.mem.trim(u8, text, " \t"),
        .closed => return .later,
    };
    if (typed.len == 0 or std.mem.eql(u8, typed, "1")) return .yes;
    if (std.mem.eql(u8, typed, "3")) return .never;
    return .later;
}

const testing = std.testing;
const process = @import("platform").process;

const Scratch = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    state_root: []const u8,

    fn init() !*Scratch {
        const s = try testing.allocator.create(Scratch);
        s.* = .{ .arena_state = std.heap.ArenaAllocator.init(testing.allocator), .tmp = testing.tmpDir(.{}), .state_root = undefined };
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = buf[0..try s.tmp.dir.realPath(testing.io, &buf)];
        s.state_root = try std.fs.path.join(s.arena_state.allocator(), &.{ root, "state" });
        return s;
    }

    fn deinit(s: *Scratch) void {
        s.tmp.cleanup();
        s.arena_state.deinit();
        testing.allocator.destroy(s);
    }

    fn join(s: *Scratch, parts: []const []const u8) ![]const u8 {
        const arena = s.arena_state.allocator();
        var all: std.ArrayList([]const u8) = .empty;
        try all.append(arena, std.fs.path.dirname(s.state_root).?);
        try all.appendSlice(arena, parts);
        return std.fs.path.join(arena, all.items);
    }

    fn vscode(s: *Scratch) !Session {
        try s.tmp.dir.createDirPath(testing.io, "appdata/Code/User");
        return .{
            .env = .{ .terminal = .{ .term_program = "vscode" }, .os = .windows, .home = try s.join(&.{}), .appdata = try s.join(&.{"appdata"}) },
            .state_root = s.state_root,
            .io = testing.io,
            .now_unix = 1_793_240_134,
        };
    }

    fn keybindings(s: *Scratch) ![]const u8 {
        return s.join(&.{ "appdata", "Code", "User", "keybindings.json" });
    }

    fn start(s: *Scratch, launch: Launch, session: Session, typed: []const u8) !Started {
        const arena = s.arena_state.allocator();
        try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "typed", .data = typed });
        const in = try pfs.openZ(try s.join(&.{"typed"}), .{ .ACCMODE = .RDONLY }, 0);
        defer pfs.close(in);
        const said_path = try s.join(&.{"said"});
        const out = try pfs.openZ(said_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        const result = atStart(testing.allocator, launch, session, .{ .in = in, .out = out });
        pfs.close(out);
        const said = try files.read(arena, said_path);
        return .{ .result = result, .said = try std.mem.replaceOwned(u8, arena, said, "\r\n", "\n") };
    }

    fn recorded(s: *Scratch, host: []const u8) !?Entry {
        return (try load(s.arena_state.allocator(), s.state_root)).entry(host);
    }

    fn written(s: *Scratch) !bool {
        return files.exists(try path(s.arena_state.allocator(), s.state_root));
    }
};

const Started = struct {
    result: Result,
    said: []const u8,
};

const at_a_terminal: Launch = .{
    .start = .{ .repl_session = true, .stdin_tty = true, .stdout_tty = true, .term = "xterm-256color" },
    .stderr_tty = true,
    .ssh_session = false,
    .opted_out = false,
};

fn has(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "offer: an answer is kept per terminal, in the file the design names, and read back" {
    const s = try Scratch.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try testing.expect((try load(arena, s.state_root)).due("apple-terminal"));
    try put(arena, s.state_root, "apple-terminal", .{ .answer = .yes, .asked = 1, .version = "0.18.2" });
    try put(arena, s.state_root, "vscode:cursor", .{ .answer = .never, .asked = 1, .version = "0.18.2" });
    const written = try files.read(arena, try std.fs.path.join(arena, &.{ s.state_root, "terminal-setup", "offer.json" }));
    try testing.expectEqualStrings(
        \\{
        \\  "schema": 1,
        \\  "hosts": {
        \\    "apple-terminal": {
        \\      "answer": "yes",
        \\      "asked": 1,
        \\      "version": "0.18.2"
        \\    },
        \\    "vscode:cursor": {
        \\      "answer": "never",
        \\      "asked": 1,
        \\      "version": "0.18.2"
        \\    }
        \\  }
        \\}
    , written);
    const loaded = try load(arena, s.state_root);
    try testing.expect(!loaded.due("apple-terminal"));
    try testing.expect(!loaded.due("vscode:cursor"));
    try testing.expect(loaded.due("vscode:code"));
    try testing.expectEqual(Answer.never, loaded.entry("vscode:cursor").?.answer);
    try testing.expectEqualStrings("0.18.2", loaded.entry("apple-terminal").?.version);
}

test "offer: later is asked once more, and no further" {
    const s = try Scratch.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try put(arena, s.state_root, "apple-terminal", .{ .answer = .later, .asked = 1 });
    try testing.expect((try load(arena, s.state_root)).due("apple-terminal"));
    try put(arena, s.state_root, "apple-terminal", .{ .answer = .later, .asked = 2 });
    const loaded = try load(arena, s.state_root);
    try testing.expect(!loaded.due("apple-terminal"));
    try testing.expectEqual(@as(u32, 2), loaded.entry("apple-terminal").?.asked);
}

test "offer: a record that cannot be read counts as asked and is not written over" {
    const s = try Scratch.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.tmp.dir.createDirPath(testing.io, "state/terminal-setup");
    for ([_][]const u8{ "{nope", "{\"hosts\": {\"apple-terminal\": {\"answer\": \"perhaps\"}}}" }) |garbage| {
        try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/terminal-setup/offer.json", .data = garbage });
        const loaded = try load(arena, s.state_root);
        try testing.expect(loaded == .unreadable);
        try testing.expect(!loaded.due("apple-terminal"));
        try testing.expect(!loaded.due("vscode:code"));
        try testing.expectError(error.RecordUnreadable, put(arena, s.state_root, "apple-terminal", .{ .answer = .yes }));
        try testing.expectEqualStrings(garbage, try files.read(arena, try path(arena, s.state_root)));
    }
    try testing.expect(!(try load(arena, "")).due("apple-terminal"));
}

test "offer: forget removes the answers and says when there were none" {
    const s = try Scratch.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try testing.expectEqual(Forgot.nothing_recorded, try forget(arena, s.state_root));
    try testing.expectEqual(Forgot.nothing_recorded, try forget(arena, ""));
    try put(arena, s.state_root, "apple-terminal", .{ .answer = .never });
    try testing.expectEqual(Forgot.forgotten, try forget(arena, s.state_root));
    try testing.expect(!files.exists(try path(arena, s.state_root)));
    try testing.expect((try load(arena, s.state_root)).due("apple-terminal"));
}

test "hostKey: Apple Terminal, each VS Code build by its folder, and nothing for the rest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("apple-terminal", (try hostKey(arena, .{ .terminal = .{ .term_program = "Apple_Terminal" } })).?);
    try testing.expectEqualStrings("vscode:code", (try hostKey(arena, .{ .terminal = .{ .term_program = "vscode" } })).?);
    try testing.expectEqualStrings("vscode:cursor", (try hostKey(arena, .{ .terminal = .{ .term_program = "vscode" }, .cursor_trace_id = true })).?);
    try testing.expectEqualStrings("vscode:code-insiders", (try hostKey(arena, .{ .terminal = .{ .term_program = "vscode" }, .term_program_version = "1.99.0-insider" })).?);
    try testing.expect(try hostKey(arena, .{ .terminal = .{ .term_program = "vscode" }, .remote_session = true }) == null);
    try testing.expect(try hostKey(arena, .{ .terminal = .{ .term_program = "Apple_Terminal", .tmux = true } }) == null);
    try testing.expect(try hostKey(arena, .{ .terminal = .{ .term_program = "iTerm.app" } }) == null);
    try testing.expect(try hostKey(arena, .{}) == null);
}

test "interactiveStart: a REPL session on a terminal that is not dumb" {
    const tty: Start = .{ .repl_session = true, .stdin_tty = true, .stdout_tty = true, .term = "xterm-256color" };
    try testing.expect(interactiveStart(tty));
    var start = tty;
    start.term = null;
    try testing.expect(interactiveStart(start));
    start.term = "dumb";
    try testing.expect(!interactiveStart(start));
    start = tty;
    start.repl_session = false;
    try testing.expect(!interactiveStart(start));
    start = tty;
    start.stdin_tty = false;
    try testing.expect(!interactiveStart(start));
    start = tty;
    start.stdout_tty = false;
    try testing.expect(!interactiveStart(start));
}

test "hostKey and targetKey name the same terminal the same way" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const in_apple: setup.Env = .{ .terminal = .{ .term_program = "Apple_Terminal" } };
    const in_cursor: setup.Env = .{ .terminal = .{ .term_program = "vscode" }, .cursor_trace_id = true };
    try testing.expectEqualStrings("apple-terminal", (try targetKey(arena, in_cursor, .apple_terminal)).?);
    try testing.expectEqualStrings("vscode:cursor", (try targetKey(arena, in_apple, .{ .vscode = vscode.cursor })).?);
    try testing.expectEqualStrings("vscode:code-insiders", (try targetKey(arena, in_apple, .{ .vscode = vscode.vscode_insiders })).?);
    try testing.expectEqualStrings("vscode:cursor", (try targetKey(arena, in_cursor, .{ .keybindings = "/p/keybindings.json" })).?);
    try testing.expect(try targetKey(arena, in_apple, .{ .keybindings = "/p/keybindings.json" }) == null);
}

test "wanted: an interactive start at a local terminal that has not opted out" {
    try testing.expect(wanted(at_a_terminal));
    var launch = at_a_terminal;
    launch.start.repl_session = false;
    try testing.expect(!wanted(launch));
    launch = at_a_terminal;
    launch.start.stdin_tty = false;
    try testing.expect(!wanted(launch));
    launch = at_a_terminal;
    launch.start.stdout_tty = false;
    try testing.expect(!wanted(launch));
    launch = at_a_terminal;
    launch.start.term = "dumb";
    try testing.expect(!wanted(launch));
    launch = at_a_terminal;
    launch.stderr_tty = false;
    try testing.expect(!wanted(launch));
    launch = at_a_terminal;
    launch.ssh_session = true;
    try testing.expect(!wanted(launch));
    launch = at_a_terminal;
    launch.opted_out = true;
    try testing.expect(!wanted(launch));
}

test "parseAnswer: Enter and 1 set it up, 3 stops asking, anything else and a closed input wait" {
    try testing.expectEqual(Answer.yes, parseAnswer(.{ .text = "" }));
    try testing.expectEqual(Answer.yes, parseAnswer(.{ .text = "1" }));
    try testing.expectEqual(Answer.yes, parseAnswer(.{ .text = " 1\t" }));
    try testing.expectEqual(Answer.never, parseAnswer(.{ .text = "3" }));
    try testing.expectEqual(Answer.later, parseAnswer(.{ .text = "2" }));
    try testing.expectEqual(Answer.later, parseAnswer(.{ .text = "11" }));
    try testing.expectEqual(Answer.later, parseAnswer(.{ .text = "y" }));
    try testing.expectEqual(Answer.later, parseAnswer(.{ .text = "a\\" }));
    try testing.expectEqual(Answer.later, parseAnswer(.closed));
}

test "at start in VS Code: 1 or Enter adds the binding, records yes, and is not asked again" {
    for ([_][]const u8{ "1\n", "\n", " 1 \r\n" }) |typed| {
        const s = try Scratch.init();
        defer s.deinit();
        const arena = s.arena_state.allocator();
        const session = try s.vscode();
        const first = try s.start(at_a_terminal, session, typed);
        errdefer std.debug.print("typed {f}, said:\n{s}\n", .{ std.ascii.hexEscape(typed, .lower), first.said });
        try testing.expectEqual(@as(?Answer, .yes), first.result.answer);
        try testing.expectEqualStrings("shift-enter", first.result.state.text());
        const expected = try std.fmt.allocPrint(arena,
            \\Shift+Enter does not insert a newline in Visual Studio Code yet.
            \\metacodes can add a Shift+Enter key binding to {s}.
            \\Undo with: metacodes terminal-setup --restore
            \\  1. Set it up
            \\  2. Not now
            \\  3. Don't ask again
            \\Choice [1]: Done. Shift+Enter inserts a newline in this terminal now.
            \\
        , .{try s.keybindings()});
        try testing.expectEqualStrings(expected, first.said);
        try testing.expectEqual(vscode.Status.installed, try vscode.classify(arena, try files.read(arena, try s.keybindings())));
        const entry = (try s.recorded("vscode:code")).?;
        try testing.expectEqual(Answer.yes, entry.answer);
        try testing.expectEqual(@as(u32, 1), entry.asked);
        try testing.expectEqualStrings(version.semver, entry.version);

        const second = try s.start(at_a_terminal, session, "1\n");
        try testing.expectEqual(@as(?Answer, null), second.result.answer);
        try testing.expectEqualStrings("", second.said);
        try testing.expectEqualStrings("shift-enter", second.result.state.text());
    }
}

test "at start in VS Code: 3 changes nothing, records never, and is not asked again" {
    const s = try Scratch.init();
    defer s.deinit();
    const session = try s.vscode();
    const first = try s.start(at_a_terminal, session, "3\n");
    try testing.expectEqual(@as(?Answer, .never), first.result.answer);
    try testing.expectEqualStrings("backslash:setup-available", first.result.state.text());
    try testing.expect(has(first.said, "Choice [1]: OK, not asking again. /terminal-setup sets it up whenever you want.\n"));
    try testing.expect(!files.exists(try s.keybindings()));
    const entry = (try s.recorded("vscode:code")).?;
    try testing.expectEqual(Answer.never, entry.answer);
    try testing.expectEqual(@as(u32, 1), entry.asked);

    const second = try s.start(at_a_terminal, session, "1\n");
    try testing.expectEqual(@as(?Answer, null), second.result.answer);
    try testing.expectEqualStrings("", second.said);
    try testing.expect(!files.exists(try s.keybindings()));
}

test "at start in VS Code: 2, another answer or a closed input ask once more and then stop" {
    for ([_][]const u8{ "2\n", "what\n", "", "1" }) |typed| {
        const s = try Scratch.init();
        defer s.deinit();
        const session = try s.vscode();
        errdefer std.debug.print("typed {f}\n", .{std.ascii.hexEscape(typed, .lower)});
        for ([_]u32{ 1, 2 }) |round| {
            const asked = try s.start(at_a_terminal, session, typed);
            try testing.expectEqual(@as(?Answer, .later), asked.result.answer);
            try testing.expect(std.mem.endsWith(u8, asked.said, "Choice [1]: "));
            try testing.expectEqualStrings("backslash:setup-available", asked.result.state.text());
            const entry = (try s.recorded("vscode:code")).?;
            try testing.expectEqual(Answer.later, entry.answer);
            try testing.expectEqual(round, entry.asked);
        }
        const third = try s.start(at_a_terminal, session, "1\n");
        try testing.expectEqual(@as(?Answer, null), third.result.answer);
        try testing.expectEqualStrings("", third.said);
        try testing.expect(!files.exists(try s.keybindings()));
    }
}

test "at start: each start that is not an interactive one at a local terminal asks nothing and writes nothing" {
    const s = try Scratch.init();
    defer s.deinit();
    const session = try s.vscode();
    const flips = [_]struct { []const u8, Launch }{
        .{ "not a REPL session", blk: {
            var launch = at_a_terminal;
            launch.start.repl_session = false;
            break :blk launch;
        } },
        .{ "stdin is not a terminal", blk: {
            var launch = at_a_terminal;
            launch.start.stdin_tty = false;
            break :blk launch;
        } },
        .{ "stdout is not a terminal", blk: {
            var launch = at_a_terminal;
            launch.start.stdout_tty = false;
            break :blk launch;
        } },
        .{ "stderr is not a terminal", blk: {
            var launch = at_a_terminal;
            launch.stderr_tty = false;
            break :blk launch;
        } },
        .{ "TERM=dumb", blk: {
            var launch = at_a_terminal;
            launch.start.term = "dumb";
            break :blk launch;
        } },
        .{ "an SSH session", blk: {
            var launch = at_a_terminal;
            launch.ssh_session = true;
            break :blk launch;
        } },
        .{ opt_out_env, blk: {
            var launch = at_a_terminal;
            launch.opted_out = true;
            break :blk launch;
        } },
    };
    for (flips) |flip| {
        errdefer std.debug.print("{s}\n", .{flip[0]});
        const started = try s.start(flip[1], session, "1\n");
        try testing.expectEqual(@as(?Answer, null), started.result.answer);
        try testing.expectEqualStrings("", started.said);
        try testing.expectEqualStrings("backslash:setup-available", started.result.state.text());
        try testing.expect(!try s.written());
        try testing.expect(!files.exists(try s.keybindings()));
    }
    var no_probe = session;
    no_probe.env.no_probe = true;
    const quiet = try s.start(at_a_terminal, no_probe, "1\n");
    try testing.expectEqual(@as(?Answer, null), quiet.result.answer);
    try testing.expectEqualStrings("", quiet.said);
    try testing.expectEqualStrings("backslash", quiet.result.state.text());
    try testing.expect(!try s.written());

    var remote = session;
    remote.env.remote_session = true;
    const elsewhere = try s.start(at_a_terminal, remote, "1\n");
    try testing.expectEqual(@as(?Answer, null), elsewhere.result.answer);
    try testing.expectEqualStrings("", elsewhere.said);
    try testing.expectEqualStrings("backslash:vscode-remote", elsewhere.result.state.text());
    try testing.expect(!try s.written());
}

test "at start in VS Code: a setup that is refused prints why, counts as asked, and the session goes on" {
    const s = try Scratch.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    const session = try s.vscode();
    const taken = "[{\"key\": \"shift+enter\", \"command\": \"x\", \"when\": \"terminalFocus\"}]";
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "appdata/Code/User/keybindings.json", .data = taken });
    const first = try s.start(at_a_terminal, session, "1\n");
    try testing.expectEqual(@as(?Answer, .yes), first.result.answer);
    try testing.expect(has(first.said, "That file is backed up first; undo with: metacodes terminal-setup --restore\n"));
    try testing.expect(has(first.said, "already binds Shift+Enter in the terminal:"));
    try testing.expect(has(first.said, "Left unchanged."));
    try testing.expect(!has(first.said, "Done."));
    try testing.expectEqualStrings("backslash:setup-available", first.result.state.text());
    try testing.expectEqualStrings(taken, try files.read(arena, try s.keybindings()));
    try testing.expectEqual(Answer.yes, (try s.recorded("vscode:code")).?.answer);

    const second = try s.start(at_a_terminal, session, "1\n");
    try testing.expectEqual(@as(?Answer, null), second.result.answer);
    try testing.expectEqualStrings("", second.said);
}

test "at start: a record that cannot be read or written means no question" {
    const s = try Scratch.init();
    defer s.deinit();
    const session = try s.vscode();
    try s.tmp.dir.createDirPath(testing.io, "state/terminal-setup");
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/terminal-setup/offer.json", .data = "{nope" });
    const unreadable = try s.start(at_a_terminal, session, "1\n");
    try testing.expectEqual(@as(?Answer, null), unreadable.result.answer);
    try testing.expectEqualStrings("", unreadable.said);
    try testing.expect(!files.exists(try s.keybindings()));

    try s.tmp.dir.deleteFile(testing.io, "state/terminal-setup/offer.json");
    try s.tmp.dir.createDirPath(testing.io, "state/terminal-setup/offer.json");
    const unwritable = try s.start(at_a_terminal, session, "1\n");
    try testing.expectEqual(@as(?Answer, null), unwritable.result.answer);
    try testing.expectEqualStrings("", unwritable.said);
    try testing.expect(!files.exists(try s.keybindings()));
}

test "running terminal-setup by hand settles the question: set up or refused is yes, restore is never" {
    const s = try Scratch.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    const session = try s.vscode();
    const ctx = session.context(arena, "metacodes terminal-setup --restore");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    try testing.expectEqual(setup.Outcome.unchanged, setup.run(testing.allocator, ctx, .{ .action = .preview }, &out.writer).outcome);
    try testing.expect(std.mem.endsWith(u8, out.written(), "Dry run: nothing changed.\nStartup question: not asked in this terminal yet.\n"));
    try testing.expect(!try s.written());

    try testing.expectEqual(setup.Outcome.changed, setup.run(testing.allocator, ctx, .{}, &out.writer).outcome);
    const by_hand = (try s.recorded("vscode:code")).?;
    try testing.expectEqual(Answer.yes, by_hand.answer);
    try testing.expectEqual(@as(u32, 0), by_hand.asked);
    try testing.expectEqualStrings("", (try s.start(at_a_terminal, session, "1\n")).said);

    out.clearRetainingCapacity();
    try testing.expectEqual(setup.Outcome.unchanged, setup.run(testing.allocator, ctx, .{ .action = .preview }, &out.writer).outcome);
    try testing.expect(std.mem.endsWith(u8, out.written(), "Startup question: answered, not asked again. To be asked again: metacodes terminal-setup --ask-again\n"));

    try testing.expectEqual(setup.Outcome.changed, setup.run(testing.allocator, ctx, .{ .action = .restore }, &out.writer).outcome);
    try testing.expectEqual(Answer.never, (try s.recorded("vscode:code")).?.answer);
    const after_restore = try s.start(at_a_terminal, session, "1\n");
    try testing.expectEqual(@as(?Answer, null), after_restore.result.answer);
    try testing.expectEqualStrings("", after_restore.said);
    try testing.expectEqualStrings("backslash:setup-available", after_restore.result.state.text());
    try testing.expect(!has(try files.read(arena, try s.keybindings()), "sendSequence"));

    try testing.expectEqual(Forgot.forgotten, try forget(arena, s.state_root));
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "appdata/Code/User/keybindings.json", .data = "{not a list" });
    try testing.expectEqual(setup.Outcome.refused, setup.run(testing.allocator, ctx, .{}, &out.writer).outcome);
    try testing.expectEqual(Answer.yes, (try s.recorded("vscode:code")).?.answer);

    try testing.expectEqual(Forgot.forgotten, try forget(arena, s.state_root));
    try testing.expectEqual(setup.Outcome.unchanged, setup.run(testing.allocator, ctx, .{ .action = .restore }, &out.writer).outcome);
    try testing.expectEqual(Answer.never, (try s.recorded("vscode:code")).?.answer);
    try testing.expect(try s.recorded("apple-terminal") == null);

    try testing.expectEqual(setup.Outcome.refused, setup.run(testing.allocator, ctx, .{ .action = .restore, .target = .{ .vscode = vscode.cursor } }, &out.writer).outcome);
    try testing.expectEqual(Answer.never, (try s.recorded("vscode:cursor")).?.answer);
}

test "status: what the record says about the question, and how to be asked again" {
    const s = try Scratch.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try testing.expectEqualStrings("Startup question: not asked in this terminal yet.", try status(arena, s.state_root, "apple-terminal"));
    try put(arena, s.state_root, "apple-terminal", .{ .answer = .later, .asked = 1 });
    try testing.expectEqualStrings("Startup question: put off once, asked one more time.", try status(arena, s.state_root, "apple-terminal"));
    try testing.expectEqualStrings("Startup question: not asked in this terminal yet.", try status(arena, s.state_root, "vscode:code"));
    try put(arena, s.state_root, "apple-terminal", .{ .answer = .later, .asked = 2 });
    try testing.expectEqualStrings("Startup question: put off twice, not asked again. To be asked again: metacodes terminal-setup --ask-again", try status(arena, s.state_root, "apple-terminal"));
    try put(arena, s.state_root, "apple-terminal", .{ .answer = .never });
    try testing.expectEqualStrings("Startup question: switched off for this terminal. To be asked again: metacodes terminal-setup --ask-again", try status(arena, s.state_root, "apple-terminal"));
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/terminal-setup/offer.json", .data = "{nope" });
    const unreadable = try status(arena, s.state_root, "apple-terminal");
    try testing.expect(std.mem.startsWith(u8, unreadable, "Startup question: not asked, its record "));
    try testing.expect(std.mem.endsWith(u8, unreadable, "offer.json cannot be read. metacodes terminal-setup --ask-again removes the record."));
    try testing.expect(has(try status(arena, "", "apple-terminal"), "no state directory"));
}

fn seedTerminalDomain(s: *Scratch, profiles: []const u8) !apple.Store {
    const arena = s.arena_state.allocator();
    try s.tmp.dir.createDirPath(testing.io, "domain");
    const store: apple.Store = .{ .domain = try s.join(&.{ "domain", "terminal" }) };
    const seed_json = try arena.dupeZ(u8, try s.join(&.{"seed.json"}));
    const seed_plist = try arena.dupeZ(u8, try s.join(&.{"seed.plist"}));
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "seed.json", .data = profiles });
    try testing.expectEqual(@as(i32, 0), (try process.capture(&.{ "/usr/bin/plutil", "-convert", "binary1", "-o", seed_plist.ptr, seed_json.ptr, null }, arena, .{})).exit_code);
    try testing.expectEqual(@as(i32, 0), (try process.capture(&.{ "/usr/bin/defaults", "import", (try arena.dupeZ(u8, store.domain)).ptr, seed_plist.ptr, null }, arena, .{ .inherit_env = true })).exit_code);
    return store;
}

fn exportedDomain(s: *Scratch, store: apple.Store) ![]const u8 {
    const arena = s.arena_state.allocator();
    const exported = try process.capture(&.{ "/usr/bin/defaults", "export", (try arena.dupeZ(u8, store.domain)).ptr, "-", null }, arena, .{ .inherit_env = true });
    try testing.expectEqual(@as(i32, 0), exported.exit_code);
    return exported.stdout;
}

test "at start in Apple Terminal (macOS): 1 maps Shift+Return in a temporary domain and hands on ctrl-j:restart-terminal" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const s = try Scratch.init();
    defer s.deinit();
    const store = try seedTerminalDomain(s,
        \\{"Default Window Settings":"Basic","Startup Window Settings":"Basic","Window Settings":{"Basic":{"name":"Basic"},"Pro":{"name":"Pro"}}}
    );
    try testing.expect(!has(try exportedDomain(s, store), apple.shift_return));
    const session: Session = .{
        .env = .{ .terminal = .{ .term_program = "Apple_Terminal" }, .home = try s.join(&.{}) },
        .state_root = s.state_root,
        .io = testing.io,
        .apple = store,
        .reader = .{},
        .terminal_pid = 4242,
        .now_unix = 1_793_240_134,
    };
    const first = try s.start(at_a_terminal, session, "1\n");
    errdefer std.debug.print("said:\n{s}\n", .{first.said});
    try testing.expectEqual(@as(?Answer, .yes), first.result.answer);
    try testing.expectEqualStrings(
        \\Shift+Enter does not insert a newline in Apple Terminal yet.
        \\metacodes can map Shift+Return in your default profile "Basic".
        \\Terminal's settings are backed up first; undo with: metacodes terminal-setup --restore
        \\  1. Set it up
        \\  2. Not now
        \\  3. Don't ask again
        \\Choice [1]: Done. Quit Terminal (Cmd+Q) now and open it again — before changing Terminal's settings or profiles — so Shift+Enter inserts a newline.
        \\In this window, Ctrl+J inserts a newline.
        \\
    , first.said);
    try testing.expectEqualStrings("ctrl-j:restart-terminal", first.result.state.text());
    try testing.expect(has(try exportedDomain(s, store), apple.shift_return));
    const entry = (try s.recorded("apple-terminal")).?;
    try testing.expectEqual(Answer.yes, entry.answer);
    try testing.expectEqual(@as(u32, 1), entry.asked);

    const same_terminal = try s.start(at_a_terminal, session, "1\n");
    try testing.expectEqualStrings("", same_terminal.said);
    try testing.expectEqualStrings("ctrl-j:restart-terminal", same_terminal.result.state.text());
    var reopened = session;
    reopened.terminal_pid = 4343;
    const after_restart = try s.start(at_a_terminal, reopened, "1\n");
    try testing.expectEqualStrings("", after_restart.said);
    try testing.expectEqualStrings("shift-enter", after_restart.result.state.text());
}

test "at start in Apple Terminal (macOS): two profiles are both named, and a mapping that is taken is explained" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const s = try Scratch.init();
    defer s.deinit();
    const store = try seedTerminalDomain(s,
        \\{"Default Window Settings":"Basic","Startup Window Settings":"Pro","Window Settings":{"Basic":{"name":"Basic"},"Pro":{"name":"Pro"}}}
    );
    var session: Session = .{
        .env = .{ .terminal = .{ .term_program = "Apple_Terminal" }, .home = try s.join(&.{}) },
        .state_root = s.state_root,
        .io = testing.io,
        .apple = store,
        .reader = .{},
        .terminal_pid = 4242,
        .now_unix = 1_793_240_134,
    };
    const put_off = try s.start(at_a_terminal, session, "2\n");
    try testing.expect(has(put_off.said, "metacodes can map Shift+Return in your profiles \"Basic\" and \"Pro\".\n"));
    try testing.expectEqualStrings("ctrl-j:setup-available", put_off.result.state.text());
    try testing.expect(!has(try exportedDomain(s, store), apple.shift_return));

    session.apple = try seedTerminalDomain(s,
        \\{"Default Window Settings":"Basic","Startup Window Settings":"Basic","Window Settings":{"Basic":{"name":"Basic","keyMapBoundKeys":{"$000D":"mine"}}}}
    );
    const taken = try s.start(at_a_terminal, session, "\n");
    errdefer std.debug.print("said:\n{s}\n", .{taken.said});
    try testing.expectEqual(@as(?Answer, .yes), taken.result.answer);
    try testing.expect(has(taken.said, "metacodes can map Shift+Return in your default Terminal profile.\n"));
    try testing.expect(has(taken.said, "Shift+Return in the profile \"Basic\" already sends mine: left unchanged."));
    try testing.expect(!has(taken.said, "Done."));
    try testing.expectEqualStrings("ctrl-j:setup-available", taken.result.state.text());
    const entry = (try s.recorded("apple-terminal")).?;
    try testing.expectEqual(Answer.yes, entry.answer);
    try testing.expectEqual(@as(u32, 2), entry.asked);
}

test "at start in Apple Terminal (macOS): a plutil that does not answer within the startup limit is stopped and reaped, and nothing is asked" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const s = try Scratch.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    const store = try seedTerminalDomain(s,
        \\{"Default Window Settings":"Basic","Startup Window Settings":"Basic","Window Settings":{"Basic":{"name":"Basic"}}}
    );
    const pid_file = try s.join(&.{"plutil.pid"});
    const stuck_plutil = try s.join(&.{"plutil"});
    const hangs_for_s = 60;
    try s.tmp.dir.writeFile(testing.io, .{
        .sub_path = "plutil",
        .data = try std.fmt.allocPrint(arena, "#!/bin/sh\necho $$ > '{s}'\nexec /bin/sleep {d}\n", .{ pid_file, hangs_for_s }),
    });
    try testing.expectEqual(@as(c_int, 0), pfs.chmod(try arena.dupeZ(u8, stuck_plutil), 0o755));
    const limit_ms = apple.Reader.at_startup.limit_ms;
    try testing.expectEqual(@as(u64, 2_000), limit_ms);
    const session: Session = .{
        .env = .{ .terminal = .{ .term_program = "Apple_Terminal" }, .home = try s.join(&.{}) },
        .state_root = s.state_root,
        .io = testing.io,
        .apple = store,
        .reader = .{ .plutil = stuck_plutil, .limit_ms = limit_ms },
        .terminal_pid = 4242,
        .now_unix = 1_793_240_134,
    };

    const began_ms = util_time.nowMs();
    const started = try s.start(at_a_terminal, session, "1\n");
    const took_ms = util_time.nowMs() - began_ms;
    const stuck_pid = try std.fmt.parseInt(std.c.pid_t, std.mem.trim(u8, try files.read(arena, pid_file), " \n"), 10);
    defer _ = std.c.kill(stuck_pid, std.c.SIG.KILL);
    errdefer std.debug.print("took {d} ms, said:\n{s}\n", .{ took_ms, started.said });

    try testing.expectEqual(@as(?Answer, null), started.result.answer);
    try testing.expectEqualStrings("", started.said);
    try testing.expectEqualStrings("ctrl-j", started.result.state.text());
    try testing.expect(!try s.written());
    try testing.expect(!has(try exportedDomain(s, store), apple.shift_return));
    try testing.expect(took_ms >= limit_ms - 100);
    try testing.expect(took_ms < hangs_for_s * std.time.ms_per_s / 2);
    try testing.expectEqual(@as(c_int, -1), std.c.kill(stuck_pid, @enumFromInt(0)));
    try testing.expect(pfs.lastErrnoIs(.SRCH));

    var patient = session;
    patient.reader = .{};
    const asked = try s.start(at_a_terminal, patient, "2\n");
    try testing.expectEqual(@as(?Answer, .later), asked.result.answer);
    try testing.expectEqualStrings("ctrl-j:setup-available", asked.result.state.text());
}

test "the reads of Terminal's settings at startup give up after two seconds; a query built by hand keeps the usual limit" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(@as(u64, 2_000), (try setup.NewlineQuery.here(arena, "")).reader.limit_ms);
    const session = try Session.here(arena, testing.io, "", "metacodes");
    try testing.expectEqual(@as(u64, 2_000), session.query().reader.limit_ms);
    const by_hand: setup.NewlineQuery = .{ .env = .{}, .state_root = "" };
    try testing.expectEqual(@as(u64, 30_000), by_hand.reader.limit_ms);
}
