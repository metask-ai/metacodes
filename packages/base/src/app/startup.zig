const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const state_root = @import("../util/state_root.zig");
const toolchain = @import("../util/toolchain.zig");

/// `unexpected_error_tracing`: Debug builds of Zig 0.16.0 print
/// `error.Unexpected NTSTATUS=…` and a stack trace to stderr for every status
/// the Windows network layer does not map. Esc aborts the reply's socket
/// (CONNECTION_ABORTED on the next read) and the trace landed on top of the
/// TUI (#221). The error itself still propagates and is logged where it is
/// handled; only the unconditional print goes. A test binary's root is the
/// test runner, so the evidence is the TTY case
/// `test_refused_endpoint_retries_without_system_error_noise`.
///
/// `signal_stack_size`: std gives every thread a 256 KiB alternate signal
/// stack, a `threadlocal` array that only std's segfault handler runs on, and
/// std installs that handler only in builds with runtime safety. glibc zeroes
/// a thread's whole static TLS block when it sets the thread up, so in the
/// ReleaseSmall binary the unused stack was 256 KiB of RSS in every thread,
/// the main one included (the idle red line of
/// doc/PERF_MEMORY_PRINCIPLES.md §2). Builds that install the handler keep it.
///
/// `allow_stack_tracing`: std defaults it to "built with debug info", and on it
/// links in about 100 KB of std.debug unwinding code. The ReleaseSmall executable never
/// traces. A stripped build already has it off, and is byte-identical with or
/// without this line. With `-Drelease-symbols` the executable links with DWARF
/// for the split symbol file, and this keeps its code within a few bytes of
/// the stripped build's (doc/RELEASE_RUNNER.md, "Debug symbols").
pub const std_options: std.Options = .{
    .unexpected_error_tracing = false,
    .signal_stack_size = if (std.debug.default_enable_segfault_handler) (std.Options{}).signal_stack_size else null,
    .allow_stack_tracing = !builtin.strip_debug_info and builtin.mode != .ReleaseSmall,
};

pub fn initializeProcess(argv: []const [:0]const u8, release_layout: ?bool, print_help: *const fn () void) void {
    platform.signal.ignoreBrokenPipe();
    platform.terminal.initConsoleUtf8();
    if (release_layout) |release| {
        toolchain.setLayout(if (release) .release else .development);
    }
    if (argv.len > 1 and (std.mem.eql(u8, argv[1], "--help") or std.mem.eql(u8, argv[1], "-h"))) {
        print_help();
        platform.terminal.exitProcess(0);
    }
}

pub fn restoreProcess() void {
    platform.terminal.restoreConsoleCp();
}

/// 可移植 argv 迭代器。POSIX:`iterate`(vector,零分配);Windows:`iterateAllocator`——
/// `std.process.Args.iterate` 在 Windows 是 @compileError(须 allocator 版解析 WTF-8 命令行)。
/// 返回迭代器的 deinit 在 POSIX 无操作、Windows 释放内部缓冲 → 调用方一律 `defer it.deinit()`。
pub fn argsIter(init: std.process.Init) std.process.Args.Iterator {
    if (builtin.os.tag == .windows) {
        return std.process.Args.iterateAllocator(init.minimal.args, init.gpa) catch |e|
            std.debug.panic("args init failed: {s}", .{@errorName(e)});
    }
    return std.process.Args.iterate(init.minimal.args);
}

pub const Directories = struct {
    consumed: usize = 0,
    state_dir: ?[]const u8 = null,
    sessions_dir: ?[]const u8 = null,

    pub fn parse(argv: []const [:0]const u8) Directories {
        var dirs: Directories = .{};
        var index: usize = 1;
        while (index < argv.len) {
            const arg = argv[index];
            const end = std.mem.indexOfScalar(u8, arg, '=') orelse arg.len;
            const flag = arg[0..end];
            const target = if (std.mem.eql(u8, flag, "--state-dir"))
                &dirs.state_dir
            else if (std.mem.eql(u8, flag, "--sessions-dir"))
                &dirs.sessions_dir
            else
                break;
            index += 1;
            const value = if (end < arg.len) arg[end + 1 ..] else blk: {
                if (index == argv.len) missingDirectory(flag);
                index += 1;
                break :blk argv[index - 1];
            };
            if (value.len == 0) missingDirectory(flag);
            target.* = value;
            dirs.consumed = index - 1;
        }
        return dirs;
    }

    pub fn apply(self: Directories) void {
        if (self.state_dir) |dir| applyDirectory(.state, dir);
        if (self.sessions_dir) |dir| applyDirectory(.sessions, dir);
    }

    pub fn applyRemaining(self: Directories, state: ?[]const u8, sessions: ?[]const u8) void {
        if (self.state_dir == null) if (state) |dir| applyDirectory(.state, dir);
        if (self.sessions_dir == null) if (sessions) |dir| applyDirectory(.sessions, dir);
    }
};

