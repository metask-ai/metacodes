const std = @import("std");
const startup = @import("startup.zig");
const launch = @import("metacodes-base").app.startup;
const configuration = @import("configuration.zig");
const state_env_mod = @import("app/state_env.zig");
const kg_autostart = @import("metacodes-internal").kg.autostart;
const sealed_cli = @import("sealed_cli.zig");
const import_cli = @import("import_cli.zig");
const lean_cli = @import("lean_cli.zig");
const doctor = @import("metacodes-internal").core.doctor;
const kgd_install = @import("metacodes-internal").kg.kgd.install;
const kgd_runtime = @import("metacodes-internal").kg.kgd.runtime;
const version_info = @import("metacodes-internal").version_info;
const platform_paths = @import("metacodes-internal").platform.paths;
const build_options = @import("build_info");

const VERSION = @import("metacodes-internal").version.semver;
const dumpWrite = launch.dumpWrite;
const hostRoot = configuration.hostRoot;
const localConfigAllowlist = configuration.localConfigAllowlist;

const feedback_reproduce = @import("feedback_reproduce.zig");
const KernelCommand = @import("metacodes-internal").kernel_command.KernelCommand;

pub const Outcome = union(enum) {
    not_kernel,
    exit: u8,
    resume_session: feedback_reproduce.RestoredSession,
};

pub fn run(init: std.process.Init, allocator: std.mem.Allocator, directories: launch.Directories) ?u8 {
    return switch (runOutcome(init, allocator, directories, false)) {
        .not_kernel => null,
        .exit => |code| code,
        .resume_session => 0,
    };
}

pub fn runOutcome(init: std.process.Init, allocator: std.mem.Allocator, directories: launch.Directories, resume_reproduce: bool) Outcome {
    var args = launch.argsIter(init);
    defer args.deinit();
    _ = args.next();
    for (0..directories.consumed) |_| _ = args.next();
    const cmd = args.next() orelse return .not_kernel;
    const command = std.meta.stringToEnum(KernelCommand, cmd) orelse return .not_kernel;
    const state_dir = if (command == .doctor) "" else launch.hostStateRoot() catch return .{ .exit = 2 };
    const sessions_dir = if (command == .doctor) "" else launch.hostSessionsRoot() catch return .{ .exit = 2 };
    const explicit_state_dir: ?[]const u8 = if (directories.state_dir != null) state_dir else null;
    const explicit_sessions_dir: ?[]const u8 = if (directories.sessions_dir != null) sessions_dir else null;
    const command_name = @import("metacodes-base").app.invocation.invokedCommand(allocator);
    startup.configureNativeKernel(state_dir);
    return switch (command) {
        .doctor => .{ .exit = runDoctor(&args, allocator, init.io) },
        .feedback => switch (feedback_reproduce.runWithOutcome(&args, allocator, init.io, state_dir, sessions_dir, explicit_state_dir, explicit_sessions_dir, command_name, resume_reproduce)) {
            .exit => |code| .{ .exit = code },
            .resume_session => |restored| .{ .resume_session = restored },
        },
        .import => .{ .exit = import_cli.run(&args, allocator, sessions_dir, explicit_state_dir, explicit_sessions_dir, command_name) },
        .kgd => .{ .exit = runKgd(&args, allocator) },
        .kg => .{ .exit = runKg(&args, allocator) },
        .lean => .{ .exit = lean_cli.run(&args, allocator, init.io, state_dir, sessions_dir) },
        .sealed => .{ .exit = sealed_cli.run(&args, allocator, init.io, state_dir) },
        .ledger => .{ .exit = runLedger(&args, allocator, state_dir) },
    };
}

