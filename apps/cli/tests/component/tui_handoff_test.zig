const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;

const testing = std.testing;
const is_windows = builtin.os.tag == .windows;
const STUB = if (is_windows) "zig-out/bin/tui_stub.exe" else "zig-out/bin/tui_stub";
const ZIG = if (is_windows) "metacodes.exe" else "metacodes";
const TUI = if (is_windows) "metacodes-tui.exe" else "metacodes-tui";
const UNKNOWN_PROVIDER = "error: unknown provider 'nobody'; run with a registered provider id or alias\n";

const Tui = enum { stub, unrunnable, missing };
const Console = enum { no_console, this_console };
const Probing = enum { no_probe, probing };

const Run = struct {
    code: u8,
    stdout: []const u8,
    stderr: []const u8,
};

const Install = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8,
    log: []const u8,
    pass_state_dir: bool,

    fn init(self: *Install, tui: Tui) !void {
        const cli = std.mem.span(std.c.getenv("METACODES_TEST_CLI_BIN") orelse return error.SkipZigTest);
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        self.pass_state_dir = true;
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const a = self.arena_state.allocator();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        self.root = try a.dupe(u8, buf[0..try self.tmp.dir.realPath(testing.io, &buf)]);
        self.log = try std.fs.path.join(a, &.{ self.root, "tui.log" });
        try self.tmp.dir.createDirPath(testing.io, "bin");
        try self.tmp.dir.createDirPath(testing.io, "home");
        try std.Io.Dir.cwd().copyFile(cli, self.tmp.dir, "bin/" ++ ZIG, testing.io, .{});
        switch (tui) {
            .stub => std.Io.Dir.cwd().copyFile(STUB, self.tmp.dir, "bin/" ++ TUI, testing.io, .{}) catch |err| {
                std.debug.print("tui_handoff_test: {s} is missing (zig build test:harness): {s}\n", .{ STUB, @errorName(err) });
                return err;
            },
            .unrunnable => try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/" ++ TUI, .data = "not a program\n" }),
            .missing => {},
        }
    }

    fn deinit(self: *Install) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn run(self: *Install, env: []const [2][]const u8, args: []const []const u8) !Run {
        return self.runIn(.no_console, env, args);
    }

    fn runIn(self: *Install, console: Console, env: []const [2][]const u8, args: []const []const u8) !Run {
        return self.start(console, .no_probe, env, args);
    }

    fn runProbing(self: *Install, env: []const [2][]const u8, args: []const []const u8) !Run {
        return self.start(.no_console, .probing, env, args);
    }

    fn start(self: *Install, console: Console, probing: Probing, env: []const [2][]const u8, args: []const []const u8) !Run {
        const a = self.arena_state.allocator();
        var map: std.process.Environ.Map = .init(a);
        for ([_][]const u8{ "PATH", "SystemRoot", "SYSTEMROOT", "TEMP", "TMP" }) |name| {
            if (std.c.getenv(try a.dupeZ(u8, name))) |value| try map.put(name, std.mem.span(value));
        }
        const home = try std.fs.path.join(a, &.{ self.root, "home" });
        try map.put("HOME", home);
        try map.put("USERPROFILE", home);
        try map.put(if (probing == .no_probe) "METACODES_NO_PROBE" else "METACODES_NO_UPDATE_CHECK", "1");
        try map.put("METACODES_KG_AUTOSTART", "0");
        try map.put("METACODES_JEV_URL", "off");
        try map.put("METACODES_TUI_STUB_LOG", self.log);
        for (env) |pair| try map.put(pair[0], pair[1]);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, try std.fs.path.join(a, &.{ self.root, "bin", ZIG }));
        if (self.pass_state_dir) try argv.appendSlice(a, &.{ "--state-dir", try std.fs.path.join(a, &.{ self.root, "state" }) });
        try argv.appendSlice(a, args);
        const result = try std.process.run(a, testing.io, .{
            .argv = argv.items,
            .environ_map = &map,
            .cwd = .{ .path = self.root },
            .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } },
            .create_no_window = console == .no_console,
        });
        const code: u8 = switch (result.term) {
            .exited => |code| code,
            else => return error.TestUnexpectedResult,
        };
        return .{ .code = code, .stdout = result.stdout, .stderr = result.stderr };
    }

    fn handedOver(self: *Install) []const u8 {
        return std.Io.Dir.cwd().readFileAlloc(testing.io, self.log, self.arena_state.allocator(), .limited(1 << 20)) catch "";
    }

    fn statePath(self: *Install) []const u8 {
        return std.fs.path.join(self.arena_state.allocator(), &.{ self.root, "state" }) catch unreachable;
    }
};

