const std = @import("std");
const launch = @import("metacodes-base").app.startup;
const platform_paths = @import("metacodes-internal").platform.paths;
const state_root_mod = @import("metacodes-internal").util.state_root;
const lean_config = @import("metacodes-internal").formal.lean_config;
const lean_installer = @import("metacodes-internal").formal.lean_installer;
const lean_trigger = @import("metacodes-internal").formal.lean_trigger;
const project_rule_activation = @import("metacodes-internal").core.project_rule_activation;
const version_mod = @import("metacodes-internal").version;
const build_options = @import("build_info");

pub const help =
    \\usage: metacodes lean <status|install|remove> [options]
    \\
    \\Commands:
    \\  status [--json]           Show Lean kernel installation status, path, digest, and source
    \\  install [--from <path>]   Download and verify the pinned Lean kernel, or install from a local path
    \\  remove                    Remove the installed Lean kernel without deleting projects/<hash>/project-rules
    \\
    \\Options for install:
    \\  --from <path>             Install from an unpacked directory or an archive matching this build's pin
    \\                            (.tar.xz on Linux/macOS, .zip on Windows, or .tar.gz when pinned).
    \\                            If a build pins only .tar.xz, pass that archive or an unpacked directory.
    \\
;

pub const Config = struct {
    prefix_dir: ?[]const u8 = null,
    state_root: []const u8,
    sessions_root: ?[]const u8 = null,
    legacy_root: ?[]const u8 = null,
    version: []const u8 = version_mod.semver,
    binary_sha256: ?[]const u8 = null,
    binary_bytes: ?u64 = null,
    archive: ?lean_installer.ArchivePin = null,
    alt_archive: ?lean_installer.ArchivePin = null,
    primary_base_override: ?[]const u8 = null,
    fallback_base_override: ?[]const u8 = null,
    use_env_overrides: bool = true,
    total_budget_ms: u64 = lean_installer.default_total_budget_ms,
    primary_budget_ms: u64 = lean_installer.default_primary_budget_ms,
    inject_fallback_path: bool = false,
    progress_write_fn: ?*const fn (?*anyopaque, []const u8) void = null,
    progress_write_ctx: ?*anyopaque = null,
    progress_interval_ms: ?u64 = null,
    progress_min_interval_ms: i64 = 1_000,
};

pub fn writePrintable(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b < 0x20 or b == 0x7f) {
            try w.writeAll("\u{FFFD}");
            i += 1;
            continue;
        }
        if (b == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] < 0xa0) {
            try w.writeAll("\u{FFFD}");
            i += 2;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(b) catch {
            try w.writeAll("\u{FFFD}");
            i += 1;
            continue;
        };
        if (len <= text.len - i and std.unicode.utf8ValidateSlice(text[i .. i + len])) {
            try w.writeAll(text[i .. i + len]);
            i += len;
        } else {
            try w.writeAll("\u{FFFD}");
            i += 1;
        }
    }
}

fn sanitizeOwned(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    writePrintable(&out.writer, text) catch return error.OutOfMemory;
    return out.written();
}

fn parseHex64(raw: ?[]const u8) ?[64]u8 {
    const text = raw orelse return null;
    if (!lean_installer.isLowerHex64(text)) return null;
    return text[0..64].*;
}

pub const BuildPins = struct {
    binary_sha256: ?[]const u8 = null,
    archive_name: ?[]const u8 = null,
    archive_sha256: ?[]const u8 = null,
    archive_bytes: ?u64 = null,
};

pub const build_pins: BuildPins = .{
    .binary_sha256 = build_options.lean_kernel_expected_sha256,
    .archive_name = build_options.lean_kernel_archive_name,
    .archive_sha256 = build_options.lean_kernel_archive_sha256,
    .archive_bytes = build_options.lean_kernel_archive_bytes,
};

pub fn archivePin(pins: BuildPins) ?lean_installer.ArchivePin {
    const name = pins.archive_name orelse return null;
    const sha256 = parseHex64(pins.archive_sha256) orelse return null;
    const bytes = pins.archive_bytes orelse return null;
    if (bytes == 0) return null;
    return .{ .name = name, .sha256 = sha256, .bytes = bytes };
}

pub fn configFor(prefix_dir: ?[]const u8, state_dir: []const u8, pins: BuildPins) Config {
    return .{
        .prefix_dir = prefix_dir,
        .state_root = state_dir,
        .version = version_mod.semver,
        .binary_sha256 = pins.binary_sha256,
        .archive = archivePin(pins),
        .inject_fallback_path = true,
    };
}

fn detectPrefixDir(buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    const exe = platform_paths.selfExeRealPath(buf) orelse return null;
    return state_root_mod.prefixOf(exe);
}