fn runLedger(args: *std.process.Args.Iterator, allocator: std.mem.Allocator, state_dir: []const u8) u8 {
    const provider = args.next() orelse {
        std.debug.print("usage: metacodes ledger metask\n", .{});
        return 2;
    };
    if (!std.mem.eql(u8, provider, "metask") or args.next() != null) {
        std.debug.print("usage: metacodes ledger metask\n", .{});
        return 2;
    }
    const bytes = @import("metacodes-internal").provider.metask_ledger.read(allocator, state_dir) catch |err| {
        if (err == error.NotFound) return 0;
        std.debug.print("error: could not read Metask ledger ({s})\n", .{@errorName(err)});
        return 1;
    };
    defer allocator.free(bytes);
    dumpWrite(bytes);
    return 0;
}

/// `metacodes doctor [--json] [--strict]` (#78): where ripgrep, TinyKG, and the
/// Lean kernels resolve from and whether their digests match what this build pinned. Exit 0;
/// with `--strict`, 1 when a binary is unresolved or mismatched; 2 on an
/// Builds the doctor's KG object with the read-only probe (a diagnosis command
/// must never create or migrate a store). Owned strings only; any allocation
/// failure leaves the report without a `kg` object instead of mixing in statics.
pub fn kgDiagnosis(allocator: std.mem.Allocator, kg: ?*@import("metacodes-internal").kg.client.KgClient, state_root: []const u8) error{OutOfMemory}!?doctor.KgDiagnosis {
    const kclient = kg orelse return try kgDiagnosisOwned(allocator, "unconfigured", "unconfigured", "-", @import("metacodes-internal").kg.client.KgClient.hintFor(.unconfigured));
    kclient.ensureReadyReadOnly();
    const state: []const u8 = if (kclient.ready) "ready" else @tagName(kclient.degradedKind() orelse .unconfigured);
    const transport = kclient.transportName();
    const is_cli = std.mem.eql(u8, transport, "cli");
    // `config` names what the daemon binding was read from: the explicit
    // METACODES_KG_CONFIG file, the METACODES_KG_* triple ("env"), or the
    // default daemon.json (whether or not it exists yet).
    const env_config_path_owned = try platform_paths.envOwnedZ(allocator, "METACODES_KG_CONFIG");
    defer if (env_config_path_owned) |p| allocator.free(p);
    const env_config_path: ?[]const u8 = env_config_path_owned;
    const env_triple = platform_paths.envIsPresent("METACODES_KG_URL") or platform_paths.envIsPresent("METACODES_KG_API_KEY") or
        platform_paths.envIsPresent("METACODES_KG_EXPECTED_BUILD_ID");
    const default_path: ?[]u8 = if (!is_cli and !env_triple and env_config_path == null and state_root.len > 0)
        try std.fmt.allocPrint(allocator, "{s}/kg/daemon.json", .{state_root})
    else
        null;
    defer if (default_path) |p| allocator.free(p);
    const config: []const u8 = if (is_cli) "-" else if (env_triple) "env" else (env_config_path orelse default_path orelse "-");
    const hint: []const u8 = if (kclient.ready) "-" else kclient.degradedHint();
    var diagnosis = try kgDiagnosisOwned(allocator, state, transport, config, hint);
    if (diagnosis) |*d| d.autostarts = !kclient.ready and !is_cli and
        kg_autostart.wouldStart(kclient.degradedKind() orelse .unconfigured);
    return diagnosis;
}

/// The System-One advisor as a CLI session's `App.init` would configure it
/// (METACODES_JEV_* over config.json `jev`, and the built-in default only if
/// the CLI takes it: `jev.CLI_USES_BUILTIN_DEFAULT`), judged without
/// contacting the service. Strings live in `arena`.
fn jevDiagnosis(arena: std.mem.Allocator, io: std.Io, state_root: []const u8) doctor.JevDiagnosis {
    const jev = @import("metacodes-internal").jev.runtime;
    return switch (jev.resolve(arena, io, state_root, jev.CLI_USES_BUILTIN_DEFAULT, jev.rawFromEnv())) {
        .off => |source| .{ .state = "off", .source = @tagName(source) },
        .invalid => |invalid| .{ .state = "invalid", .source = @tagName(invalid.source), .err = @errorName(invalid.err) },
        .on => |on| if (!@import("metacodes-internal").jev.client.validOrigin(std.mem.trimEnd(u8, on.settings.origin, "/")))
            .{ .state = "invalid", .url = on.settings.origin, .source = @tagName(on.source), .err = "InvalidOrigin" }
        else
            .{ .state = @tagName(on.settings.mode), .url = on.settings.origin, .source = @tagName(on.source) },
    };
}