fn expectHandedOverOnce(install: *Install, args: []const u8) !void {
    const a = install.arena_state.allocator();
    const want = try std.fmt.allocPrint(a, "invoked=metacodes tui=- [--state-dir] [{s}] {s}\n", .{ install.statePath(), args });
    try testing.expectEqualStrings(want, install.handedOver());
}

test "an interactive start hands the TUI the arguments as given, with the command the user ran" {
    var install: Install = undefined;
    try install.init(.stub);
    defer install.deinit();
    const out = try install.run(&.{.{ "METACODES_TUI_STUB_EXIT", "7" }}, &.{ "--no-stall-gate", "--model", "two words" });
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.code, out.stdout, out.stderr });
    try testing.expectEqual(@as(u8, 7), out.code);
    try expectHandedOverOnce(&install, "[--no-stall-gate] [--model] [two words]");
}

fn expectRefused(out: Run, want: []const u8) !void {
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.code, out.stdout, out.stderr });
    try testing.expectEqual(@as(u8, 2), out.code);
    try testing.expectEqualStrings("", out.stdout);
    try testing.expectEqualStrings(want, out.stderr);
}

test "--zig-tui and METACODES_TUI=zig stop the start with exit 2 and say what to drop" {
    var install: Install = undefined;
    try install.init(.stub);
    defer install.deinit();
    const flag_removed = "error: --zig-tui was removed along with the built-in interface; metacodes-tui is the terminal interface now\nFix: drop --zig-tui\n";
    try expectRefused(try install.run(&.{.{ "METACODES_TUI_STUB_EXIT", "7" }}, &.{ "--no-stall-gate", "--zig-tui", "--provider", "nobody" }), flag_removed);
    try expectRefused(try install.run(&.{.{ "METACODES_TUI_STUB_EXIT", "7" }}, &.{ "-p", "hi", "--zig-tui" }), flag_removed);
    const variable_removed = "error: METACODES_TUI=zig chose the built-in interface, which was removed; metacodes-tui is the terminal interface now\nFix: unset METACODES_TUI\n";
    try expectRefused(try install.run(&.{ .{ "METACODES_TUI_STUB_EXIT", "7" }, .{ "METACODES_TUI", "zig" } }, &.{ "--no-stall-gate", "--provider", "nobody" }), variable_removed);
    try expectRefused(try install.run(&.{ .{ "METACODES_TUI_STUB_EXIT", "7" }, .{ "METACODES_TUI", " Zig " } }, &.{}), variable_removed);
    try testing.expectEqualStrings("", install.handedOver());
}

test "a missing TUI stops an interactive start with exit 2 and says where it belongs" {
    var install: Install = undefined;
    try install.init(.missing);
    defer install.deinit();
    const out = try install.run(&.{}, &.{ "--no-stall-gate", "--provider", "nobody" });
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.code, out.stdout, out.stderr });
    const a = install.arena_state.allocator();
    const bin = try std.fs.path.join(a, &.{ install.root, "bin" });
    const want = try std.fmt.allocPrint(a, "error: an interactive session runs in {s}, which is missing\nFix: reinstall so that {s} from the same release sits next to {s}; in a source checkout, scripts/install.sh --dev builds it. -p/--print runs a headless session without it\n", .{
        try std.fs.path.join(a, &.{ bin, TUI }),
        TUI,
        try std.fs.path.join(a, &.{ bin, ZIG }),
    });
    try expectRefused(out, want);
}

test "a TUI that cannot start stops the start with exit 2 and names it" {
    var install: Install = undefined;
    try install.init(.unrunnable);
    defer install.deinit();
    const out = try install.run(&.{}, &.{ "--no-stall-gate", "--provider", "nobody" });
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.code, out.stdout, out.stderr });
    try testing.expectEqual(@as(u8, 2), out.code);
    const a = install.arena_state.allocator();
    const tui = try std.fs.path.join(a, &.{ install.root, "bin", TUI });
    try testing.expect(std.mem.startsWith(u8, out.stderr, try std.fmt.allocPrint(a, "error: cannot start {s}: ", .{tui})));
    try testing.expect(std.mem.endsWith(u8, out.stderr, "\nFix: reinstall metacodes from the release built for this machine. -p/--print runs a headless session without it\n"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.stderr, "\n"));
}