pub fn run(
    args: *std.process.Args.Iterator,
    allocator: std.mem.Allocator,
    io: std.Io,
    state_dir: []const u8,
    sessions_dir: []const u8,
) u8 {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const prefix = detectPrefixDir(&exe_buf);
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();

    var arg_list: std.ArrayList([]const u8) = .empty;
    defer arg_list.deinit(allocator);
    while (args.next()) |arg| {
        arg_list.append(allocator, arg) catch {
            launch.dumpWrite("error: out of memory\n");
            return 1;
        };
    }

    var cfg = configFor(prefix, state_dir, build_pins);
    cfg.sessions_root = sessions_dir;
    cfg.legacy_root = state_root_mod.legacySessionsRoot();
    cfg.progress_write_fn = writeLiveStderr;
    const code = runWithWriters(
        allocator,
        io,
        arg_list.items,
        cfg,
        &stdout.writer,
        &stderr.writer,
    );
    if (stdout.written().len > 0) launch.dumpWrite(stdout.written());
    if (stderr.written().len > 0) std.debug.print("{s}", .{stderr.written()});
    return code;
}

pub fn runWithWriters(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    cfg: Config,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) u8 {
    if (args.len == 0) {
        stderr.writeAll(help) catch {};
        return 2;
    }
    const sub = args[0];
    if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h")) {
        stdout.writeAll(help) catch {};
        return 0;
    }
    if (std.mem.eql(u8, sub, "status")) {
        return runStatus(allocator, io, args[1..], cfg, stdout, stderr);
    }
    if (std.mem.eql(u8, sub, "install")) {
        return runInstall(allocator, io, args[1..], cfg, stdout, stderr);
    }
    if (std.mem.eql(u8, sub, "remove")) {
        return runRemove(allocator, io, args[1..], cfg, stdout, stderr);
    }
    stderr.writeAll("error: unknown lean subcommand '") catch {};
    writePrintable(stderr, sub) catch {};
    stderr.writeAll("'\n") catch {};
    stderr.writeAll(help) catch {};
    return 2;
}

fn runStatus(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    cfg: Config,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) u8 {
    var json = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            stdout.writeAll(help) catch {};
            return 0;
        } else {
            stderr.writeAll("usage: metacodes lean status [--json]\n") catch {};
            return 2;
        }
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const expected_sha = parseHex64(cfg.binary_sha256);
    var status = lean_installer.inspectStatus(allocator, io, .{
        .prefix_dir = cfg.prefix_dir,
        .state_root = cfg.state_root,
        .expected_sha256 = expected_sha,
        .expected_bytes = cfg.binary_bytes,
        .has_archive_pin = cfg.archive != null or cfg.alt_archive != null,
    }) catch {
        stderr.writeAll("error: out of memory while inspecting Lean status\n") catch {};
        return 1;
    };
    defer status.deinit(allocator);

    const downloading = status.kind == .not_installed and lean_installer.isDownloading(arena, cfg.prefix_dir, cfg.state_root);
    var auto_download_value: ?bool = null;
    var auto_download_text: []const u8 = "invalid";
    var config_err_name: ?[]const u8 = null;
    if (lean_config.resolve(arena, cfg.state_root)) |resolved| {
        auto_download_value = resolved.auto_download;
        auto_download_text = if (resolved.auto_download) "true" else "false";
    } else |err| {
        config_err_name = @errorName(err);
    }

    const state_name: []const u8 = if (downloading)
        "downloading"
    else if (status.kind == .not_installed and auto_download_value == false)
        "disabled_by_config"
    else
        @tagName(status.kind);

    const installed = status.kind == .installed_ok;
    const location_name: []const u8 = if (status.location) |loc|
        @tagName(loc)
    else if (status.source) |src|
        if (std.mem.eql(u8, src, "env")) "env" else "none"
    else
        "none";
    const source_name: []const u8 = status.source orelse "none";

    const clean_path: ?[]const u8 = if (status.path) |p| sanitizeOwned(arena, p) catch return 1 else null;
    const clean_version = sanitizeOwned(arena, cfg.version) catch return 1;
    const clean_legacy: ?[]const u8 = if (status.legacy_env) |l| sanitizeOwned(arena, l) catch return 1 else null;
    const clean_cfg_err: ?[]const u8 = if (config_err_name) |e| sanitizeOwned(arena, e) catch return 1 else null;

    if (json) {
        const JsonOut = struct {
            state: []const u8,
            installed: bool,
            location: []const u8,
            source: []const u8,
            path: ?[]const u8,
            version: []const u8,
            sha256: ?[]const u8,
            expected_sha256: ?[]const u8,
            provenance: ?bool,
            auto_download: ?bool,
            active_rules: bool,
            archive_pin: bool,
            legacy_env: ?[]const u8,
            config_error: ?[]const u8,
        };
        std.json.Stringify.value(JsonOut{
            .state = state_name,
            .installed = installed,
            .location = location_name,
            .source = source_name,
            .path = clean_path,
            .version = clean_version,
            .sha256 = if (status.actual_sha256) |*d| d[0..] else null,
            .expected_sha256 = if (status.expected_sha256) |*d| d[0..] else null,
            .provenance = status.provenance_valid,
            .auto_download = auto_download_value,
            .active_rules = project_rule_activation.anyActiveRules(io, arena, cfg.state_root, cfg.sessions_root, cfg.legacy_root) catch return 1,
            .archive_pin = status.has_archive_pin,
            .legacy_env = clean_legacy,
            .config_error = clean_cfg_err,
        }, .{}, stdout) catch return 1;
        stdout.writeByte('\n') catch return 1;
        return 0;
    }

    stdout.print(
        "state: {s}\ninstalled: {s}\nlocation: {s}\nsource: {s}\npath: {s}\nversion: {s}\nsha256: {s}\nexpected_sha256: {s}\nprovenance: {s}\nauto_download: {s}\narchive_pin: {s}\n",
        .{
            state_name,
            if (installed) "true" else "false",
            location_name,
            source_name,
            clean_path orelse "-",
            clean_version,
            if (status.actual_sha256) |*d| d[0..] else "-",
            if (status.expected_sha256) |*d| d[0..] else "none",
            if (status.provenance_valid) |ok| (if (ok) "true" else "false") else "n/a",
            auto_download_text,
            if (status.has_archive_pin) "true" else "false",
        },
    ) catch return 1;
    if (clean_legacy) |legacy| {
        stdout.print("warning: ignored legacy env {s}; use METACODES_LEAN_KERNEL_*\n", .{legacy}) catch return 1;
    }
    if (clean_cfg_err) |cfg_err| {
        stdout.print("warning: invalid lean_kernel config ({s})\n", .{cfg_err}) catch return 1;
    }
    return 0;
}

