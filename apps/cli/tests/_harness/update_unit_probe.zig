//! update_unit_probe —— the executable of a fixture release unit for the
//! `metacodes update` component tests (`zig-out/bin/update_unit_probe`).
//!
//! The tests copy it to `<unit>/bin/metacodes[.exe]` of a fixture release and
//! let `update` run it the way it runs a real unit:
//!   - `install --help` prints the option names of the installer contract
//!     (doc/UPDATE_DESIGN.md §4), or `METACODES_UPDATE_PROBE_HELP` instead;
//!   - `--help` names the `update` command;
//!   - `install …` runs the real installer (apps/cli/src/app/install.zig) from the unit
//!     around this executable, without the `doctor --strict` self check, unless
//!     `METACODES_UPDATE_PROBE_EXIT` asks for a failure exit first, which it
//!     reports on stderr, and all it printed on stderr when it succeeds, as
//!     the real one does; `METACODES_UPDATE_PROBE_HOME` is its home directory;
//!   - `kgd` stands for this install's TinyKG service: it starts the prefix's
//!     `vendor/tinykg/tinykgd wait-stdin` on a pipe and waits, and
//!     `wait-stdin` exits when its stdin closes, as tinykgd does when its
//!     supervisor goes away;
//!   - a call as `curl` (its first argument is `-q`) exits with
//!     `METACODES_UPDATE_PROBE_CURL_EXIT` when that is set;
//!   - `kg install` prints what the real one prints and exits with
//!     `METACODES_UPDATE_PROBE_KG_EXIT` when that is set;
//!   - `lean status --json` reports the prefix's Lean kernel against
//!     `METACODES_UPDATE_PROBE_LEAN_SHA256` (auto_download false when
//!     `METACODES_UPDATE_PROBE_LEAN_AUTO` is `false`, active_rules true when
//!     `METACODES_UPDATE_PROBE_LEAN_ACTIVE_RULES` is `true`), and `lean install`
//!     fetches `<METACODES_LEAN_KERNEL_BASE>/lean/kernel` from the loopback
//!     mirror into the prefix, failing as the real one does when it cannot;
//!   - anything else (`kg install` without that variable, …) exits 0.
//! Every invocation is appended to `METACODES_UPDATE_PROBE_LOG` as one line:
//! the arguments after argv[0], tab-separated.
const std = @import("std");
const platform = @import("platform");
const root = @import("install_root");
const install = root.install;