test "a key passed on METACODES_API_KEY_FD no longer keeps the session out of the TUI" {
    var install: Install = undefined;
    try install.init(.stub);
    defer install.deinit();
    const out = try install.run(&.{ .{ "METACODES_TUI_STUB_EXIT", "7" }, .{ "METACODES_API_KEY_FD", "3" } }, &.{ "--provider", "nobody" });
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.code, out.stdout, out.stderr });
    try testing.expectEqual(@as(u8, 7), out.code);
    try expectHandedOverOnce(&install, "[--provider] [nobody]");
}

fn expectSessionsRootHandedOver(install: *Install, want: []const u8) !void {
    const log = install.handedOver();
    errdefer std.debug.print("the TUI logged:\n{s}\n", .{log});
    const needle = try std.fmt.allocPrint(install.arena_state.allocator(), " sessions_root={s} ", .{want});
    try testing.expect(std.mem.indexOf(u8, log, needle) != null);
}

test "the TUI is handed the state root in METACODES_TUI_SESSIONS_ROOT when the startup falls back from an unwritable shared sessions root" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var install: Install = undefined;
    try install.init(.stub);
    defer install.deinit();
    install.pass_state_dir = false;
    try install.tmp.dir.createDirPath(testing.io, "home/.metacodes");
    try install.tmp.dir.createDirPath(testing.io, "home/.metask/sessions");
    const a = install.arena_state.allocator();
    const shared = try a.dupeZ(u8, try std.fs.path.join(a, &.{ install.root, "home", ".metask", "sessions" }));
    try testing.expectEqual(@as(c_int, 0), pfs.chmod(shared.ptr, 0o500));
    defer _ = pfs.chmod(shared.ptr, 0o700);
    const out = try install.run(&.{ .{ "METACODES_TUI_STUB_EXIT", "7" }, .{ "METACODES_TUI_STUB_SESSIONS_ROOT", "1" } }, &.{"--no-stall-gate"});
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.code, out.stdout, out.stderr });
    try testing.expectEqual(@as(u8, 7), out.code);
    try expectSessionsRootHandedOver(&install, try std.fs.path.join(a, &.{ install.root, "home", ".metacodes" }));
}

test "METACODES_TUI_SESSIONS_ROOT left in the environment is removed when the startup did not choose the sessions root" {
    var install: Install = undefined;
    try install.init(.stub);
    defer install.deinit();
    const out = try install.run(&.{
        .{ "METACODES_TUI_STUB_EXIT", "7" },
        .{ "METACODES_TUI_STUB_SESSIONS_ROOT", "1" },
        .{ "METACODES_TUI_SESSIONS_ROOT", "left-over" },
    }, &.{"--no-stall-gate"});
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.code, out.stdout, out.stderr });
    try testing.expectEqual(@as(u8, 7), out.code);
    try expectSessionsRootHandedOver(&install, "-");
}

test "the TUI is told when the settings turn on a sandbox it does not use" {
    for ([_]struct { settings: []const u8, told: []const u8 }{
        .{ .settings = "{\"sandbox\":{\"enabled\":true}}", .told = "1" },
        .{ .settings = "{\"sandbox\":{\"enabled\":true,\"failIfUnavailable\":true}}", .told = "1" },
        .{ .settings = "{\"sandbox\":{\"enabled\":false}}", .told = "-" },
        .{ .settings = "{}", .told = "-" },
    }) |case| {
        var install: Install = undefined;
        try install.init(.stub);
        defer install.deinit();
        try install.tmp.dir.createDirPath(testing.io, "home/.claude");
        try install.tmp.dir.writeFile(testing.io, .{ .sub_path = "home/.claude/settings.json", .data = case.settings });
        const out = try install.run(&.{
            .{ "METACODES_TUI_STUB_EXIT", "7" },
            .{ "METACODES_TUI_STUB_SANDBOX", "1" },
            .{ "METACODES_TUI_SANDBOX_UNUSED", "left-over" },
        }, &.{"--no-stall-gate"});
        errdefer std.debug.print("{s}: exit {d}\nstderr:\n{s}\n{s}\n", .{ case.settings, out.code, out.stderr, install.handedOver() });
        try testing.expectEqual(@as(u8, 7), out.code);
        const needle = try std.fmt.allocPrint(install.arena_state.allocator(), " sandbox_unused={s} ", .{case.told});
        try testing.expect(std.mem.indexOf(u8, install.handedOver(), needle) != null);
    }
}