fn runInstall(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    cfg: Config,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) u8 {
    var from_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            stdout.writeAll(help) catch {};
            return 0;
        } else if (std.mem.eql(u8, arg, "--from")) {
            i += 1;
            if (i >= args.len or args[i].len == 0) {
                stderr.writeAll("error: --from needs a path\n") catch {};
                return 2;
            }
            from_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "--from=")) {
            const val = arg["--from=".len..];
            if (val.len == 0) {
                stderr.writeAll("error: --from needs a path\n") catch {};
                return 2;
            }
            from_path = val;
        } else {
            stderr.writeAll("error: unknown lean install argument '") catch {};
            writePrintable(stderr, arg) catch {};
            stderr.writeAll("'\n") catch {};
            stderr.writeAll("usage: metacodes lean install [--from <path>]\n") catch {};
            return 2;
        }
    }

    const binary_sha = parseHex64(cfg.binary_sha256) orelse {
        stderr.writeAll("error: this build has no Lean kernel pin; pass METACODES_LEAN_KERNEL_PATH and METACODES_LEAN_KERNEL_SHA256 or use a release build\n") catch {};
        return 1;
    };

    const pin: lean_installer.Pin = .{
        .version = cfg.version,
        .binary_sha256 = binary_sha,
        .binary_bytes = cfg.binary_bytes,
        .archive = cfg.archive,
        .alt_archive = cfg.alt_archive,
    };

    var failure: lean_installer.LocationFailure = .{};
    var outcome = (if (from_path) |path|
        lean_installer.installFromLocal(allocator, io, .{
            .prefix_dir = cfg.prefix_dir,
            .state_root = cfg.state_root,
            .from_path = path,
            .pin = pin,
            .total_budget_ms = cfg.total_budget_ms,
            .inject_fallback_path = cfg.inject_fallback_path,
            .location_failure = &failure,
        })
    else blk: {
        if (pin.archive == null and pin.alt_archive == null) {
            stderr.writeAll("error: ") catch {};
            writeFailureHint(allocator, cfg, error.ArchivePinMissing, stderr);
            return 1;
        }
        var progress = lean_trigger.StderrProgress{
            .write_fn = cfg.progress_write_fn orelse writeWriterLine,
            .ctx = if (cfg.progress_write_fn != null) cfg.progress_write_ctx else @ptrCast(stderr),
            .min_interval_ms = cfg.progress_min_interval_ms,
        };
        var ensure_opts: lean_installer.Options = .{
            .prefix_dir = cfg.prefix_dir,
            .state_root = cfg.state_root,
            .pin = pin,
            .primary_base_override = cfg.primary_base_override,
            .fallback_base_override = cfg.fallback_base_override,
            .use_env_overrides = cfg.use_env_overrides,
            .total_budget_ms = cfg.total_budget_ms,
            .primary_budget_ms = cfg.primary_budget_ms,
            .progress_ctx = &progress,
            .progress_cb = lean_trigger.StderrProgress.callback,
            .inject_fallback_path = cfg.inject_fallback_path,
            .location_failure = &failure,
        };
        if (cfg.progress_interval_ms) |ms| ensure_opts.progress_interval_ms = ms;
        break :blk lean_installer.ensureInstalled(allocator, io, ensure_opts);
    }) catch |err| {
        stderr.print("error: lean install failed ({s}): ", .{@errorName(err)}) catch {};
        writeFailureHint(allocator, cfg, err, stderr);
        if (err == error.NoWritableLocation) writeLocationFailure(allocator, cfg, failure, stderr);
        return 1;
    };
    defer outcome.deinit(allocator);

    stdout.print("status: {s}\nlocation: {s}\npath: ", .{ @tagName(outcome.status), @tagName(outcome.location) }) catch return 1;
    writePrintable(stdout, outcome.path) catch return 1;
    stdout.print("\nsource: {s}\n", .{if (from_path != null) "local" else if (outcome.used_fallback_source) "fallback" else "primary"}) catch return 1;
    return 0;
}