fn missingDirectory(flag: []const u8) noreturn {
    std.debug.print("error: {s} needs a directory (metacodes {s} <dir> [command ...])\n", .{ flag, flag });
    platform.terminal.exitProcess(2);
}

fn applyDirectory(kind: enum { state, sessions }, dir: []const u8) void {
    const flag = if (kind == .state) "--state-dir" else "--sessions-dir";
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    var join_buf: [std.fs.max_path_bytes]u8 = undefined;
    const absolute = if (std.fs.path.isAbsolute(dir)) dir else blk: {
        const cwd = platform.fs.getCwd(&cwd_buf) orelse {
            std.debug.print("error: {s} {s}: cannot read the current directory\n", .{ flag, dir });
            platform.terminal.exitProcess(2);
        };
        var fba = std.heap.FixedBufferAllocator.init(&join_buf);
        break :blk std.fs.path.join(fba.allocator(), &.{ cwd, dir }) catch {
            std.debug.print("error: {s} {s}: path too long\n", .{ flag, dir });
            platform.terminal.exitProcess(2);
        };
    };
    const result = switch (kind) {
        .state => state_root.setFlagOverride(absolute),
        .sessions => state_root.setSessionsFlagOverride(absolute),
    };
    result catch |err| {
        std.debug.print("error: {s} {s}: {s}\n", .{ flag, dir, @errorName(err) });
        platform.terminal.exitProcess(2);
    };
}

pub fn hostStateRoot() error{StateRootRejected}![]const u8 {
    const resolved = state_root.resolve() catch |err| {
        switch (err) {
            error.StateRootNotAbsolute => std.debug.print("error: the state root must be an absolute path (--state-dir / {s})\n", .{state_root.env_variable}),
            error.StateRootVerbatimUnsupported => std.debug.print("error: the state root (--state-dir / {s}) is a Windows verbatim path (\\\\?\\) with no plain drive-letter or UNC spelling of the same file within MAX_PATH\n", .{state_root.env_variable}),
            error.InstallManifestInvalid, error.InstallManifestUnreadable => std.debug.print(
                "error: this install's {s} is {s}; fix it, or override with --state-dir / {s}\n",
                .{ state_root.manifest_relative_path, if (err == error.InstallManifestInvalid) "invalid" else "unreadable", state_root.env_variable },
            ),
            error.NoStateRoot => return "",
            error.PathTooLong => std.debug.print("error: the state root path is too long\n", .{}),
        }
        return error.StateRootRejected;
    };
    return resolved.path;
}

pub fn hostSessionsRoot() error{StateRootRejected}![]const u8 {
    const resolved = state_root.resolveSessionsRoot() catch |err| {
        switch (err) {
            error.StateRootNotAbsolute => std.debug.print("error: the sessions root must be an absolute path (--sessions-dir / {s} / {s})\n", .{ state_root.sessions_env_variable, state_root.metask_env_variable }),
            error.StateRootVerbatimUnsupported => std.debug.print("error: the sessions root (--sessions-dir / {s} / {s}) is a Windows verbatim path (\\\\?\\) with no plain drive-letter or UNC spelling of the same file within MAX_PATH\n", .{ state_root.sessions_env_variable, state_root.metask_env_variable }),
            error.InstallManifestInvalid, error.InstallManifestUnreadable => std.debug.print(
                "error: this install's {s} is {s}; fix it, or override with --state-dir / {s}\n",
                .{ state_root.manifest_relative_path, if (err == error.InstallManifestInvalid) "invalid" else "unreadable", state_root.env_variable },
            ),
            error.NoStateRoot => return "",
            error.PathTooLong => std.debug.print("error: the sessions root path is too long\n", .{}),
        }
        return error.StateRootRejected;
    };
    return resolved.path;
}