fn expectNewlineHandedOver(install: *Install, want: []const u8) !void {
    const log = install.handedOver();
    errdefer std.debug.print("the TUI logged:\n{s}\n", .{log});
    const line = std.mem.trimEnd(u8, log[if (std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, log, "\n"), '\n')) |at| at + 1 else 0..], "\n");
    const marker = " newline=";
    const at = std.mem.indexOf(u8, line, marker) orelse return error.TestUnexpectedResult;
    const rest = line[at + marker.len ..];
    try testing.expectEqualStrings(want, rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len]);
}

fn expectOneLine(want: []const u8, stdout: []const u8) !void {
    errdefer std.debug.print("stdout: {f}\n", .{std.zig.fmtString(stdout)});
    try testing.expect(std.mem.endsWith(u8, stdout, "\n"));
    const line = stdout[0 .. stdout.len - 1];
    try testing.expectEqualStrings(want, if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line);
}

fn newlineStub(install: *Install, terminal: []const [2][]const u8) ![]const [2][]const u8 {
    const a = install.arena_state.allocator();
    var env: std.ArrayList([2][]const u8) = .empty;
    try env.appendSlice(a, &.{
        .{ "METACODES_TUI_STUB_EXIT", "7" },
        .{ "METACODES_TUI_STUB_NEWLINE", "1" },
        .{ "METACODES_TUI_NEWLINE", "shift-enter" },
        .{ "PATH", try std.fs.path.join(a, &.{ install.root, "bin" }) },
        .{ "VSCODE_APPDATA", try std.fs.path.join(a, &.{ install.root, "appdata" }) },
    });
    try env.appendSlice(a, terminal);
    return env.items;
}

test "the TUI is handed the newline key in METACODES_TUI_NEWLINE: backslash when nothing may be looked up, whatever the variable held" {
    var install: Install = undefined;
    try install.init(.stub);
    defer install.deinit();
    const out = try install.run(try newlineStub(&install, &.{.{ "TERM_PROGRAM", "Hyper" }}), &.{"--no-stall-gate"});
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.code, out.stdout, out.stderr });
    try testing.expectEqual(@as(u8, 7), out.code);
    try expectNewlineHandedOver(&install, "backslash");
}

test "the TUI is handed what the terminal's settings give: a VS Code binding made by terminal-setup turns it to shift-enter" {
    var install: Install = undefined;
    try install.init(.stub);
    defer install.deinit();
    try install.tmp.dir.createDirPath(testing.io, "appdata/Code/User");
    const vscode = try newlineStub(&install, &.{.{ "TERM_PROGRAM", "vscode" }});
    const unbound = if (builtin.os.tag == .macos) "ctrl-j:setup-available" else "backslash:setup-available";

    const before = try install.runProbing(vscode, &.{"--no-stall-gate"});
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ before.code, before.stdout, before.stderr });
    try testing.expectEqual(@as(u8, 7), before.code);
    try expectNewlineHandedOver(&install, unbound);

    const setup = try install.runProbing(vscode, &.{"terminal-setup"});
    errdefer std.debug.print("terminal-setup exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ setup.code, setup.stdout, setup.stderr });
    try testing.expectEqual(@as(u8, 0), setup.code);
    try expectOneLine("shift-enter", (try install.runProbing(vscode, &.{ "terminal-setup", "--newline-state" })).stdout);

    const after = try install.runProbing(vscode, &.{"--no-stall-gate"});
    try testing.expectEqual(@as(u8, 7), after.code);
    try expectNewlineHandedOver(&install, "shift-enter");

    const undo = try install.runProbing(vscode, &.{ "terminal-setup", "--restore" });
    try testing.expectEqual(@as(u8, 0), undo.code);
    try expectOneLine(unbound, (try install.runProbing(vscode, &.{ "terminal-setup", "--newline-state" })).stdout);
}