fn writeLiveStderr(_: ?*anyopaque, line: []const u8) void {
    std.debug.print("{s}\n", .{line});
}

fn writeWriterLine(ctx: ?*anyopaque, line: []const u8) void {
    const writer: *std.Io.Writer = @ptrCast(@alignCast(ctx orelse return));
    writer.writeAll(line) catch return;
    writer.writeByte('\n') catch return;
}

fn writeFailureHint(allocator: std.mem.Allocator, cfg: Config, err: lean_installer.Error, stderr: *std.Io.Writer) void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const dev_command: ?[]const u8 = if (lean_installer.isArchiveUnavailable(err) and lean_installer.isDevelopmentVersion(cfg.version))
        if (cfg.prefix_dir) |prefix| lean_installer.devInstallCommand(arena_state.allocator(), prefix) else null
    else
        null;
    if (dev_command) |command| {
        stderr.writeAll(lean_installer.dev_archive_missing_hint) catch return;
        writePrintable(stderr, command) catch return;
    } else {
        stderr.writeAll(lean_installer.errorHint(err)) catch return;
    }
    stderr.writeAll("\n") catch return;
}

fn writeLocationFailure(allocator: std.mem.Allocator, cfg: Config, failure: lean_installer.LocationFailure, stderr: *std.Io.Writer) void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (cfg.prefix_dir) |prefix| if (prefix.len > 0) {
        const dir = lean_installer.prefixLibexecDir(arena, prefix) catch return;
        stderr.writeAll("  ") catch return;
        writePrintable(stderr, dir) catch return;
        stderr.print(": {s}\n", .{failure.prefix_reason orelse "not tried"}) catch return;
    };
    const fallback = lean_installer.fallbackRoot(arena, cfg.state_root) catch return;
    stderr.writeAll("  ") catch return;
    writePrintable(stderr, fallback) catch return;
    stderr.print(": {s}\n", .{failure.state_reason orelse "not tried"}) catch return;
}

fn runRemove(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    cfg: Config,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) u8 {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            stdout.writeAll(help) catch {};
            return 0;
        }
        stderr.writeAll("usage: metacodes lean remove\n") catch {};
        return 2;
    }

    const removed = lean_installer.remove(allocator, io, .{
        .prefix_dir = cfg.prefix_dir,
        .state_root = cfg.state_root,
        .total_budget_ms = cfg.total_budget_ms,
    }) catch |err| {
        stderr.print("error: lean remove failed ({s}): {s}\n", .{ @errorName(err), lean_installer.errorHint(err) }) catch {};
        return 1;
    };

    if (removed.removed_prefix) stdout.writeAll("removed: prefix Lean kernel\n") catch return 1;
    if (removed.removed_fallback) stdout.writeAll("removed: state fallback Lean kernel\n") catch return 1;
    if (!removed.removed_prefix and !removed.removed_fallback) stdout.writeAll("removed: nothing installed\n") catch return 1;
    if (removed.prefix_read_only) stdout.writeAll("note: install prefix is read-only; prefix files were not modified\n") catch return 1;
    stdout.writeAll("preserved: projects/<hash>/project-rules\n") catch return 1;
    return 0;
}

const testing = std.testing;
const archive_fixture = @import("metacodes-base").util.archive_fixture;
const kernel_fixtures = @import("metacodes-internal").formal.kernel_test_fixtures;
const net = @import("metacodes-internal").platform.net;
const thread = @import("metacodes-internal").platform.thread;

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