const contract_help =
    \\usage: metacodes install --prefix <dir> [--state-dir <dir>] [--sdk <agentcore-bundle-dir> | --no-sdk]
    \\                         [--upgrade] [--allow-downgrade] [--force]
    \\                         [--release-base <url> | --checkout <dir>] [--skip-lean]
    \\                         [--no-alias] [--no-path] [--ensure-path]
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    var args_it = try std.process.Args.iterateAllocator(init.minimal.args, arena);
    defer args_it.deinit();
    _ = args_it.next();
    var args: std.ArrayList([]const u8) = .empty;
    while (args_it.next()) |arg| try args.append(arena, try arena.dupe(u8, arg));

    if (init.environ_map.get("METACODES_UPDATE_PROBE_LOG")) |log_path| {
        var line: std.ArrayList(u8) = .empty;
        for (args.items, 0..) |arg, i| {
            if (i > 0) try line.append(arena, '\t');
            try line.appendSlice(arena, arg);
        }
        try line.append(arena, '\n');
        // Opened with read access as well: on Windows `stat` needs it (a
        // write-only handle has no FILE_READ_ATTRIBUTES, and the query is
        // refused with AccessDenied).
        var file = try std.Io.Dir.cwd().createFile(init.io, log_path, .{ .read = true, .truncate = false });
        defer file.close(init.io);
        const end = (try file.stat(init.io)).size;
        try file.writePositionalAll(init.io, line.items, end);
    }

    const a = args.items;
    if (a.len == 2 and std.mem.eql(u8, a[0], "install") and std.mem.eql(u8, a[1], "--help")) {
        try writeStdout(init.io, init.environ_map.get("METACODES_UPDATE_PROBE_HELP") orelse contract_help);
        return 0;
    }
    if (a.len == 1 and std.mem.eql(u8, a[0], "--help")) {
        try writeStdout(init.io, "  update [--check] [--version X.Y.Z]\n");
        return 0;
    }
    if (a.len == 1 and std.mem.eql(u8, a[0], "wait-stdin")) {
        waitForStdin(init.io);
        return 0;
    }
    if (a.len == 1 and std.mem.eql(u8, a[0], "kgd")) {
        var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        const exe = platform.paths.selfExeRealPath(&exe_buf) orelse return error.NoSelfPath;
        const prefix = root.state_root.prefixOf(exe) orelse return error.NotInAUnit;
        const daemon = try std.fs.path.join(arena, &.{ prefix, "vendor", "tinykg", if (@import("builtin").os.tag == .windows) "tinykgd.exe" else "tinykgd" });
        var child = try std.process.spawn(init.io, .{ .argv = &.{ daemon, "wait-stdin" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
        defer child.kill(init.io);
        waitForStdin(init.io);
        return 0;
    }
    if (a.len > 0 and std.mem.eql(u8, a[0], "-q")) {
        if (init.environ_map.get("METACODES_UPDATE_PROBE_CURL_EXIT")) |code| return std.fmt.parseInt(u8, code, 10) catch 1;
    }
    if (a.len == 2 and std.mem.eql(u8, a[0], "kg") and std.mem.eql(u8, a[1], "install")) {
        if (init.environ_map.get("METACODES_UPDATE_PROBE_KG_EXIT")) |code| {
            try writeStdout(init.io, "TinyKG configured.\n  store:   /probe/kg/store\nStart it with: metacodes kgd\n");
            std.debug.print("kg install diagnostic\n", .{});
            return std.fmt.parseInt(u8, code, 10) catch 1;
        }
    }
    if (a.len >= 2 and std.mem.eql(u8, a[0], "lean")) return lean(init, arena, a[1..]);
    if (a.len == 0 or !std.mem.eql(u8, a[0], "install")) return 0;
    if (init.environ_map.get("METACODES_UPDATE_PROBE_EXIT")) |code| {
        std.debug.print("error: install failed (ProbeExit)\n", .{});
        return std.fmt.parseInt(u8, code, 10) catch 1;
    }

    var options: install.Options = .{ .prefix = "", .self_check = false };
    var i: usize = 1;
    while (i < a.len) : (i += 1) {
        const arg = a[i];
        if (std.mem.eql(u8, arg, "--upgrade")) {
            options.upgrade = true;
        } else if (std.mem.eql(u8, arg, "--allow-downgrade")) {
            options.allow_downgrade = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            options.verbose = true;
        } else if (std.mem.eql(u8, arg, "--no-sdk")) {
            options.sdk = .drop;
        } else if (std.mem.eql(u8, arg, "--skip-lean")) {
            options.skip_lean = true;
        } else if (std.mem.eql(u8, arg, "--no-alias")) {
            options.no_alias = true;
        } else if (std.mem.eql(u8, arg, "--no-path")) {
            options.no_path = true;
        } else if (std.mem.eql(u8, arg, "--ensure-path")) {
            options.ensure_user_path = true;
        } else if (i + 1 < a.len and std.mem.eql(u8, arg, "--prefix")) {
            i += 1;
            options.prefix = a[i];
        } else if (i + 1 < a.len and std.mem.eql(u8, arg, "--sdk")) {
            i += 1;
            options.sdk = .{ .install = a[i] };
        } else if (i + 1 < a.len and std.mem.eql(u8, arg, "--release-base")) {
            i += 1;
            options.update_source = .{ .set = try root.release_source.parseBase(arena, a[i]) };
        } else if (i + 1 < a.len and std.mem.eql(u8, arg, "--checkout")) {
            i += 1;
            options.update_source = .{ .set = try root.release_source.parseCheckout(arena, a[i]) };
        } else {
            std.debug.print("update_unit_probe: unknown install argument {s}\n", .{arg});
            return 2;
        }
    }
    options.home = init.environ_map.get("METACODES_UPDATE_PROBE_HOME");
    options.metacode_data_dir = init.environ_map.get("METACODES_UPDATE_PROBE_METACODE_DATA_DIR");
    options.path_env = init.environ_map.get("METACODES_UPDATE_PROBE_PATH");
    options.launcher_env = init.environ_map.get("METACODES_UPDATE_PROBE_LAUNCHER");
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = platform.paths.selfExeRealPath(&exe_buf) orelse return error.NoSelfPath;
    const unit = root.state_root.prefixOf(exe) orelse return error.NotInAUnit;
    var log: std.Io.Writer.Allocating = .init(arena);
    _ = install.run(arena, init.io, unit, options, &log.writer) catch |err| {
        std.debug.print("{s}update_unit_probe: install failed: {s}\n", .{ log.written(), @errorName(err) });
        return 1;
    };
    std.debug.print("{s}", .{log.written()});
    return 0;
}

fn waitForStdin(io: std.Io) void {
    var buf: [256]u8 = undefined;
    var reader = std.Io.File.stdin().reader(io, &buf);
    _ = reader.interface.discardRemaining() catch {};
}

fn writeStdout(io: std.Io, bytes: []const u8) !void {
    var buf: [1024]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io, &buf);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

const lean_kernel_name = if (@import("builtin").os.tag == .windows) "metacodes-lean-kernel.exe" else "metacodes-lean-kernel";

fn lean(init: std.process.Init, arena: std.mem.Allocator, args: []const []const u8) !u8 {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = platform.paths.selfExeRealPath(&exe_buf) orelse return error.NoSelfPath;
    const prefix = root.state_root.prefixOf(exe) orelse return error.NotInAUnit;
    const kernel = try std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes", lean_kernel_name });
    const pin = init.environ_map.get("METACODES_UPDATE_PROBE_LEAN_SHA256") orelse "";
    if (std.mem.eql(u8, args[0], "status")) {
        const state: []const u8 = if (std.Io.Dir.cwd().readFileAlloc(init.io, kernel, arena, .limited(1 << 20))) |bytes| blk: {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
            break :blk if (std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), pin)) "installed_ok" else "digest_mismatch";
        } else |_| "not_installed";
        const auto = !std.mem.eql(u8, init.environ_map.get("METACODES_UPDATE_PROBE_LEAN_AUTO") orelse "true", "false");
        const active = std.mem.eql(u8, init.environ_map.get("METACODES_UPDATE_PROBE_LEAN_ACTIVE_RULES") orelse "false", "true");
        try writeStdout(init.io, try std.fmt.allocPrint(arena, "{{\"state\":\"{s}\",\"source\":\"prefix\",\"auto_download\":{s},\"active_rules\":{s}}}\n", .{ state, if (auto) "true" else "false", if (active) "true" else "false" }));
        return 0;
    }
    if (!std.mem.eql(u8, args[0], "install")) return 2;
    const base = init.environ_map.get("METACODES_LEAN_KERNEL_BASE") orelse {
        std.debug.print("error: lean install failed (ConnectFailed): no Lean download base\n", .{});
        return 1;
    };
    const body = fetchLoopback(arena, base, "/lean/kernel") catch |err| {
        std.debug.print("error: lean install failed ({s}): Lean component installation failed; retry or run metacodes lean install --from <path>\n", .{@errorName(err)});
        return 1;
    };
    try std.Io.Dir.cwd().createDirPath(init.io, std.fs.path.dirname(kernel).?);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = kernel, .data = body });
    return 0;
}

fn fetchLoopback(arena: std.mem.Allocator, base: []const u8, suffix: []const u8) ![]const u8 {
    const host = "http://127.0.0.1:";
    if (!std.mem.startsWith(u8, base, host)) return error.InvalidUrl;
    const rest = base[host.len..];
    const port_end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const port = try std.fmt.parseInt(u16, rest[0..port_end], 10);
    const net = platform.net;
    const sock = try net.connectLoopback(port);
    defer net.closeSocket(sock);
    const request = try std.fmt.allocPrint(arena, "GET {s}{s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", .{ rest[port_end..], suffix });
    var sent: usize = 0;
    while (sent < request.len) {
        const n = net.send(sock, request[sent..]);
        if (n <= 0) return error.TransferFailed;
        sent += @intCast(n);
    }
    var response: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = net.recv(sock, &buf);
        if (n <= 0) break;
        try response.appendSlice(arena, buf[0..@intCast(n)]);
    }
    if (!std.mem.startsWith(u8, response.items, "HTTP/1.1 200")) return error.MissingOnMirror;
    const head_end = std.mem.indexOf(u8, response.items, "\r\n\r\n") orelse return error.TransferFailed;
    return response.items[head_end + 4 ..];
}