/// The doctor's view of `<state root>/.env`: names and line numbers, never
/// a value. Borrows `local`; the name lists live in `arena`.
pub fn localConfigDiagnosis(arena: std.mem.Allocator, local: *const state_env_mod.Loaded) error{OutOfMemory}!doctor.LocalConfigDiagnosis {
    const accepted = try arena.alloc([]const u8, local.accepted.len);
    for (local.accepted, accepted) |entry, *name| name.* = entry.name;
    const ignored = try arena.alloc([]const u8, local.ignored.len);
    for (local.ignored, ignored) |entry, *name| name.* = entry.name;
    return .{
        .path = if (local.path.len == 0) null else local.path,
        .state = @tagName(local.status),
        .accepted = accepted,
        .ignored = ignored,
        .malformed_lines = local.malformed,
        .permissions = local.permissions,
    };
}

fn kgDiagnosisOwned(allocator: std.mem.Allocator, state: []const u8, transport: []const u8, config: []const u8, hint: []const u8) error{OutOfMemory}!?doctor.KgDiagnosis {
    const s = try allocator.dupe(u8, state);
    errdefer allocator.free(s);
    const t = try allocator.dupe(u8, transport);
    errdefer allocator.free(t);
    const c = try allocator.dupe(u8, config);
    errdefer allocator.free(c);
    const h = try allocator.dupe(u8, hint);
    return .{ .state = s, .transport = t, .config = c, .hint = h };
}

/// `metacodes kg install [--store PATH] [--port N]`: provision the local
/// TinyKG runtime. Prints what it did; never prints the API key.
fn runKg(args: *std.process.Args.Iterator, allocator: std.mem.Allocator) u8 {
    const sub = args.next() orelse {
        std.debug.print("usage: metacodes kg install [--config <path>] [--store <path>] [--port <port>]\n", .{});
        return 2;
    };
    if (!std.mem.eql(u8, sub, "install")) {
        std.debug.print("error: unknown kg subcommand '{s}'\n", .{sub});
        return 2;
    }
    var options = kgd_install.Options{};
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--config")) {
            options.config_path = args.next() orelse {
                std.debug.print("error: --config needs a path\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--store")) {
            options.store_path = args.next() orelse {
                std.debug.print("error: --store needs a path\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--port")) {
            const raw = args.next() orelse {
                std.debug.print("error: --port needs a number\n", .{});
                return 2;
            };
            const port = std.fmt.parseInt(u16, raw, 10) catch 0;
            if (port == 0) {
                std.debug.print("error: --port must be a number between 1 and 65535\n", .{});
                return 2;
            }
            options.port = port;
        } else {
            std.debug.print("error: unknown kg install argument '{s}'\n", .{arg});
            return 2;
        }
    }
    var outcome = kgd_install.run(allocator, hostRoot(), options) catch |err| {
        std.debug.print("error: kg install failed ({s}){s}\n", .{ @errorName(err), kgInstallHint(err) });
        return 1;
    };
    defer outcome.deinit(allocator);
    std.debug.print("TinyKG configured.\n  store:   {s}{s}\n  config:  {s} (0600{s})\n  url:     {s}\n  build:   {s}\n", .{
        outcome.store_path,
        if (outcome.created_store) " (created)" else "",
        outcome.config_path,
        if (outcome.reused_api_key) ", existing key kept" else ", new key",
        outcome.url,
        outcome.build_id[0..],
    });
    // A custom `--config` has to appear in the command too, or following this
    // line starts a service that reads the default configuration instead.
    if (options.config_path) |custom| {
        std.debug.print("Start it with: metacodes kgd --config {s}\n", .{custom});
    } else {
        std.debug.print("Start it with: metacodes kgd\n", .{});
    }
    return 0;
}