const LocalServer = struct {
    listener: net.Listener,
    body: []const u8,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    hits: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn start(self: *LocalServer) !void {
        self.listener = try net.listenLoopback(0, 16);
        self.thread = try thread.spawn(.waiter, serve, .{self});
    }

    fn deinit(self: *LocalServer) void {
        self.stop.store(true, .release);
        if (net.connectLoopback(self.listener.port)) |s| net.closeSocket(s) else |_| {}
        if (self.thread) |t| t.join();
        net.closeSocket(self.listener.sock);
    }

    fn serve(self: *LocalServer) void {
        while (!self.stop.load(.acquire)) {
            const conn = net.acceptConn(self.listener.sock) orelse continue;
            defer net.closeSocket(conn);
            if (self.stop.load(.acquire)) return;
            net.setRecvTimeoutMs(conn, 2000);
            var req_buf: [2048]u8 = undefined;
            const n = net.recv(conn, &req_buf);
            if (n <= 0) continue;
            _ = self.hits.fetchAdd(1, .monotonic);
            var hdr_buf: [256]u8 = undefined;
            const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.body.len}) catch return;
            var off: usize = 0;
            while (off < hdr.len) {
                const w = net.send(conn, hdr[off..]);
                if (w <= 0) return;
                off += @intCast(w);
            }
            off = 0;
            while (off < self.body.len) {
                const w = net.send(conn, self.body[off..]);
                if (w <= 0) return;
                off += @intCast(w);
            }
        }
    }
};

fn buildBundle(arena: std.mem.Allocator, version: []const u8, binary_data: []const u8) !struct {
    archive_name: []const u8,
    archive_bytes: []u8,
    binary_sha: [64]u8,
    archive_pin: lean_installer.ArchivePin,
} {
    const bin_sha = sha256Hex(binary_data);
    const root = try std.fmt.allocPrint(arena, "metacodes-lean-kernel-{s}-test", .{version});
    const archive_name = try std.fmt.allocPrint(arena, "{s}.tar.gz", .{root});
    const bin_member = try std.fmt.allocPrint(arena, "{s}/libexec/metacodes/{s}", .{ root, lean_installer.kernel_binary_name });
    const manifest = try kernel_fixtures.leanKernelManifest(arena, &bin_sha, binary_data.len);
    const receipt = try kernel_fixtures.leanKernelBuildReceipt(arena, manifest, &bin_sha);
    const members = [_]archive_fixture.Member{
        .{ .name = try std.fmt.allocPrint(arena, "{s}/", .{root}), .kind = .directory },
        .{ .name = try std.fmt.allocPrint(arena, "{s}/libexec/", .{root}), .kind = .directory },
        .{ .name = try std.fmt.allocPrint(arena, "{s}/libexec/metacodes/", .{root}), .kind = .directory },
        .{ .name = bin_member, .kind = .executable, .data = binary_data },
        .{ .name = try std.fmt.allocPrint(arena, "{s}.provenance.json", .{bin_member}), .data = manifest },
        .{ .name = try std.fmt.allocPrint(arena, "{s}.build-receipt.json", .{bin_member}), .data = receipt },
    };
    const archive_bytes = try archive_fixture.tarGz(arena, &members);
    return .{
        .archive_name = archive_name,
        .archive_bytes = archive_bytes,
        .binary_sha = bin_sha,
        .archive_pin = .{
            .name = archive_name,
            .sha256 = sha256Hex(archive_bytes),
            .bytes = archive_bytes.len,
        },
    };
}

test "lean_cli writePrintable replaces C0, DEL, C1, and invalid UTF-8" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writePrintable(&out.writer, "ok-\x1b[31m-\x7f-\xc2\x9b-\xff-end");
    try testing.expectEqualStrings("ok-\u{FFFD}[31m-\u{FFFD}-\u{FFFD}-\u{FFFD}-end", out.written());
}