fn expectAnswer(install: *Install, host: []const u8, answer: []const u8, asked: u32) !void {
    const a = install.arena_state.allocator();
    const bytes = try install.tmp.dir.readFileAlloc(testing.io, "state/terminal-setup/offer.json", a, .limited(1 << 16));
    errdefer std.debug.print("offer.json:\n{s}\n", .{bytes});
    const Entry = struct { answer: []const u8, asked: u32, version: []const u8 };
    const Record = struct { schema: u32, hosts: std.json.ArrayHashMap(Entry) };
    const record = try std.json.parseFromSliceLeaky(Record, a, bytes, .{});
    const entry = record.hosts.map.get(host) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(answer, entry.answer);
    try testing.expectEqual(asked, entry.asked);
    try testing.expect(entry.version.len > 0);
}

test "a start that is not at a terminal is handed over without the setup question, and terminal-setup by hand settles it" {
    var install: Install = undefined;
    try install.init(.stub);
    defer install.deinit();
    try install.tmp.dir.createDirPath(testing.io, "appdata/Code/User");
    const vscode = try newlineStub(&install, &.{.{ "TERM_PROGRAM", "vscode" }});
    const unbound = if (builtin.os.tag == .macos) "ctrl-j:setup-available" else "backslash:setup-available";

    const piped = try install.runProbing(vscode, &.{"--no-stall-gate"});
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ piped.code, piped.stdout, piped.stderr });
    try testing.expectEqual(@as(u8, 7), piped.code);
    try testing.expectEqualStrings("", piped.stdout);
    try testing.expectEqualStrings("", piped.stderr);
    try expectNewlineHandedOver(&install, unbound);
    try testing.expectError(error.FileNotFound, install.tmp.dir.access(testing.io, "state/terminal-setup", .{}));
    try testing.expectError(error.FileNotFound, install.tmp.dir.access(testing.io, "appdata/Code/User/keybindings.json", .{}));

    const by_hand = try install.runProbing(vscode, &.{"terminal-setup"});
    errdefer std.debug.print("terminal-setup exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ by_hand.code, by_hand.stdout, by_hand.stderr });
    try testing.expectEqual(@as(u8, 0), by_hand.code);
    try expectAnswer(&install, "vscode:code", "yes", 0);

    const status = try install.runProbing(vscode, &.{ "terminal-setup", "--dry-run" });
    try testing.expectEqual(@as(u8, 0), status.code);
    try testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, status.stdout, "\r\n"), "Startup question: answered, not asked again. To be asked again: metacodes terminal-setup --ask-again"));

    const undo = try install.runProbing(vscode, &.{ "terminal-setup", "--restore" });
    try testing.expectEqual(@as(u8, 0), undo.code);
    try expectAnswer(&install, "vscode:code", "never", 0);

    const elsewhere = try install.runProbing(vscode, &.{ "terminal-setup", "--restore", "--terminal", "cursor" });
    try testing.expectEqual(@as(u8, 1), elsewhere.code);
    try expectAnswer(&install, "vscode:cursor", "never", 0);
    try expectAnswer(&install, "vscode:code", "never", 0);
}

test "the TUI is handed ctrl-j in a terminal with no setup, and the reason inside tmux" {
    var install: Install = undefined;
    try install.init(.stub);
    defer install.deinit();
    const elsewhere = try install.runProbing(try newlineStub(&install, &.{ .{ "TERM_PROGRAM", "Hyper" }, .{ "TERM", "xterm-256color" } }), &.{"--no-stall-gate"});
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ elsewhere.code, elsewhere.stdout, elsewhere.stderr });
    try testing.expectEqual(@as(u8, 7), elsewhere.code);
    try expectNewlineHandedOver(&install, "ctrl-j");

    const tmux = try install.runProbing(try newlineStub(&install, &.{ .{ "TERM_PROGRAM", "vscode" }, .{ "TMUX", "/tmp/tmux-0/default,1,0" }, .{ "TERM", "tmux-256color" } }), &.{"--no-stall-gate"});
    try testing.expectEqual(@as(u8, 7), tmux.code);
    try expectNewlineHandedOver(&install, "ctrl-j:tmux");
}