fn kgInstallHint(err: anyerror) []const u8 {
    return switch (err) {
        error.BinariesMissing => "; the TinyKG bundle is not staged next to this executable, run `zig build tinykg:stage` or install a release",
        error.NoHome => "; no HOME is set",
        else => "",
    };
}

/// `metacodes kgd [--config PATH] [--store PATH]`: run the TinyKG service in
/// the foreground until interrupted. The port and key come from the same
/// daemon.json the sessions read — there is deliberately no `--port`, so the
/// service cannot bind somewhere its clients do not look.
fn runKgd(args: *std.process.Args.Iterator, allocator: std.mem.Allocator) u8 {
    var options = kgd_runtime.LoadOptions{};
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--config")) {
            options.config_path = args.next() orelse {
                std.debug.print("error: --config needs a path\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--store")) {
            options.store_override = args.next() orelse {
                std.debug.print("error: --store needs a path\n", .{});
                return 2;
            };
        } else {
            // The port is not a flag here: it lives in the configuration the
            // sessions read, so the service cannot bind somewhere its clients
            // do not look. Change it with `kg install --port`.
            std.debug.print("error: unknown kgd argument '{s}'\nusage: metacodes kgd [--config <path>] [--store <path>]\n", .{arg});
            return 2;
        }
    }
    var config = kgd_runtime.loadConfig(allocator, hostRoot(), options) catch |err| {
        std.debug.print("error: cannot read the TinyKG configuration ({s}){s}\n", .{ @errorName(err), kgdConfigHint(err) });
        return 1;
    };
    defer config.deinit(allocator);
    return kgd_runtime.serve(allocator, config);
}

fn kgdConfigHint(err: anyerror) []const u8 {
    return switch (err) {
        error.ConfigUnreadable => "; run `metacodes kg install` first",
        error.ConfigUnsafe => "; the configuration must be a regular non-symlink file with mode 0600",
        error.BinariesMissing => "; the TinyKG bundle is not staged next to this executable",
        else => "",
    };
}