test "lean_cli status, install from loopback server, remove, and project-rules preservation" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (@import("metacodes-internal").platform.exe_lookup.lookup(if (@import("builtin").os.tag == .windows) "curl.exe" else "curl", &buf) == null) {
        return error.SkipZigTest;
    }
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });
    const rules_dir = try std.fs.path.join(arena, &.{ state, "project-rules" });
    const rules_file = try std.fs.path.join(arena, &.{ rules_dir, "active.json" });
    try std.Io.Dir.cwd().createDirPath(testing.io, rules_dir);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = rules_file, .data = "{\"rule\":1}" });

    const bundle = try buildBundle(arena, "0.19.0", "lean-cli-loopback-binary");
    var server: LocalServer = .{ .listener = undefined, .body = bundle.archive_bytes };
    try server.start();
    defer server.deinit();
    const base_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});

    const cfg: Config = .{
        .prefix_dir = prefix,
        .state_root = state,
        .version = "0.19.0",
        .binary_sha256 = &bundle.binary_sha,
        .binary_bytes = "lean-cli-loopback-binary".len,
        .archive = bundle.archive_pin,
        .primary_base_override = base_url,
        .fallback_base_override = base_url,
        .use_env_overrides = false,
    };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_out.deinit();

    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{ "status", "--json" }, cfg, &out.writer, &err_out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"state\":\"not_installed\"") != null);
    try testing.expectEqual(@as(u32, 0), server.hits.load(.monotonic));

    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{"install"}, cfg, &out.writer, &err_out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "status: installed") != null);
    try testing.expect(server.hits.load(.monotonic) >= 1);

    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{ "status", "--json" }, cfg, &out.writer, &err_out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"state\":\"installed_ok\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"installed\":true") != null);

    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{"remove"}, cfg, &out.writer, &err_out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "preserved: projects/<hash>/project-rules") != null);

    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{ "status", "--json" }, cfg, &out.writer, &err_out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"state\":\"not_installed\"") != null);

    const kept = try std.Io.Dir.cwd().readFileAlloc(testing.io, rules_file, arena, .limited(256));
    try testing.expectEqualStrings("{\"rule\":1}", kept);
}

test "lean_cli install without archive pin fails clearly and hints --from" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const state = try std.fs.path.join(arena, &.{ root, "state" });

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_out.deinit();

    const cfg: Config = .{
        .prefix_dir = root,
        .state_root = state,
        .version = "0.19.0",
        .binary_sha256 = "a" ** 64,
        .archive = null,
        .use_env_overrides = false,
    };
    try testing.expectEqual(@as(u8, 1), runWithWriters(testing.allocator, testing.io, &.{"install"}, cfg, &out.writer, &err_out.writer));
    try testing.expect(std.mem.indexOf(u8, err_out.written(), "--from <path>") != null);
}

test "lean_cli help mentions single-pin archive format compatibility" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_out.deinit();
    const cfg: Config = .{ .state_root = "" };
    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{"--help"}, cfg, &out.writer, &err_out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "pins only .tar.xz") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "unpacked directory") != null);
}

test "lean_cli online install accepts alt_archive when primary archive is null" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (@import("metacodes-internal").platform.exe_lookup.lookup(if (@import("builtin").os.tag == .windows) "curl.exe" else "curl", &buf) == null) {
        return error.SkipZigTest;
    }
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });

    const bundle = try buildBundle(arena, "0.19.0", "lean-cli-alt-archive-binary");
    var server: LocalServer = .{ .listener = undefined, .body = bundle.archive_bytes };
    try server.start();
    defer server.deinit();
    const base_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});

    const cfg: Config = .{
        .prefix_dir = prefix,
        .state_root = state,
        .version = "0.19.0",
        .binary_sha256 = &bundle.binary_sha,
        .binary_bytes = "lean-cli-alt-archive-binary".len,
        .archive = null,
        .alt_archive = bundle.archive_pin,
        .primary_base_override = base_url,
        .fallback_base_override = base_url,
        .use_env_overrides = false,
    };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_out.deinit();

    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{ "status", "--json" }, cfg, &out.writer, &err_out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"archive_pin\":true") != null);

    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{"install"}, cfg, &out.writer, &err_out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "status: installed") != null);
    try testing.expect(server.hits.load(.monotonic) >= 1);
}

test "lean_cli build_pins carries every Lean pin the build was given" {
    try testing.expectEqual(build_options.lean_kernel_expected_sha256, build_pins.binary_sha256);
    try testing.expectEqual(build_options.lean_kernel_archive_name, build_pins.archive_name);
    try testing.expectEqual(build_options.lean_kernel_archive_sha256, build_pins.archive_sha256);
    try testing.expectEqual(build_options.lean_kernel_archive_bytes, build_pins.archive_bytes);
    const pinned_archive = build_options.lean_kernel_archive_name != null and build_options.lean_kernel_archive_sha256 != null and build_options.lean_kernel_archive_bytes != null;
    try testing.expectEqual(pinned_archive, configFor(null, "state", build_pins).archive != null);
}