test "terminal-setup --ask-again removes the recorded answers and says when there are none" {
    var install: Install = undefined;
    try install.init(.stub);
    defer install.deinit();
    try install.tmp.dir.createDirPath(testing.io, "state/terminal-setup");
    try install.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/terminal-setup/offer.json", .data = "{\"schema\": 1, \"hosts\": {\"apple-terminal\": {\"answer\": \"never\", \"asked\": 1, \"version\": \"0.18.2\"}}}" });
    try install.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/terminal-setup/installed.json", .data = "{\"schema\": 1}" });

    const first = try install.run(&.{}, &.{ "terminal-setup", "--ask-again" });
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ first.code, first.stdout, first.stderr });
    try testing.expectEqual(@as(u8, 0), first.code);
    try testing.expect(std.mem.startsWith(u8, first.stdout, "Forgotten: "));
    try testing.expectError(error.FileNotFound, install.tmp.dir.access(testing.io, "state/terminal-setup/offer.json", .{}));
    try install.tmp.dir.access(testing.io, "state/terminal-setup/installed.json", .{});

    const second = try install.run(&.{}, &.{ "terminal-setup", "--ask-again" });
    try testing.expectEqual(@as(u8, 0), second.code);
    try testing.expect(std.mem.startsWith(u8, second.stdout, "No answer "));

    const both = try install.run(&.{}, &.{ "terminal-setup", "--ask-again", "--newline-state" });
    try testing.expectEqual(@as(u8, 2), both.code);
    try testing.expect(std.mem.startsWith(u8, both.stderr, "error: --ask-again takes no other argument\n"));
}

extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) c_uint;
extern "kernel32" fn SetConsoleOutputCP(code_page: c_uint) callconv(.winapi) c_int;

test "the TUI gets the console with the code page the user had, and it is still that code page afterwards" {
    if (!is_windows) return error.SkipZigTest;
    var console = try @import("platform").test_support.PrivateConsole.begin();
    defer console.end();
    const users = 850;
    try testing.expect(SetConsoleOutputCP(users) != 0);
    var install: Install = undefined;
    try install.init(.stub);
    defer install.deinit();
    const out = try install.runIn(.this_console, &.{ .{ "METACODES_TUI_STUB_EXIT", "7" }, .{ "METACODES_TUI_STUB_CP", "1" } }, &.{"--no-stall-gate"});
    errdefer std.debug.print("exit {d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ out.code, out.stdout, out.stderr });
    try testing.expectEqual(@as(u8, 7), out.code);
    const a = install.arena_state.allocator();
    const want = try std.fmt.allocPrint(a, "invoked=metacodes tui=- cp={d} [--state-dir] [{s}] [--no-stall-gate]\n", .{ users, install.statePath() });
    try testing.expectEqualStrings(want, install.handedOver());
    try testing.expectEqual(@as(c_uint, users), GetConsoleOutputCP());
}

test "rejected flags fail with exit 2 before handing over to metacodes-tui" {
    var install: Install = undefined;
    try install.init(.stub);
    defer install.deinit();
    const cases = [_]struct { args: []const []const u8, needle: []const u8 }{
        .{ .args = &.{"--no-lsp"}, .needle = "--no-lsp requires -p/--print (headless mode)" },
        .{ .args = &.{"--json"}, .needle = "--json requires -p/--print" },
        .{ .args = &.{"--teammate"}, .needle = "unknown flag '--teammate'" },
        .{ .args = &.{ "--parallel-tool-calls", "maybe" }, .needle = "invalid value 'maybe' for --parallel-tool-calls" },
        .{ .args = &.{"-p"}, .needle = "missing value for -p" },
        .{ .args = &.{"--harnessmm"}, .needle = "error: --harnessmm is not taken by an interactive session; pass -p/--print to run headless (use --help to list supported flags)\n" },
        .{ .args = &.{ "--plugin-dir", "plugins" }, .needle = "error: --plugin-dir is not taken by an interactive session; pass -p/--print to run headless" },
        .{ .args = &.{ "--record", "cassettes" }, .needle = "error: --record is not taken by an interactive session; pass -p/--print to run headless" },
        .{ .args = &.{ "--team-name", "crew" }, .needle = "error: --team-name is only for a teammate process, which --agent-name starts" },
    };
    for (cases) |c| {
        const out = try install.run(&.{.{ "METACODES_TUI_STUB_EXIT", "7" }}, c.args);
        errdefer std.debug.print("args={s} exit={d}\nstdout:\n{s}\nstderr:\n{s}\n", .{ c.args[0], out.code, out.stdout, out.stderr });
        try testing.expectEqual(@as(u8, 2), out.code);
        try testing.expect(std.mem.indexOf(u8, out.stderr, c.needle) != null);
        try testing.expectEqualStrings("", install.handedOver());
    }
}