fn runDoctor(args: *std.process.Args.Iterator, allocator: std.mem.Allocator, io: std.Io) u8 {
    var json = false;
    var strict = false;
    var plain = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--strict")) {
            strict = true;
        } else if (std.mem.eql(u8, arg, "--plain")) {
            plain = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            dumpWrite("usage: metacodes doctor [--json | --plain] [--strict]\n");
            return 0;
        } else {
            std.debug.print("usage: metacodes doctor [--json | --plain] [--strict]\n", .{});
            return 2;
        }
    }
    const state_dir = hostRoot();
    var lean_cfg_arena = std.heap.ArenaAllocator.init(allocator);
    defer lean_cfg_arena.deinit();
    var lean_auto_download: ?bool = null;
    var lean_config_error: ?[]const u8 = null;
    if (@import("metacodes-internal").formal.lean_config.resolve(lean_cfg_arena.allocator(), state_dir)) |resolved| {
        lean_auto_download = resolved.auto_download;
    } else |err| {
        lean_config_error = @errorName(err);
    }
    var report = doctor.run(allocator, .{
        .ripgrep_sha256 = build_options.ripgrep_expected_sha256,
        .tinykg_sha256 = build_options.tinykg_expected_sha256,
        .tinykgd_sha256 = build_options.tinykgd_expected_sha256,
        .formal_kernel_sha256 = build_options.lean_kernel_expected_sha256,
        .project_kernel_sha256 = build_options.lean_kernel_expected_sha256,
        .state_root = state_dir,
        .lean_auto_download = lean_auto_download,
        .lean_config_error = lean_config_error,
    }) catch |err| {
        std.debug.print("error: doctor could not resolve the runtime binaries ({s})\n", .{@errorName(err)});
        return 1;
    };
    const roots = @import("metacodes-internal").util.state_root;
    report.sessions_root = if (roots.resolveSessionsRoot()) |sessions|
        .{ .path = sessions.path, .source = @tagName(roots.SessionsOrigin.of(sessions.source, if (roots.resolve()) |state| state.source else |_| .home)), .err = null }
    else |err|
        .{ .path = null, .source = null, .err = @errorName(err) };
    report.sessions_in_use = if (roots.resolveSessionsRoot()) |sessions|
        @import("metacodes-internal").core.session_migrate.sessionsInUse(sessions.path, if (roots.resolve()) |state| roots.legacyStateRootFor(state, sessions) else |_| null)
    else |_|
        .unknown;
    report.state_root = if (@import("metacodes-internal").util.state_root.resolve()) |resolved|
        .{ .path = resolved.path, .source = resolved.source.label(), .err = null }
    else |err|
        .{ .path = null, .source = null, .err = @errorName(err) };
    const cwd = @import("metacodes-internal").util.fs.getCwd(allocator) catch "";
    defer if (cwd.len > 0) allocator.free(cwd);
    const hash = @import("metacodes-internal").core.transcript.hashCwd(cwd);
    const domain = std.fmt.allocPrint(allocator, "doctor-{s}", .{hash[0..8]}) catch "doctor";
    defer if (!std.mem.eql(u8, domain, "doctor")) allocator.free(domain);
    var kg = @import("metacodes-internal").kg.client.KgClient.init(allocator, .{ .state_root = state_dir, .domain = domain, .io = io }) catch null;
    defer if (kg) |*kclient| kclient.deinit();
    // KG diagnosis is all-or-nothing: KgDiagnosis.deinit frees every field, so
    // no static fallback string may ever be stored in it. OOM → no kg object.
    report.kg = kgDiagnosis(allocator, if (kg) |*kclient| kclient else null, state_dir) catch |err| blk: {
        @import("metacodes-internal").util.log.warn("doctor", "unable to allocate KG diagnosis ({s}); omitting kg object", .{@errorName(err)});
        break :blk null;
    };
    defer report.deinit(allocator);
    var jev_arena = std.heap.ArenaAllocator.init(allocator);
    defer jev_arena.deinit();
    report.jev = jevDiagnosis(jev_arena.allocator(), io, state_dir);
    // `<state root>/.env` judged as a session would judge it (#486), names only.
    var local_config = state_env_mod.load(allocator, state_dir, localConfigAllowlist(allocator)) catch {
        std.debug.print("error: out of memory while reading the local configuration\n", .{});
        return 1;
    };
    defer local_config.deinit();
    report.local_config = localConfigDiagnosis(allocator, &local_config) catch null;
    var version_buf: [version_info.MAX_VERSION_LEN]u8 = undefined;
    report.version = version_info.fullVersion(&version_buf, VERSION, version_info.BuildInfo.fromOptions(build_options));
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (@import("metacodes-internal").platform.paths.selfExeRealPath(&exe_buf)) |exe| report.install_prefix = @import("metacodes-internal").util.state_root.prefixOf(exe);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // A person at a terminal gets the readable report; a pipe, a script and
    // `--plain` keep one line per check, which callers parse.
    const human = !json and !plain and @import("metacodes-internal").platform.terminal.isatty(1);
    const rendered = if (json)
        doctor.writeJson(&out.writer, &report)
    else if (human)
        doctor.writeHuman(&out.writer, &report, .{
            .color = !platform_paths.envIsPresent("NO_COLOR") and !blk: {
                var term_buf: [64]u8 = undefined;
                const term = switch (platform_paths.envRaw("TERM", &term_buf)) {
                    .value => |v| v,
                    else => "",
                };
                break :blk std.mem.eql(u8, term, "dumb");
            },
            .home = platform_paths.homeDir(),
        })
    else
        doctor.writeText(&out.writer, &report);
    rendered catch |err| {
        std.debug.print("error: cannot render the doctor report ({s})\n", .{@errorName(err)});
        return 1;
    };
    dumpWrite(out.written());
    return if (strict and !report.healthy()) 1 else 0;
}