test "lean_cli configFor with build archive pins installs from the pinned archive and from a loopback source" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (@import("metacodes-internal").platform.exe_lookup.lookup(if (@import("builtin").os.tag == .windows) "curl.exe" else "curl", &buf) == null) {
        return error.SkipZigTest;
    }
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });

    const bundle = try buildBundle(arena, version_mod.semver, "lean-cli-build-pins-binary");
    const archive_path = try std.fs.path.join(arena, &.{ root, bundle.archive_name });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = archive_path, .data = bundle.archive_bytes });
    var server: LocalServer = .{ .listener = undefined, .body = bundle.archive_bytes };
    try server.start();
    defer server.deinit();
    const base_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});

    var cfg = configFor(prefix, state, .{
        .binary_sha256 = &bundle.binary_sha,
        .archive_name = bundle.archive_pin.name,
        .archive_sha256 = &bundle.archive_pin.sha256,
        .archive_bytes = bundle.archive_pin.bytes,
    });
    try testing.expect(cfg.archive != null);
    cfg.primary_base_override = base_url;
    cfg.fallback_base_override = base_url;
    cfg.use_env_overrides = false;
    cfg.inject_fallback_path = false;

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_out.deinit();

    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{ "status", "--json" }, cfg, &out.writer, &err_out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"archive_pin\":true") != null);

    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    const from_code = runWithWriters(testing.allocator, testing.io, &.{ "install", "--from", archive_path }, cfg, &out.writer, &err_out.writer);
    errdefer std.debug.print("install --from stderr: {s}\n", .{err_out.written()});
    try testing.expectEqual(@as(u8, 0), from_code);
    try testing.expect(std.mem.indexOf(u8, out.written(), "status: installed") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "source: local") != null);
    try testing.expectEqual(@as(u32, 0), server.hits.load(.monotonic));

    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{"remove"}, cfg, &out.writer, &err_out.writer));

    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    const online_code = runWithWriters(testing.allocator, testing.io, &.{"install"}, cfg, &out.writer, &err_out.writer);
    errdefer std.debug.print("install stderr: {s}\n", .{err_out.written()});
    try testing.expectEqual(@as(u8, 0), online_code);
    try testing.expect(std.mem.indexOf(u8, out.written(), "status: installed") != null);
    try testing.expect(server.hits.load(.monotonic) >= 1);
}

test "lean status --json reports whether any project has active rules that need the Lean kernel" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const cfg: Config = .{
        .prefix_dir = try std.fs.path.join(arena, &.{ root, "prefix" }),
        .state_root = try std.fs.path.join(arena, &.{ root, "state" }),
        .sessions_root = try std.fs.path.join(arena, &.{ root, "sessions" }),
        .use_env_overrides = false,
    };
    for ([_]bool{ false, true }) |active| {
        if (active) {
            const rules = try @import("metacodes-base").util.project_rules_layout.underRoot(arena, cfg.sessions_root.?, "0123456789abcdef");
            try std.Io.Dir.cwd().createDirPath(testing.io, rules);
            try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ rules, "active.json" }), .data = "{}" });
        }
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer err_out.deinit();
        try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{ "status", "--json" }, cfg, &out.writer, &err_out.writer));
        const expected = if (active) "\"active_rules\":true" else "\"active_rules\":false";
        try testing.expect(std.mem.indexOf(u8, out.written(), expected) != null);
    }
}

test "lean install in a development build without a published Lean archive prints the lean install --from command for its checkout" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const checkout = try std.fs.path.join(arena, &.{ root, "checkout" });
    try std.Io.Dir.cwd().createDirPath(testing.io, try std.fs.path.join(arena, &.{ prefix, "etc", "metacodes" }));
    const record = try std.json.Stringify.valueAlloc(arena, .{ .schema_version = "1", .version = "0.18.3-dev+0123456789ab", .state_root = "state", .update_source = .{ .kind = "checkout", .path = checkout } }, .{});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ prefix, "etc", "metacodes", "install.json" }), .data = record });
    const cfg: Config = .{
        .prefix_dir = prefix,
        .state_root = try std.fs.path.join(arena, &.{ root, "state" }),
        .version = "0.18.3-dev+0123456789ab",
        .binary_sha256 = "a" ** 64,
        .use_env_overrides = false,
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_out.deinit();
    try testing.expectEqual(@as(u8, 1), runWithWriters(testing.allocator, testing.io, &.{"install"}, cfg, &out.writer, &err_out.writer));
    const from = try std.fs.path.join(arena, &.{ checkout, "zig-out", "dev-unit-lean" });
    try testing.expect(std.mem.indexOf(u8, err_out.written(), "this development build's Lean archive is not published") != null);
    try testing.expect(std.mem.indexOf(u8, err_out.written(), from) != null);
}