const keys = @import("provider_keys.zig");

const session_host = @import("session_host.zig");

pub const Service = union(enum) {
    daemon: session_host.Session,
    multi: struct {
        pool: session_host.Pool,
        initial: usize,
        max_sessions: usize,
        uds_path: ?[]const u8,
    },
};

pub const SessionMode = enum { interactive, serve };

pub const KernelStart = struct {
    state_dir: []const u8,
    sessions_dir: []const u8,
    verbose: bool,
    quiet_stderr: bool,
    preview: Preview,
    session: ?struct {
        enable_teams: bool,
        progress_updates: bool,
    },
};

pub const Preview = struct {
    execute_code: bool = false,
    teamwork: bool = false,
    comment_guard: bool = false,
    background_watchdog: bool = false,
    monitor_events: bool = false,
    task_evidence: bool = false,
    task_verification: bool = false,
};

pub const Frontend = struct {
    printHelp: *const fn () void,
    printHelpAll: *const fn () void,
    host: union(enum) {
        terminal: Terminal,
        headless: struct {
            command: *const fn (std.process.Init, std.mem.Allocator, Directories) ?u8,
            unsupportedSession: *const fn (SessionMode) []const u8,
        },
    },

    pub const Terminal = struct {
        command: *const fn (std.process.Init, std.mem.Allocator, Directories, Commands) anyerror!?u8,
        offerUpdate: *const fn (std.process.Init, std.mem.Allocator, []const u8, ?[:0]const u8, ?[]const u8, bool) void,
        ctx: *anyopaque,
        startKernel: *const fn (KernelStart) void,
        interrupt: *const fn () void,
        beforeApp: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, allocator: std.mem.Allocator, state_root: []const u8, no_theme: bool, quiet_stderr: bool) void,
        afterApp: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, state_root: []const u8) void,
        abandon: *const fn (ctx: *anyopaque) void,
        host: *const fn (Service, @import("../util/http_surface.zig").Surface) anyerror!u8,
        interact: *const fn (ctx: *anyopaque, terminal: session_host.Terminal, gpa: std.mem.Allocator, resumed: ?session_host.ResumedConversation) anyerror!void,
    };
};

pub const Commands = struct {
    install: Installation,
    mcp: @import("mcp_probe.zig").Checker,
    provider_keys: *const fn (std.mem.Allocator, []const u8) keys.Reader,
    accounts: Accounts,
};

pub const Installation = struct {
    defaults: *const fn (std.mem.Allocator) anyerror!InstallDefaults,
    pending_setup: *const fn ([]const u8, []u8) ?LocalSetup,
    has_sign_in: *const fn (std.mem.Allocator, []const u8) bool,
};

pub const InstallDefaults = struct {
    models: []const u8,
    known_models: []const []const u8 = &.{},
    template: []const u8,
};

pub const LocalSetup = struct {
    path: []const u8,
    example: []const u8,
};

pub const Accounts = struct {
    login_config: *const fn (std.mem.Allocator, std.mem.Allocator, []const u8) anyerror!keys.LoginConfig,
    prepare_logout: *const fn (std.mem.Allocator, std.Io, []const u8, []const u8) ?[]const u8,
    finish_metask_logout: *const fn (std.mem.Allocator, []const u8, ?[]const u8, bool) keys.MetaskLogout,
    refresh_signed_in_models: *const fn (std.mem.Allocator, std.Io, []const u8, []const u8) anyerror!?usize,
    print_notices: *const fn (?[]const u8, ?[]const u8) void,
};

/// Write pipeable command output directly to stdout, without routing it through
/// stderr-oriented diagnostics or a buffered logger.
pub fn dumpWrite(bytes: []const u8) void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const n = platform.fs.write(1, bytes[pos..]);
        if (n <= 0) break;
        pos += @as(usize, @intCast(n));
    }
}