test "lean_cli install reports download progress during slow transfers and stays quiet when already installed" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (@import("metacodes-internal").platform.exe_lookup.lookup(if (@import("builtin").os.tag == .windows) "curl.exe" else "curl", &buf) == null) {
        return error.SkipZigTest;
    }
    const sync = @import("metacodes-internal").platform.sync;

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(arena, &.{ root, "prefix" });
    const state = try std.fs.path.join(arena, &.{ root, "state" });

    const bundle = try buildBundle(arena, "0.19.0", "lean-cli-slow-progress-binary");

    const SlowServer = struct {
        listener: net.Listener,
        body: []const u8,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        mu: sync.Mutex = .{},
        cond: sync.Condition = .{},
        released: bool = false,
        handle: ?std.Thread = null,

        fn start(self: *@This()) !void {
            self.listener = try net.listenLoopback(0, 16);
            self.handle = try thread.spawn(.waiter, serve, .{self});
        }

        fn deinit(self: *@This()) void {
            self.stop.store(true, .release);
            self.release();
            if (net.connectLoopback(self.listener.port)) |s| net.closeSocket(s) else |_| {}
            if (self.handle) |t| t.join();
            net.closeSocket(self.listener.sock);
        }

        fn release(self: *@This()) void {
            self.mu.lock();
            self.released = true;
            self.cond.broadcast();
            self.mu.unlock();
        }

        fn sendAll(conn: net.Socket, bytes: []const u8) bool {
            var off: usize = 0;
            while (off < bytes.len) {
                const w = net.send(conn, bytes[off..]);
                if (w <= 0) return false;
                off += @intCast(w);
            }
            return true;
        }

        fn serve(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                const conn = net.acceptConn(self.listener.sock) orelse continue;
                defer net.closeSocket(conn);
                if (self.stop.load(.acquire)) return;
                net.setRecvTimeoutMs(conn, 2000);
                var req_buf: [2048]u8 = undefined;
                if (net.recv(conn, &req_buf) <= 0) continue;

                self.mu.lock();
                if (!self.released and !self.stop.load(.acquire)) {
                    _ = self.cond.timedWait(&self.mu, 1_500 * std.time.ns_per_ms);
                }
                self.mu.unlock();
                if (self.stop.load(.acquire)) return;

                var hdr_buf: [256]u8 = undefined;
                const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{self.body.len}) catch return;
                if (!sendAll(conn, hdr)) continue;
                _ = sendAll(conn, self.body);
            }
        }
    };

    var server: SlowServer = .{ .listener = undefined, .body = bundle.archive_bytes };
    try server.start();
    defer server.deinit();
    const base_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{server.listener.port});

    const Capture = struct {
        server: *SlowServer,
        lines: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        saw_prefix: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        saw_while_blocked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn write(ctx: ?*anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = self.lines.fetchAdd(1, .monotonic);
            if (std.mem.indexOf(u8, line, "Preparing the Lean component (") != null) {
                self.saw_prefix.store(true, .release);
                self.server.mu.lock();
                const was_blocked = !self.server.released;
                self.server.released = true;
                self.server.cond.broadcast();
                self.server.mu.unlock();
                if (was_blocked) self.saw_while_blocked.store(true, .release);
            }
        }
    };

    var cap: Capture = .{ .server = &server };
    var cfg: Config = .{
        .prefix_dir = prefix,
        .state_root = state,
        .version = "0.19.0",
        .binary_sha256 = &bundle.binary_sha,
        .binary_bytes = "lean-cli-slow-progress-binary".len,
        .archive = bundle.archive_pin,
        .primary_base_override = base_url,
        .fallback_base_override = base_url,
        .use_env_overrides = false,
        .progress_write_fn = Capture.write,
        .progress_write_ctx = &cap,
        .progress_interval_ms = 20,
        .progress_min_interval_ms = 0,
    };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_out.deinit();

    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{"install"}, cfg, &out.writer, &err_out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "status: installed") != null);
    try testing.expect(cap.lines.load(.acquire) >= 1);
    try testing.expect(cap.saw_prefix.load(.acquire));
    try testing.expect(cap.saw_while_blocked.load(.acquire));

    var cap_cached: Capture = .{ .server = &server };
    cfg.progress_write_ctx = &cap_cached;
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{"install"}, cfg, &out.writer, &err_out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "status: already_installed") != null);
    try testing.expectEqual(@as(usize, 0), cap_cached.lines.load(.acquire));

    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{"remove"}, cfg, &out.writer, &err_out.writer));

    server.release();
    cfg.progress_write_fn = null;
    cfg.progress_write_ctx = null;
    out.clearRetainingCapacity();
    err_out.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), runWithWriters(testing.allocator, testing.io, &.{"install"}, cfg, &out.writer, &err_out.writer));
    try testing.expect(std.mem.indexOf(u8, out.written(), "status: installed") != null);
    try testing.expect(std.mem.indexOf(u8, err_out.written(), "Preparing the Lean component (") != null);
}
