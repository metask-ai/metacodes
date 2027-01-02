//! `metacodes install`: put the release unit this executable belongs to at a
//! prefix of the user's choosing, as one self-contained, isolated install
//! (doc/INSTALL_DESIGN.md §4).
//!
//! The unit is the directory around the running executable (`<root>/bin/…`)
//! sealed by its `manifest.json` (release/LAYOUT.md, manifest v2). Every file
//! the manifest lists is copied and re-hashed at the destination; nothing else
//! is read from the source tree. The install then gets its own
//! `etc/metacodes/install.json` (util/state_root.zig) and state root, the
//! AgentCore SDK bundle when one is given (`sdk/agentcore/`), and optionally a
//! launcher in a directory on PATH. The installed executable checks itself
//! with `doctor --strict`.
//!
//! Writes happen only under `--prefix`, the state root (where only the
//! `.env.example` template is written, never `.env`), and the `--link`
//! directory. A prefix that holds anything but this product's own install is
//! refused unless `--force`; reinstalling the same version over itself is
//! allowed, and `--upgrade` replaces another version of this product's install
//! (and nothing else) — never with an older one unless `--allow-downgrade`, so
//! an installer that fetches "the latest release" cannot move an install
//! backwards when that label points at an older version. A launcher name held
//! by another metacodes install is reported with that install's prefix and
//! version. Replacing a version removes the files the previous
//! unit's manifest listed and the new one does not; in the state root only
//! the template is rewritten. Install logic lives here, once, for every platform:
//! scripts/install.sh and scripts/install.ps1 only unpack an archive and call
//! this.

const std = @import("std");
const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;
const state_root = @import("metacodes-base").util.state_root;
const state_recovery = @import("metacodes-base").app.state_recovery;
const util_fs = @import("metacodes-base").util.fs;
const release_source = @import("release_source.zig");
const metacode_alias = @import("metacode_alias.zig");
const launcher_script = @import("metacodes-base").app.launcher;
pub const launcherTarget = launcher_script.launcherTarget;
pub const launcherBody = launcher_script.launcherBody;
pub const UpdateSource = release_source.UpdateSource;

pub const SdkChoice = union(enum) {
    keep,
    install: []const u8,
    drop,
};

pub const Options = struct {
    /// Absolute destination prefix.
    prefix: []const u8,
    /// Explicit absolute state root.
    state_dir: ?[]const u8 = null,
    shared_state: bool = false,
    /// Replace a prefix holding a different version or foreign files.
    force: bool = false,
    /// Replace another version of this product's install. Unlike `force` it
    /// never overrides foreign files or someone else's launcher, so an
    /// unattended installer (`curl … | sh`) can pass it on every run.
    upgrade: bool = false,
    /// Let `upgrade` replace a newer version with an older one. Off by default:
    /// the unattended "latest release" path must never downgrade an install.
    allow_downgrade: bool = false,
    sdk: SdkChoice = .keep,
    /// Directory on PATH that receives a launcher for this install.
    link_dir: ?[]const u8 = null,
    /// Launcher name (`metacodes` by default; several installs need several names).
    link_name: []const u8 = "metacodes",
    /// What the record names as this install's update source
    /// (doc/UPDATE_DESIGN.md §3).
    update_source: SourceChoice = .keep,
    /// Run the installed executable's `doctor --strict` (tests switch it off).
    self_check: bool = true,
    verbose: bool = false,
    bundled_models: ?[]const u8 = null,
    known_bundled_models: []const []const u8 = &.{},
    blocks_migration: ?*const fn (std.mem.Allocator, std.Io, []const u8, *std.Io.Writer, bool) bool = null,
    /// The text of `<state root>/.env.example`, the local-configuration
    /// template (#486; `state_env.renderExample`). Written on every install
    /// and upgrade, so it lists the providers of the version installed;
    /// `.env` itself is never created or touched. Null writes none.
    local_config_template: ?[]const u8 = null,
    home: ?[]const u8 = null,
    skip_lean: bool = false,
    no_alias: bool = false,
    no_path: bool = false,
    ensure_user_path: bool = false,
    local_app_data: ?[]const u8 = null,
    metacode_data_dir: ?[]const u8 = null,
    path_env: ?[]const u8 = null,
    launcher_env: ?[]const u8 = null,
    has_sign_in: ?*const fn (std.mem.Allocator, []const u8) bool = null,
    windows_registry: ?metacode_alias.RegistryTarget = null,
    write_alias_override: ?metacode_alias.WriteAliasFn = null,
};

pub const SourceChoice = union(enum) {
    /// The previous record's source (`--release-base` and `--checkout` both
    /// absent): a pre unit keeps the checkout it was built from, and anything
    /// else records the default release base. A fresh install gets the default.
    keep,
    /// `--release-base` (checked by `release_source.parseBase`, never recorded)
    /// or `--checkout` (`release_source.parseCheckout`).
    set: UpdateSource,
};

pub const Error = error{
    NotAReleaseUnit,
    UnsupportedManifest,
    PrefixNotAbsolute,
    StateDirNotAbsolute,
    PrefixOccupied,
    DifferentVersionInstalled,
    NewerVersionInstalled,
    DigestMismatch,
    InvalidSdkBundle,
    LinkOccupied,
    LinkOwnedByAnotherInstall,
    SelfCheckFailed,
    PathTooLong,
    ReplaceRefused,
};

pub const Detail = enum { brief, full, verbose };

pub const Outcome = struct {
    detail: Detail = .full,
    version: []const u8,
    prefix: []const u8,
    executable: []const u8,
    state_root: []const u8,
    files: usize,
    sdk: ?[]const u8 = null,
    launcher: ?[]const u8 = null,
    in_place: bool = false,
    update_source: UpdateSource = .default_release,

    pub fn command(self: Outcome) []const u8 {
        return commandOf(self.launcher orelse return self.executable);
    }
};

pub fn commandOf(launcher: []const u8) []const u8 {
    const name = std.fs.path.basename(launcher);
    if (is_windows and name.len > 4 and std.ascii.endsWithIgnoreCase(name, ".cmd")) return name[0 .. name.len - 4];
    return name;
}

const unit_name = "metacodes-cli";
const unit_schema: u32 = 2;
const sdk_name = "agentcore";
const install_manifest_rel = state_root.manifest_relative_path;
/// `state_env.example_file_name`, beside the `.env` it documents.
const local_config_example = ".env.example";
const max_artifact_bytes = 256 << 20;

pub const FileEntry = struct { path: []const u8, sha256: []const u8 };

/// The members of a unit's `manifest.json` (release/manifest.schema.json)
/// that installing and updating read. A release manifest always carries
/// them all; the defaults only let the unit tests write small ones.
pub const UnitManifest = struct {
    schema_version: u32,
    name: []const u8,
    release: struct { version: []const u8, channel: []const u8 = "" },
    source: struct { commit: []const u8 = "", dirty: bool = false } = .{},
    target: struct { id: []const u8 = "" } = .{},
    build: struct {
        optimize: []const u8 = "",
        strip: ?bool = null,
        tui: ?[]const u8 = null,
    } = .{},
    components: []const Component = &.{},
    files: []const FileEntry,

    pub const Component = struct {
        name: []const u8 = "",
        sha256: []const u8 = "",
    };

    fn leanKernelSha256(self: UnitManifest) ?[]const u8 {
        for (self.components) |component| {
            if (std.mem.eql(u8, component.name, "lean_kernel")) return component.sha256;
        }
        return null;
    }
};

pub const SdkManifest = struct {
    name: []const u8,
    files: []const FileEntry,
};

const InstallRecord = struct {
    schema_version: []const u8,
    version: []const u8 = "",
    state_root: []const u8 = "",
};

/// The record's `update_source`, parsed on its own: a malformed member must
/// never make the rest of the record unreadable, or a reinstall would forget
/// the state root it names.
const RecordSource = struct {
    update_source: ?release_source.Json = null,
};

/// What the installer writes.
const RecordOut = struct {
    schema_version: []const u8,
    version: []const u8,
    state_root: []const u8,
    update_source: ?release_source.Json,
};

/// `source_root` is the unit the running executable belongs to. `arena`
/// owns every returned string.
pub fn run(arena: std.mem.Allocator, io: std.Io, source_root: []const u8, options: Options, log: *std.Io.Writer) !Outcome {
    if (!std.fs.path.isAbsolute(options.prefix)) return error.PrefixNotAbsolute;
    if (options.state_dir) |dir| if (!std.fs.path.isAbsolute(dir)) return error.StateDirNotAbsolute;

    const manifest = readUnitManifest(arena, io, source_root) catch |err| switch (err) {
        error.FileNotFound => return error.NotAReleaseUnit,
        else => return err,
    };
    const version = manifest.release.version;

    const cwd = std.Io.Dir.cwd();
    const in_place = samePath(io, source_root, options.prefix);
    if (!in_place) try checkPrefix(arena, io, options.prefix, version, .{
        .replace_version = options.force or options.upgrade,
        .allow_downgrade = options.allow_downgrade,
        .force = options.force,
    }, log);
    // What the install being replaced shipped, to remove what this one drops.
    const previous: ?UnitManifest = if (in_place) null else readInstalledUnitManifest(arena, io, options.prefix) catch null;
    // Refuse a bad SDK before anything is written.
    const sdk_manifest: ?SdkManifest = switch (options.sdk) {
        .install => |sdk| try readSdkManifest(arena, io, sdk),
        .keep, .drop => null,
    };

    // Everything below names the prefix by its physical path: the installed
    // executable derives its prefix from its own real path, so `/tmp/x` on
    // macOS is `/private/tmp/x` to it, and its doctor must report the same root.
    // An existing prefix may itself be a symlink to a directory, which
    // createDirPath refuses; open it first (following links).
    var created_prefix = false;
    if (cwd.openDir(io, options.prefix, .{})) |opened| {
        var dir = opened;
        dir.close(io);
    } else |err| switch (err) {
        error.FileNotFound => {
            try cwd.createDirPath(io, options.prefix);
            created_prefix = true;
        },
        else => return err,
    }
    const prefix = try realPathAlloc(arena, io, options.prefix);
    const executable = try std.fs.path.join(arena, &.{ prefix, "bin", if (is_windows) "metacodes.exe" else "metacodes" });

    // A launcher name that is taken is refused before any file is written,
    // like a bad SDK: a refusal must not leave a half-replaced install.
    const launcher: ?Launcher = if (options.link_dir) |dir|
        planLauncher(arena, io, dir, options.link_name, executable, options.force, log) catch |err| {
            if (created_prefix) cwd.deleteDir(io, prefix) catch {};
            return err;
        }
    else
        null;

    const sessions_running = if (options.blocks_migration) |blocks| blocks(arena, io, prefix, log, options.verbose) else false;

    // The record first: a copy that fails half way leaves a prefix that the
    // same version may retry without --force.
    const previous_root = if (options.state_dir == null) try previousStateRoot(arena, io, prefix) else null;
    const chosen_root = try chooseStateRoot(arena, options, previous_root, options.home orelse @import("platform").paths.homeDir());
    const legacy_root = try std.fs.path.join(arena, &.{ prefix, "state" });
    const adopts_home = options.state_dir == null and options.shared_state and !(if (previous_root) |root| std.mem.eql(u8, root, chosen_root) else false);
    const journaled: []const []const u8 = journal: {
        if (!adopts_home) break :journal &.{};
        const marker = try std.fs.path.join(arena, &.{ chosen_root, migration_marker });
        const record = readJournal(arena, io, marker, legacy_root) orelse break :journal &.{};
        break :journal record.names;
    };
    const reused_entries: []const []const u8 = if (adopts_home) try heldEntries(arena, io, chosen_root, options.bundled_models, options.known_bundled_models, journaled) else &.{};
    const migration: Migration = if (options.shared_state and std.mem.eql(u8, previous_root orelse "", "state"))
        try migrateLegacyState(arena, io, legacy_root, chosen_root, options.bundled_models, options.known_bundled_models, sessions_running)
    else
        .not_switching;
    const recorded_root = if (migration.keepsLegacyRoot()) "state" else chosen_root;
    const resolved_root = if (std.fs.path.isAbsolute(recorded_root)) recorded_root else try std.fs.path.join(arena, &.{ prefix, recorded_root });
    try util_fs.mkdirParents(resolved_root);
    const had_lean = !in_place and try leanPresent(arena, io, prefix, resolved_root);
    const update_source: UpdateSource = switch (options.update_source) {
        .set => |chosen| recordedSource(chosen),
        .keep => keepUpdateSource(try previousUpdateSource(arena, io, prefix, log), manifest.release.channel),
    };
    const detail: Detail = if (options.verbose) .verbose else if (update_source == .checkout) .full else .brief;
    var discard_buf: [256]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&discard_buf);
    const detail_log = if (detail == .brief) &discarding.writer else log;
    const record = try std.json.Stringify.valueAlloc(arena, RecordOut{
        .schema_version = state_root.manifest_schema,
        .version = version,
        .state_root = recorded_root,
        .update_source = release_source.Json.from(update_source),
    }, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ prefix, "etc", "metacodes" }));
    try util_fs.writeAtomicMode(arena, try std.fs.path.join(arena, &.{ prefix, install_manifest_rel }), try std.fmt.allocPrint(arena, "{s}\n", .{record}), 0o644);

    // The unit's files, each re-hashed where it landed.
    for (manifest.files) |file| {
        try checkRelative(file.path);
        const destination = try std.fs.path.join(arena, &.{ prefix, file.path });
        if (!in_place) {
            const source = try std.fs.path.join(arena, &.{ source_root, file.path });
            try placeFile(arena, io, source, destination);
        }
        try expectDigest(arena, io, destination, file.sha256);
    }
    var removed_count: usize = 0;
    const log_each_removed = detail != .brief;
    if (previous) |old| try removeDropped(arena, io, prefix, old, manifest, log, log_each_removed, &removed_count);
    if (!in_place) removeLegacyTuiCounted(arena, io, prefix, manifest, log, log_each_removed, &removed_count);
    if (!log_each_removed and removed_count > 0) {
        if (removed_count == 1)
            try log.writeAll("removed 1 file from the previous version\n")
        else
            try log.print("removed {d} files from the previous version\n", .{removed_count});
    }
    if (!in_place) {
        try placeFile(arena, io, try std.fs.path.join(arena, &.{ source_root, "manifest.json" }), try std.fs.path.join(arena, &.{ prefix, "manifest.json" }));
    }
    try detail_log.print("installed metacodes {s}: {d} files verified under {s}\n", .{ version, manifest.files.len, prefix });
    const kept_record = if (previous_root) |root| std.mem.eql(u8, root, recorded_root) else false;
    try detail_log.print("state root: {s}{s}\n", .{ resolved_root, if (kept_record) " (kept from the install record)" else "" });
    if (options.local_config_template) |template| {
        const example = try std.fs.path.join(arena, &.{ resolved_root, local_config_example });
        try cwd.writeFile(io, .{ .sub_path = example, .data = template });
        try detail_log.print("local configuration: {s}{c}.env (template: {s})\n", .{ resolved_root, std.fs.path.sep, example });
    }
    switch (update_source) {
        .default_release, .mirror => try detail_log.print("updates from: {s}\n", .{release_source.default_release_base}),
        .checkout => |path| try detail_log.print("updates from: the checkout {s}\n", .{path}),
    }

    var outcome: Outcome = .{
        .detail = detail,
        .version = version,
        .prefix = prefix,
        .executable = executable,
        .state_root = resolved_root,
        .files = manifest.files.len,
        .in_place = in_place,
        .update_source = update_source,
    };

    switch (options.sdk) {
        .install => |bundle| {
            try finishEarlierRemovals(arena, io, prefix, if (options.verbose) log else &discarding.writer);
            outcome.sdk = try installSdk(arena, io, bundle, sdk_manifest.?, prefix, detail_log);
        },
        .drop => try dropSdk(arena, io, prefix, if (options.verbose) log else &discarding.writer),
        .keep => {},
    }
    if (launcher) |plan| outcome.launcher = try writeLauncher(arena, io, plan, detail_log);
    if (!in_place and !manifestHasPath(manifest, lean_kernel_rel)) refreshLean(arena, executable, version, had_lean, options.skip_lean, log, detail_log);
    const recovered = try recoverOrphanedState(arena, io, legacy_root, resolved_root, options.home orelse @import("platform").paths.homeDir(), options.bundled_models, options.known_bundled_models);
    if (options.self_check) try selfCheck(arena, io, outcome, log);
    switch (migration) {
        .not_switching, .nothing_to_move => {},
        .moved => try log.print("moved your settings, sign-in and sessions from {s} to {s}\n", .{ legacy_root, chosen_root }),
        .kept_occupied => try log.print("kept your settings, sign-in and sessions in {s}: {s} already holds another set\n", .{ legacy_root, chosen_root }),
        .kept_failed => |err| try log.print("kept your settings, sign-in and sessions in {s}: moving them to {s} failed ({s})\n", .{ legacy_root, chosen_root, @errorName(err) }),
        .kept_left_behind => |name| try log.print("kept your settings, sign-in and sessions in {s}: {s} could not be moved to {s}\n", .{ legacy_root, name, chosen_root }),
        .kept_running => try log.print("metacodes is running, so your settings, sign-in and sessions stay in {s} this time; close it and run the installer again to move them\n", .{legacy_root}),
        .kept_split => try log.print("moving your settings, sign-in and sessions from {s} to {s} stopped part way, so each folder holds part of them; run the installer again to finish the move\n", .{ legacy_root, chosen_root }),
    }
    if (recovered) |report| if (report.worthSaying()) {
        try report.writeLine(log);
        try log.writeAll("\n");
        if (options.verbose) try report.writeDetails(log);
    };
    if (reused_entries.len > 0 and migration.adoptsHome()) {
        if (detail != .brief) {
            try log.print("using the settings and sign-in already in {s} ({s}), which this install did not write. To start over, move that folder aside and run the installer again. To keep this install's own state instead, run it again with --state-dir {s}\n", .{ chosen_root, try std.mem.join(arena, ", ", reused_entries), legacy_root });
        } else {
            try log.print("using the settings and sign-in already in {s}\n", .{chosen_root});
        }
    }
    metacode_alias.apply(arena, io, .{
        .prefix = prefix,
        .executable = executable,
        .state_root = resolved_root,
        .is_checkout = update_source == .checkout,
        .no_alias = options.no_alias,
        .no_path = options.no_path,
        .link_dir = options.link_dir,
        .link_name = options.link_name,
        .home = options.home,
        .local_app_data = options.local_app_data,
        .metacode_data_dir = options.metacode_data_dir,
        .path_env = options.path_env,
        .launcher_env = options.launcher_env,
        .ensure_user_path = options.ensure_user_path,
        .has_sign_in = options.has_sign_in,
        .windows_registry = options.windows_registry,
        .write_alias_override = options.write_alias_override,
    }, log);
    return outcome;
}

fn recoverOrphanedState(arena: std.mem.Allocator, io: std.Io, legacy_root: []const u8, resolved_root: []const u8, home: ?[]const u8, bundled_models: ?[]const u8, known_bundled_models: []const []const u8) !?state_recovery.Report {
    const home_dir = home orelse return null;
    if (!std.fs.path.isAbsolute(home_dir)) return null;
    const shared = try state_root.legacyDefault(arena, home_dir);
    if (!std.mem.eql(u8, shared, resolved_root)) return null;
    return state_recovery.atInstall(arena, io, legacy_root, shared, .{
        .bundled_models = bundled_models,
        .known_bundled_models = known_bundled_models,
    });
}

fn placeFile(arena: std.mem.Allocator, io: std.Io, source: []const u8, destination: []const u8) !void {
    const pfs = @import("platform").fs;
    const cwd = std.Io.Dir.cwd();
    const staged = try std.fmt.allocPrintSentinel(arena, "{s}.metacodes-new", .{destination}, 0);
    cwd.copyFile(source, cwd, staged, io, .{ .make_path = true }) catch |err| return replaceError(err);
    pfs.replaceFile(staged.ptr, (try arena.dupeZ(u8, destination)).ptr) catch |err| {
        cwd.deleteFile(io, staged) catch {};
        return replaceError(err);
    };
}

fn replaceError(err: anyerror) anyerror {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.InUse, error.FileBusy => error.ReplaceRefused,
        else => err,
    };
}

pub fn failureHint(err: anyerror) []const u8 {
    return switch (err) {
        error.NotAReleaseUnit => "run `metacodes install` from an unpacked release archive, or stage one from source: `zig build kernels:stage --prefix <lean>` then `zig build release:verify -Drelease-layout=true --prefix <u> $(python3 scripts/kernel_pins.py <lean> --archive <archive>)`",
        error.UnsupportedManifest => "the unit's manifest.json is not a metacodes-cli schema 2 release manifest",
        error.PrefixOccupied => "the prefix holds files that are not a metacodes install; choose another or pass --force",
        error.DifferentVersionInstalled => "another metacodes version is installed there; pass --upgrade to replace it (its state is kept), or choose another prefix",
        error.NewerVersionInstalled => "a newer metacodes version is installed there (above); pass --allow-downgrade to replace it with this older one (install.sh --allow-downgrade, install.ps1 -AllowDowngrade), or choose another prefix",
        error.DigestMismatch => "a file does not match the release manifest; the unit is damaged",
        error.InvalidSdkBundle => "--sdk must name an unpacked AgentCore bundle (its manifest.json says \"agentcore\")",
        error.LinkOccupied => "the launcher name is taken by something else; pass --link-name or --force",
        error.LinkOwnedByAnotherInstall => "that launcher belongs to another metacodes install (above). Update that install instead (a development install: scripts/install.sh --dev from its checkout; a release: --prefix <its prefix>), install this one beside it with --link-name <another name>, or pass --force to point the launcher here",
        error.NoHomeDirectory => "--shared-state needs an absolute home directory; set HOME (or USERPROFILE on Windows) or pass --state-dir",
        error.SelfCheckFailed => "the installed metacodes failed its self-check (details above); run the installer again, and if it fails again, report it with those details",
        error.ReplaceRefused => if (is_windows)
            "metacodes is still running from this install, so its files cannot be replaced; close every metacodes window and run the installer again, and if it still fails, restart Windows first"
        else
            "a file in the install folder could not be replaced; make sure you may write to it, then run the installer again",
        else => "",
    };
}

const Migration = union(enum) {
    not_switching,
    nothing_to_move,
    moved,
    kept_occupied,
    kept_failed: anyerror,
    kept_left_behind: []const u8,
    kept_running,
    kept_split,

    fn keepsLegacyRoot(self: Migration) bool {
        return switch (self) {
            .kept_occupied, .kept_failed, .kept_left_behind, .kept_running, .kept_split => true,
            .not_switching, .nothing_to_move, .moved => false,
        };
    }

    fn adoptsHome(self: Migration) bool {
        return switch (self) {
            .not_switching, .nothing_to_move => true,
            .moved, .kept_occupied, .kept_failed, .kept_left_behind, .kept_running, .kept_split => false,
        };
    }
};

const migration_marker = ".metacodes-migration";

const disposable_state_entries = [_][]const u8{
    ".env.example",
    "agentcore",
    "cache",
    "logs",
    migration_marker,
    state_recovery.marker_name,
    state_recovery.recovered_name,
    ".metacodes-models-toml-notice-seen",
    ".metacodes-metask-base-url-notice-seen",
};

const models_file = "models.toml";

const Move = struct { from: []const u8, to: []const u8, discard: bool = false };

fn migrateLegacyState(arena: std.mem.Allocator, io: std.Io, from: []const u8, to: []const u8, bundled_models: ?[]const u8, known_bundled_models: []const []const u8, blocked: bool) !Migration {
    const cwd = std.Io.Dir.cwd();
    const marker = try std.fs.path.join(arena, &.{ to, migration_marker });
    const journal: ?JournalRecord = readJournal(arena, io, marker, from);
    if (try firstHeldEntry(arena, io, from, bundled_models, known_bundled_models, &.{}) == null) {
        if (journal != null) cwd.deleteFile(io, marker) catch {};
        return .nothing_to_move;
    }
    if (try firstHeldEntry(arena, io, to, bundled_models, known_bundled_models, if (journal) |record| record.names else &.{}) != null) return .kept_occupied;
    if (blocked) return .kept_running;
    cwd.createDirPath(io, to) catch |err| return .{ .kept_failed = err };
    var record = Journal.open(arena, io, marker, from, journal) catch |err| return .{ .kept_failed = err };
    var moves: std.ArrayList(Move) = .empty;
    const merged = mergeStateInto(arena, io, from, to, bundled_models, known_bundled_models, &moves, &record);
    record.file.close(io);
    const kept: ?Migration = if (merged) |_|
        (if (firstHeldEntry(arena, io, from, bundled_models, known_bundled_models, &.{})) |left| (if (left) |name| Migration{ .kept_left_behind = name } else null) else |err| Migration{ .kept_failed = err })
    else |err|
        Migration{ .kept_failed = err };
    if (kept) |reason| {
        undoMoves(io, moves.items) catch return .kept_split;
        if (journal != null) return .kept_split;
        cwd.deleteFile(io, marker) catch {};
        return reason;
    }
    for (moves.items) |move| if (move.discard) cwd.deleteFile(io, move.to) catch {};
    cwd.deleteFile(io, marker) catch {};
    cwd.deleteTree(io, from) catch {};
    return .moved;
}

const JournalRecord = struct { names: []const []const u8, complete: u64 };

fn readJournal(arena: std.mem.Allocator, io: std.Io, marker: []const u8, from: []const u8) ?JournalRecord {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, marker, arena, .limited(1 << 20)) catch return null;
    const complete = if (std.mem.lastIndexOfScalar(u8, bytes, '\n')) |last| last + 1 else return null;
    var lines = std.mem.splitScalar(u8, bytes[0 .. complete - 1], '\n');
    if (!std.mem.eql(u8, lines.first(), from)) return null;
    var names: std.ArrayList([]const u8) = .empty;
    while (lines.next()) |line| {
        if (line.len > 0) names.append(arena, line) catch return null;
    }
    return .{ .names = names.items, .complete = complete };
}

const Journal = struct {
    file: std.Io.File,
    end: u64,

    fn open(arena: std.mem.Allocator, io: std.Io, marker: []const u8, from: []const u8, resumed: ?JournalRecord) !Journal {
        const file = try std.Io.Dir.cwd().createFile(io, marker, .{ .truncate = resumed == null, .read = true });
        errdefer file.close(io);
        var journal: Journal = .{ .file = file, .end = 0 };
        if (resumed) |record| {
            try file.setLength(io, record.complete);
            try file.sync(io);
            journal.end = record.complete;
        } else try journal.append(arena, io, from);
        return journal;
    }

    fn append(self: *Journal, arena: std.mem.Allocator, io: std.Io, line: []const u8) !void {
        if (std.mem.indexOfScalar(u8, line, '\n') != null) return error.UnsupportedName;
        const bytes = try std.fmt.allocPrint(arena, "{s}\n", .{line});
        try self.file.writePositionalAll(io, bytes, self.end);
        self.end += bytes.len;
        try self.file.sync(io);
    }
};

fn firstHeldEntry(arena: std.mem.Allocator, io: std.Io, path: []const u8, bundled_models: ?[]const u8, known_bundled_models: []const []const u8, listed: []const []const u8) !?[]const u8 {
    const held = try heldEntries(arena, io, path, bundled_models, known_bundled_models, listed);
    return if (held.len > 0) held[0] else null;
}

fn heldEntries(arena: std.mem.Allocator, io: std.Io, path: []const u8, bundled_models: ?[]const u8, known_bundled_models: []const []const u8, listed: []const []const u8) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
        else => return err,
    };
    defer dir.close(io);
    var held: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    entries: while (try iterator.next(io)) |entry| {
        if (isDisposableStateEntry(entry.name)) continue;
        if (entry.kind == .file and sameEntryName(entry.name, models_file) and
            isBundledModels(arena, io, try std.fs.path.join(arena, &.{ path, entry.name }), bundled_models, known_bundled_models)) continue;
        for (listed) |name| if (sameEntryName(entry.name, name)) continue :entries;
        try held.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, held.items, {}, nameLessThan);
    return held.items;
}

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn isDisposableStateEntry(name: []const u8) bool {
    for (disposable_state_entries) |disposable| {
        if (sameEntryName(name, disposable)) return true;
    }
    return false;
}

fn sameEntryName(name: []const u8, wanted: []const u8) bool {
    return if (is_windows or builtin.os.tag.isDarwin()) std.ascii.eqlIgnoreCase(name, wanted) else std.mem.eql(u8, name, wanted);
}

fn isBundledModels(arena: std.mem.Allocator, io: std.Io, path: []const u8, bundled_models: ?[]const u8, known_bundled_models: []const []const u8) bool {
    var max_len: usize = 0;
    var has_any = false;
    if (bundled_models) |bundled| {
        max_len = @max(max_len, bundled.len);
        has_any = true;
    }
    for (known_bundled_models) |rev| {
        max_len = @max(max_len, rev.len);
        has_any = true;
    }
    if (!has_any) return false;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_len + 1)) catch return false;
    if (bundled_models) |bundled| {
        if (std.mem.eql(u8, bytes, bundled)) return true;
    }
    for (known_bundled_models) |rev| {
        if (std.mem.eql(u8, bytes, rev)) return true;
    }
    return false;
}

fn mergeStateInto(arena: std.mem.Allocator, io: std.Io, from: []const u8, to: []const u8, bundled_models: ?[]const u8, known_bundled_models: []const []const u8, moves: *std.ArrayList(Move), journal: ?*Journal) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, to);
    var names: std.ArrayList([]const u8) = .empty;
    {
        var dir = try cwd.openDir(io, from, .{ .iterate = true });
        defer dir.close(io);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| try names.append(arena, try arena.dupe(u8, entry.name));
    }
    for (names.items) |name| {
        const source = try std.fs.path.join(arena, &.{ from, name });
        const destination = try std.fs.path.join(arena, &.{ to, name });
        const existing = cwd.statFile(io, destination, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                if (journal) |record| try record.append(arena, io, name);
                try cwd.rename(source, cwd, destination, io);
                try moves.append(arena, .{ .from = source, .to = destination });
                continue;
            },
            else => return err,
        };
        const incoming = try cwd.statFile(io, source, .{ .follow_symlinks = false });
        if (existing.kind == .directory and incoming.kind == .directory) {
            try mergeStateInto(arena, io, source, destination, null, &.{}, moves, null);
        } else if (existing.kind == .file and incoming.kind == .file and sameEntryName(name, models_file) and isBundledModels(arena, io, destination, bundled_models, known_bundled_models)) {
            const aside = try std.fmt.allocPrint(arena, "{s}.replaced-{d}", .{ destination, @import("platform").process.currentPid() });
            if (journal) |record| {
                try record.append(arena, io, std.fs.path.basename(aside));
                try record.append(arena, io, name);
            }
            try cwd.rename(destination, cwd, aside, io);
            try moves.append(arena, .{ .from = destination, .to = aside, .discard = true });
            try cwd.rename(source, cwd, destination, io);
            try moves.append(arena, .{ .from = source, .to = destination });
        }
    }
}

fn undoMoves(io: std.Io, moves: []const Move) !void {
    const cwd = std.Io.Dir.cwd();
    var index = moves.len;
    while (index > 0) {
        index -= 1;
        try cwd.rename(moves[index].to, cwd, moves[index].from, io);
    }
}

fn chooseStateRoot(arena: std.mem.Allocator, options: Options, previous_root: ?[]const u8, home: ?[]const u8) ![]const u8 {
    if (options.state_dir) |dir| return dir;
    if (previous_root) |dir| {
        if (!std.mem.eql(u8, dir, "state")) return dir;
    }
    if (!options.shared_state) return "state";
    const home_dir = home orelse return error.NoHomeDirectory;
    if (!std.fs.path.isAbsolute(home_dir)) return error.NoHomeDirectory;
    return state_root.legacyDefault(arena, home_dir);
}

const first_tui_manifest_version: std.SemanticVersion = .{ .major = 0, .minor = 18, .patch = 3 };

fn predatesTuiManifest(version: []const u8) bool {
    const parsed = std.SemanticVersion.parse(version) catch return false;
    const core: std.SemanticVersion = .{ .major = parsed.major, .minor = parsed.minor, .patch = parsed.patch };
    return core.order(first_tui_manifest_version) == .lt;
}

/// The release manifest of the unit (or install) at `root`.
fn readUnitManifestMode(arena: std.mem.Allocator, io: std.Io, root: []const u8, require_tui: bool) !UnitManifest {
    const path = try std.fs.path.join(arena, &.{ root, "manifest.json" });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 << 20));
    const manifest = std.json.parseFromSliceLeaky(UnitManifest, arena, bytes, .{ .ignore_unknown_fields = true }) catch
        return error.UnsupportedManifest;
    if (!std.mem.eql(u8, manifest.name, unit_name) or manifest.schema_version != unit_schema) return error.UnsupportedManifest;
    if (manifest.build.tui) |tui| {
        if (!std.mem.eql(u8, tui, "embedded") and !std.mem.eql(u8, tui, "off")) return error.UnsupportedManifest;
    } else if (require_tui and !predatesTuiManifest(manifest.release.version)) {
        return error.UnsupportedManifest;
    }
    return manifest;
}

pub fn readUnitManifest(arena: std.mem.Allocator, io: std.Io, root: []const u8) !UnitManifest {
    return readUnitManifestMode(arena, io, root, true);
}

pub fn readInstalledUnitManifest(arena: std.mem.Allocator, io: std.Io, root: []const u8) !UnitManifest {
    return readUnitManifestMode(arena, io, root, false);
}

const Replace = struct { replace_version: bool, allow_downgrade: bool, force: bool };

/// A destination is empty, absent, or this product's install of the same
/// version; another version needs `--upgrade` (or `--force`), an older one
/// than installed also `--allow-downgrade` (or `--force`), anything else
/// `--force`.
fn checkPrefix(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, version: []const u8, replace: Replace, log: *std.Io.Writer) !void {
    const force = replace.force;
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, prefix, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var iterator = dir.iterate();
    if (try iterator.next(io) == null) return;

    const record_path = try std.fs.path.join(arena, &.{ prefix, install_manifest_rel });
    const bytes = cwd.readFileAlloc(io, record_path, arena, .limited(64 << 10)) catch |err| switch (err) {
        error.FileNotFound => return if (force or holdsOnlyLeanFiles(io, prefix)) {} else error.PrefixOccupied,
        else => return err,
    };
    const record = std.json.parseFromSliceLeaky(InstallRecord, arena, bytes, .{ .ignore_unknown_fields = true }) catch
        return if (force) {} else error.PrefixOccupied;
    if (!std.mem.eql(u8, record.schema_version, state_root.manifest_schema)) return if (force) {} else error.PrefixOccupied;
    if (std.mem.eql(u8, record.version, version)) return;
    if (!replace.replace_version) return error.DifferentVersionInstalled;
    if (!isOlder(version, record.version)) return;
    if (!force and !replace.allow_downgrade) {
        try log.print("{s} holds metacodes {s}, newer than {s}\n", .{ prefix, record.version, version });
        return error.NewerVersionInstalled;
    }
    try log.print("replacing metacodes {s} with the older {s}\n", .{ record.version, version });
}

/// `candidate` precedes `installed` in semantic-version order (pre-releases
/// before their release, build metadata ignored). Versions that do not parse
/// have no order, and nothing is called a downgrade.
pub fn isOlder(candidate: []const u8, installed: []const u8) bool {
    const a = std.SemanticVersion.parse(candidate) catch return false;
    const b = std.SemanticVersion.parse(installed) catch return false;
    return a.order(b) == .lt;
}

/// The version an install's record names, or null without a readable record.
fn recordedVersion(arena: std.mem.Allocator, io: std.Io, prefix: []const u8) ?[]const u8 {
    const record_path = std.fs.path.join(arena, &.{ prefix, install_manifest_rel }) catch return null;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, record_path, arena, .limited(64 << 10)) catch return null;
    const record = std.json.parseFromSliceLeaky(InstallRecord, arena, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    if (!std.mem.eql(u8, record.schema_version, state_root.manifest_schema) or record.version.len == 0) return null;
    return record.version;
}

/// The state root this prefix's install record names, when it holds a valid
/// record of this product: absolute, or a relative path that stays inside the
/// prefix. Anything else is no root to keep.
fn previousStateRoot(arena: std.mem.Allocator, io: std.Io, prefix: []const u8) !?[]const u8 {
    const record_path = try std.fs.path.join(arena, &.{ prefix, install_manifest_rel });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, record_path, arena, .limited(64 << 10)) catch return null;
    const record = std.json.parseFromSliceLeaky(InstallRecord, arena, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    if (!std.mem.eql(u8, record.schema_version, state_root.manifest_schema) or record.state_root.len == 0) return null;
    if (std.fs.path.isAbsolute(record.state_root)) return record.state_root;
    checkRelative(record.state_root) catch return null;
    return record.state_root;
}

/// The update source the prefix's record names (doc/UPDATE_DESIGN.md §3): the
/// default without a record or without the member; a member that is not a
/// valid source is dropped with a note rather than carried forward.
fn previousUpdateSource(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, log: *std.Io.Writer) !UpdateSource {
    const record_path = try std.fs.path.join(arena, &.{ prefix, install_manifest_rel });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, record_path, arena, .limited(64 << 10)) catch return .default_release;
    return switch (try parseRecordSource(arena, bytes)) {
        .valid => |source| source,
        .invalid => {
            try log.print("ignoring the install record's update_source, which is not a valid source\n", .{});
            return .default_release;
        },
    };
}

const ParsedSource = union(enum) { valid: UpdateSource, invalid };

const Channel = enum { stable, pre };

fn keepUpdateSource(previous: UpdateSource, channel: []const u8) UpdateSource {
    return switch (previous) {
        .checkout => if (std.meta.stringToEnum(Channel, channel) == .stable) .default_release else previous,
        .default_release, .mirror => .default_release,
    };
}

fn recordedSource(chosen: UpdateSource) UpdateSource {
    return switch (chosen) {
        .checkout => chosen,
        .default_release, .mirror => .default_release,
    };
}

fn parseRecordSource(arena: std.mem.Allocator, bytes: []const u8) !ParsedSource {
    const parsed = std.json.parseFromSliceLeaky(RecordSource, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return .invalid,
    };
    const member = parsed.update_source orelse return .{ .valid = .default_release };
    const source = (try member.toSource(arena)) orelse return .invalid;
    return .{ .valid = source };
}

/// An install record as `metacodes update` reads it.
pub const Record = struct {
    version: []const u8,
    state_root: []const u8,
    update_source: UpdateSource,
    /// The record carries an `update_source` member that is not a valid one.
    invalid_update_source: bool = false,
};

/// The record at `<prefix>/etc/metacodes/install.json`.
pub fn readRecord(arena: std.mem.Allocator, io: std.Io, prefix: []const u8) error{ NoInstallRecord, InvalidInstallRecord, OutOfMemory }!Record {
    const record_path = try std.fs.path.join(arena, &.{ prefix, install_manifest_rel });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, record_path, arena, .limited(64 << 10)) catch |err| switch (err) {
        error.FileNotFound => return error.NoInstallRecord,
        error.OutOfMemory => |e| return e,
        else => return error.InvalidInstallRecord,
    };
    const core = std.json.parseFromSliceLeaky(InstallRecord, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.InvalidInstallRecord,
    };
    if (!std.mem.eql(u8, core.schema_version, state_root.manifest_schema) or core.version.len == 0)
        return error.InvalidInstallRecord;
    return switch (try parseRecordSource(arena, bytes)) {
        .valid => |source| .{ .version = core.version, .state_root = core.state_root, .update_source = source },
        .invalid => .{ .version = core.version, .state_root = core.state_root, .update_source = .default_release, .invalid_update_source = true },
    };
}

/// An install as found, before anything changes it (doc/UPDATE_DESIGN.md §4.1
/// step 3).
pub const Measurement = struct {
    record: Record,
    /// Null when `manifest.json` is missing or unreadable, as after an
    /// install that failed before copying it.
    manifest: ?UnitManifest,
    /// The SDK bundle's manifest, when `sdk/agentcore/manifest.json` exists.
    sdk: ?SdkManifest,
    /// The first thing that is not as the record and manifests say; null when
    /// the install is intact: the record names the manifest's version and
    /// every file either manifest lists is present with its digest.
    problem: ?[]const u8,

    pub fn intact(self: Measurement) bool {
        return self.problem == null;
    }

    /// The version to compare against: for an install that is not intact the
    /// higher of the record's and the manifest's, so a half-finished upgrade
    /// is completed rather than undone.
    pub fn installedVersion(self: Measurement) []const u8 {
        const manifest = self.manifest orelse return self.record.version;
        if (isOlder(self.record.version, manifest.release.version)) return manifest.release.version;
        return self.record.version;
    }
};

pub fn measure(arena: std.mem.Allocator, io: std.Io, prefix: []const u8) !Measurement {
    const record = try readRecord(arena, io, prefix);
    var result: Measurement = .{ .record = record, .manifest = null, .sdk = null, .problem = null };
    result.manifest = readInstalledUnitManifest(arena, io, prefix) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => null,
    };
    const sdk_root = try std.fs.path.join(arena, &.{ prefix, "sdk", "agentcore" });
    const sdk_manifest_path = try std.fs.path.join(arena, &.{ sdk_root, "manifest.json" });
    if (std.Io.Dir.cwd().access(io, sdk_manifest_path, .{})) |_| {
        result.sdk = readSdkManifest(arena, io, sdk_root) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => blk: {
                result.problem = "sdk/agentcore/manifest.json is not an AgentCore bundle manifest";
                break :blk null;
            },
        };
    } else |_| {}
    const manifest = result.manifest orelse {
        result.problem = "manifest.json is missing or not a metacodes-cli schema 2 manifest";
        return result;
    };
    if (!std.mem.eql(u8, manifest.release.version, record.version)) {
        result.problem = try std.fmt.allocPrint(arena, "the record names {s} but manifest.json {s}", .{ record.version, manifest.release.version });
        return result;
    }
    if (result.problem != null) return result;
    if (try firstMismatch(arena, io, prefix, manifest.files)) |path| {
        result.problem = try std.fmt.allocPrint(arena, "{s} is missing or does not match the manifest", .{path});
        return result;
    }
    if (result.sdk) |sdk| if (try firstMismatch(arena, io, sdk_root, sdk.files)) |path| {
        result.problem = try std.fmt.allocPrint(arena, "sdk/agentcore/{s} is missing or does not match the SDK manifest", .{path});
    };
    return result;
}

/// The first listed file under `root` that is absent, unreadable or not the
/// listed digest.
pub fn firstMismatch(arena: std.mem.Allocator, io: std.Io, root: []const u8, files: []const FileEntry) !?[]const u8 {
    for (files) |file| {
        checkRelative(file.path) catch return file.path;
        const path = try std.fs.path.join(arena, &.{ root, file.path });
        const digest = fileDigest(io, path) catch return file.path;
        if (!std.mem.eql(u8, &digest, file.sha256)) return file.path;
    }
    return null;
}

pub const fileDigest = @import("metacodes-base").util.file_digest.fileSha256;

const RemoveOps = struct {
    ctx: *anyopaque,
    allow_rename_aside: bool = is_windows,
    pid: ?u64 = null,
    delete_file: *const fn (*anyopaque, std.Io, []const u8) anyerror!void,
    rename_aside: *const fn (*anyopaque, std.Io, []const u8, []const u8) anyerror!void,
    removed_count: ?*usize = null,
    log_removed_files: bool = true,
};

fn defaultDeleteFile(_: *anyopaque, io: std.Io, path: []const u8) anyerror!void {
    try std.Io.Dir.cwd().deleteFile(io, path);
}

fn defaultRenameAside(_: *anyopaque, io: std.Io, from: []const u8, to: []const u8) anyerror!void {
    const cwd = std.Io.Dir.cwd();
    try cwd.rename(from, cwd, to, io);
}

fn isDroppedExecutable(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".exe");
}

fn isLockError(err: anyerror) bool {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.InUse, error.FileBusy => true,
        else => false,
    };
}

const legacy_tui_rel = if (is_windows) "bin/metacodes-tui.exe" else "bin/metacodes-tui";

fn manifestHasPath(manifest: UnitManifest, path: []const u8) bool {
    for (manifest.files) |file| {
        if (std.mem.eql(u8, file.path, path)) return true;
    }
    return false;
}

fn removeFileWithOps(
    arena: std.mem.Allocator,
    io: std.Io,
    prefix: []const u8,
    rel: []const u8,
    log: *std.Io.Writer,
    ops: RemoveOps,
    pid: u64,
) !void {
    const path = try std.fs.path.join(arena, &.{ prefix, rel });
    ops.delete_file(ops.ctx, io, path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            if (ops.allow_rename_aside and isDroppedExecutable(rel) and isLockError(err)) {
                var renamed = false;
                var last_err: anyerror = err;
                for (0..65) |attempt| {
                    const aside = if (attempt == 0)
                        try std.fmt.allocPrint(arena, "{s}.{d}.old", .{ path, pid })
                    else
                        try std.fmt.allocPrint(arena, "{s}.{d}.{d}.old", .{ path, pid, attempt });
                    ops.rename_aside(ops.ctx, io, path, aside) catch |rename_err| {
                        last_err = rename_err;
                        if (rename_err == error.PathAlreadyExists or isLockError(rename_err)) continue;
                        return replaceError(err);
                    };
                    if (attempt == 0) {
                        try log.print("moved {s} aside to {s}.{d}.old (in use; will be removed on the next update)\n", .{ rel, rel, pid });
                    } else {
                        try log.print("moved {s} aside to {s}.{d}.{d}.old (in use; will be removed on the next update)\n", .{ rel, rel, pid, attempt });
                    }
                    renamed = true;
                    break;
                }
                if (!renamed) return replaceError(last_err);
                return;
            }
            return replaceError(err);
        },
    };
    if (ops.removed_count) |count| count.* += 1;
    if (ops.log_removed_files) try log.print("removed {s} (not part of this version)\n", .{rel});
}

fn removeDroppedWithOps(
    arena: std.mem.Allocator,
    io: std.Io,
    prefix: []const u8,
    old: UnitManifest,
    new: UnitManifest,
    log: *std.Io.Writer,
    ops: RemoveOps,
) !void {
    const pid = ops.pid orelse @as(u64, @intCast(@import("platform").process.currentPid()));
    const keep_lean = try leanMatchesManifest(arena, io, prefix, new);
    for (old.files) |file| {
        checkRelative(file.path) catch continue;
        if (manifestHasPath(new, file.path)) continue;
        if (keep_lean and isLeanKernelFile(file.path)) continue;
        try removeFileWithOps(arena, io, prefix, file.path, log, ops, pid);
    }
    removeIfEmpty(io, try std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes" }));
    removeIfEmpty(io, try std.fs.path.join(arena, &.{ prefix, "libexec" }));
}

const lean_kernel_name = if (is_windows) "metacodes-lean-kernel.exe" else "metacodes-lean-kernel";
const lean_kernel_rel = "libexec/metacodes/" ++ lean_kernel_name;
const lean_kernel_files = [_][]const u8{
    lean_kernel_rel,
    lean_kernel_rel ++ ".provenance.json",
    lean_kernel_rel ++ ".build-receipt.json",
};

fn isLeanKernelFile(path: []const u8) bool {
    for (lean_kernel_files) |rel| {
        if (std.mem.eql(u8, path, rel)) return true;
    }
    return false;
}

fn isLeanFileName(name: []const u8) bool {
    for ([_][]const u8{
        lean_kernel_name,
        lean_kernel_name ++ ".provenance.json",
        lean_kernel_name ++ ".build-receipt.json",
        "install.lock",
    }) |owned| {
        if (std.mem.eql(u8, name, owned)) return true;
    }
    return false;
}

fn isLeanDirName(name: []const u8) bool {
    return std.mem.eql(u8, name, "staging") or
        std.mem.eql(u8, name, "downloads") or
        std.mem.startsWith(u8, name, "retired-");
}

fn isLeanTempName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, ".tmp-lean-");
}

fn isLeanOwnedName(name: []const u8) bool {
    return isLeanFileName(name) or isLeanDirName(name) or isLeanTempName(name) or std.mem.endsWith(u8, name, ".old");
}

pub fn hasPrefixLeanFiles(arena: std.mem.Allocator, io: std.Io, prefix: []const u8) bool {
    const libexec_dir = std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes" }) catch return false;
    const libexec_z = arena.dupeZ(u8, libexec_dir) catch return false;
    const st = @import("platform").fs.statNoFollow(libexec_z.ptr) catch return false;
    if (st.kind != .directory) return false;
    var dir = std.Io.Dir.cwd().openDir(io, libexec_dir, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (isLeanFileName(entry.name) or isLeanDirName(entry.name) or isLeanTempName(entry.name)) return true;
    }
    return false;
}

pub fn removePrefixLeanForDowngrade(
    arena: std.mem.Allocator,
    io: std.Io,
    prefix: []const u8,
    target_manifest: UnitManifest,
    log: *std.Io.Writer,
) !bool {
    const keep_kernel = manifestHasPath(target_manifest, lean_kernel_rel) or try leanMatchesManifest(arena, io, prefix, target_manifest);
    const libexec_dir = try std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes" });
    const libexec_z = try arena.dupeZ(u8, libexec_dir);
    const pfs = @import("platform").fs;
    const st = pfs.statNoFollow(libexec_z.ptr) catch return false;
    if (st.kind != .directory) return false;

    var names: std.ArrayList([]const u8) = .empty;
    {
        var dir = std.Io.Dir.cwd().openDir(io, libexec_dir, .{ .iterate = true }) catch return false;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            const removable = if (keep_kernel)
                isLeanDirName(entry.name) or isLeanTempName(entry.name)
            else
                isLeanFileName(entry.name) or isLeanDirName(entry.name) or isLeanTempName(entry.name);
            if (removable) {
                try names.append(arena, try arena.dupe(u8, entry.name));
            }
        }
    }

    var removed = false;
    const cwd = std.Io.Dir.cwd();
    for (names.items) |name| {
        const full = try std.fs.path.join(arena, &.{ libexec_dir, name });
        const full_z = try arena.dupeZ(u8, full);
        const entry_stat = pfs.statNoFollow(full_z.ptr) catch continue;
        if (entry_stat.kind == .directory) {
            if (isLeanDirName(name) or isLeanTempName(name)) {
                cwd.deleteTree(io, full) catch |err| {
                    log.print("warning: could not remove Lean directory {s} after downgrade ({s})\n", .{ full, @errorName(err) }) catch {};
                    continue;
                };
                removed = true;
            }
        } else {
            cwd.deleteFile(io, full) catch |err| {
                log.print("warning: could not remove Lean file {s} after downgrade ({s})\n", .{ full, @errorName(err) }) catch {};
                continue;
            };
            removed = true;
        }
    }
    removeIfEmpty(io, libexec_dir);
    removeIfEmpty(io, try std.fs.path.join(arena, &.{ prefix, "libexec" }));
    return removed;
}

fn onlyEntry(io: std.Io, parent: std.Io.Dir, name: []const u8) ?std.Io.Dir {
    var it = parent.iterate();
    const first = (it.next(io) catch return null) orelse return null;
    if (first.kind != .directory or !std.mem.eql(u8, first.name, name)) return null;
    if ((it.next(io) catch return null) != null) return null;
    return parent.openDir(io, name, .{ .iterate = true }) catch null;
}

fn holdsOnlyLeanFiles(io: std.Io, prefix: []const u8) bool {
    var root = std.Io.Dir.cwd().openDir(io, prefix, .{ .iterate = true }) catch return false;
    defer root.close(io);
    var libexec = onlyEntry(io, root, "libexec") orelse return false;
    defer libexec.close(io);
    var owned = onlyEntry(io, libexec, "metacodes") orelse return false;
    defer owned.close(io);
    var it = owned.iterate();
    while (it.next(io) catch return false) |entry| {
        if (!isLeanOwnedName(entry.name)) return false;
    }
    return true;
}

fn leanMatchesManifest(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, manifest: UnitManifest) !bool {
    const pinned = manifest.leanKernelSha256() orelse return false;
    const digest = fileDigest(io, try std.fs.path.join(arena, &.{ prefix, lean_kernel_rel })) catch return false;
    return std.mem.eql(u8, &digest, pinned);
}

fn leanPresent(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, resolved_state_root: []const u8) !bool {
    const cwd = std.Io.Dir.cwd();
    var candidates: std.ArrayList([]const u8) = .empty;
    try candidates.append(arena, try std.fs.path.join(arena, &.{ prefix, lean_kernel_rel }));
    try candidates.append(arena, try std.fs.path.join(arena, &.{ resolved_state_root, "components", "lean-kernel", "current" }));
    for (candidates.items) |path| {
        if (cwd.access(io, path, .{})) return true else |_| {}
    }
    return false;
}

const LeanStatusJson = struct {
    state: []const u8 = "",
    source: []const u8 = "",
    auto_download: ?bool = null,
    active_rules: bool = false,
};

const lean_install_hint = "run `metacodes lean install` when you are online, or `metacodes lean install --from <archive>` with this release's metacodes-lean-kernel archive";

fn refreshLean(arena: std.mem.Allocator, executable: []const u8, version: []const u8, had_lean: bool, skip: bool, log: *std.Io.Writer, detail_log: *std.Io.Writer) void {
    refreshLeanOrWarn(arena, executable, version, had_lean, skip, log, detail_log) catch |err| {
        if (had_lean) log.print("warning: the Lean component for metacodes {s} was not checked ({s}); {s}\n", .{ version, @errorName(err), lean_install_hint }) catch {};
    };
}

fn refreshLeanOrWarn(arena: std.mem.Allocator, executable: []const u8, version: []const u8, had_lean: bool, skip: bool, log: *std.Io.Writer, detail_log: *std.Io.Writer) !void {
    const process = @import("platform").process;
    const exe_z = try arena.dupeZ(u8, executable);
    const status_argv = [_]?[*:0]const u8{ exe_z.ptr, "lean", "status", "--json", null };
    const status_run = try process.capture(&status_argv, arena, .{ .timeout_ms = 60_000, .inherit_env = true });
    if (status_run.exit_code != 0) return error.LeanStatusFailed;
    const status = std.json.parseFromSliceLeaky(LeanStatusJson, arena, status_run.stdout, .{ .ignore_unknown_fields = true }) catch return error.LeanStatusUnreadable;
    if (std.mem.eql(u8, status.state, "installed_ok")) {
        if (had_lean) try detail_log.print("kept the Lean component: it matches metacodes {s}\n", .{version});
        return;
    }
    if (std.mem.eql(u8, status.source, "env")) {
        try detail_log.writeAll("left the Lean component to METACODES_LEAN_KERNEL_PATH\n");
        return;
    }
    if (!had_lean and !status.active_rules) return;
    if (skip) {
        try log.print("the Lean component for metacodes {s} is not installed (--skip-lean); run `metacodes lean install` when you need it\n", .{version});
        return;
    }
    if (status.auto_download == false) {
        try log.print("the Lean component for metacodes {s} is not installed: lean_kernel.auto_download is false; run `metacodes lean install` when you need it\n", .{version});
        return;
    }
    const install_argv = [_]?[*:0]const u8{ exe_z.ptr, "lean", "install", null };
    const install_run = try process.capture(&install_argv, arena, .{ .timeout_ms = 180_000, .inherit_env = true });
    if (install_run.exit_code == 0) {
        try detail_log.print("installed the Lean component for metacodes {s}\n", .{version});
        return;
    }
    try log.print("warning: the Lean component for metacodes {s} could not be installed ({s}); formal checks fail closed until it is. To repair it, {s}\n", .{ version, firstPrintableLine(arena, install_run.stderr, install_run.stdout), lean_install_hint });
}

fn firstPrintableLine(arena: std.mem.Allocator, primary: []const u8, secondary: []const u8) []const u8 {
    const text = if (std.mem.trim(u8, primary, " \t\r\n").len > 0) primary else secondary;
    var chosen: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (chosen.len == 0) chosen = line;
        if (std.mem.startsWith(u8, line, "error: ")) {
            chosen = line;
            break;
        }
    }
    if (chosen.len == 0) return "no details";
    const clean = arena.alloc(u8, @min(chosen.len, 300)) catch return "no details";
    for (clean, chosen[0..clean.len]) |*out, byte| out.* = if (byte < 0x20 or byte >= 0x7f) '?' else byte;
    return clean;
}

test "firstPrintableLine prefers an error line over preceding progress output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings(
        "error: lean install failed (Timeout): Lean download timed out",
        firstPrintableLine(a, "Preparing the Lean component (0.0 / 5.4 MB)...\nerror: lean install failed (Timeout): Lean download timed out\n", ""),
    );
    try testing.expectEqualStrings("plain failure", firstPrintableLine(a, "", "\n  plain failure  \nsecond\n"));
}

fn removeLegacyTuiWithOps(
    arena: std.mem.Allocator,
    io: std.Io,
    prefix: []const u8,
    rel: []const u8,
    new: UnitManifest,
    log: *std.Io.Writer,
    ops: RemoveOps,
    pid: u64,
) void {
    if (manifestHasPath(new, rel)) return;
    removeFileWithOps(arena, io, prefix, rel, log, ops, pid) catch |err| {
        const path = std.fs.path.join(arena, &.{ prefix, rel }) catch rel;
        log.print("warning: could not remove legacy {s} ({s}); leaving it in place\n", .{ path, @errorName(err) }) catch {};
        log.flush() catch {};
    };
}

fn removeLegacyTuiCounted(
    arena: std.mem.Allocator,
    io: std.Io,
    prefix: []const u8,
    new: UnitManifest,
    log: *std.Io.Writer,
    log_removed_files: bool,
    removed_count: ?*usize,
) void {
    var dummy: u8 = 0;
    const pid = @as(u64, @intCast(@import("platform").process.currentPid()));
    removeLegacyTuiWithOps(arena, io, prefix, legacy_tui_rel, new, log, .{
        .ctx = @ptrCast(&dummy),
        .delete_file = defaultDeleteFile,
        .rename_aside = defaultRenameAside,
        .removed_count = removed_count,
        .log_removed_files = log_removed_files,
    }, pid);
}

pub fn removeLegacyTui(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, new: UnitManifest, log: *std.Io.Writer) void {
    removeLegacyTuiCounted(arena, io, prefix, new, log, true, null);
}

fn removeDropped(
    arena: std.mem.Allocator,
    io: std.Io,
    prefix: []const u8,
    old: UnitManifest,
    new: UnitManifest,
    log: *std.Io.Writer,
    log_removed_files: bool,
    removed_count: ?*usize,
) !void {
    var dummy: u8 = 0;
    try removeDroppedWithOps(arena, io, prefix, old, new, log, .{
        .ctx = @ptrCast(&dummy),
        .delete_file = defaultDeleteFile,
        .rename_aside = defaultRenameAside,
        .removed_count = removed_count,
        .log_removed_files = log_removed_files,
    });
}

test "install removeDropped renames locked dropped files to .old" {
    const State = struct {
        deleted: usize = 0,
        renamed: usize = 0,
        last_to: [std.fs.max_path_bytes]u8 = undefined,
        last_to_len: usize = 0,
    };
    const delete_fn = struct {
        fn call(raw: *anyopaque, _: std.Io, _: []const u8) anyerror!void {
            const state: *State = @ptrCast(@alignCast(raw));
            state.deleted += 1;
            return error.AccessDenied;
        }
    }.call;
    const rename_fn = struct {
        fn call(raw: *anyopaque, _: std.Io, _: []const u8, to: []const u8) anyerror!void {
            const state: *State = @ptrCast(@alignCast(raw));
            state.renamed += 1;
            @memcpy(state.last_to[0..to.len], to);
            state.last_to_len = to.len;
        }
    }.call;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var state: State = .{};
    var log_buf: [256]u8 = undefined;
    var log_writer: std.Io.Writer.Discarding = .init(&log_buf);
    const old: UnitManifest = .{
        .schema_version = 2,
        .name = "metacodes-cli",
        .release = .{ .version = "0.18.0" },
        .files = &.{
            .{ .path = "libexec/metacodes/metacodes-formal-kernel.exe", .sha256 = "0" ** 64 },
            .{ .path = "bin/metacodes.exe", .sha256 = "0" ** 64 },
        },
    };
    const new: UnitManifest = .{
        .schema_version = 2,
        .name = "metacodes-cli",
        .release = .{ .version = "0.19.0" },
        .files = &.{
            .{ .path = "libexec/metacodes/metacodes-lean-kernel.exe", .sha256 = "0" ** 64 },
            .{ .path = "bin/metacodes.exe", .sha256 = "0" ** 64 },
        },
    };
    try removeDroppedWithOps(arena_state.allocator(), testing.io, "/prefix", old, new, &log_writer.writer, .{
        .ctx = @ptrCast(&state),
        .allow_rename_aside = true,
        .delete_file = delete_fn,
        .rename_aside = rename_fn,
    });
    try testing.expectEqual(@as(usize, 1), state.deleted);
    try testing.expectEqual(@as(usize, 1), state.renamed);
    try testing.expect(std.mem.endsWith(u8, state.last_to[0..state.last_to_len], ".old"));
    try testing.expect(std.mem.indexOf(u8, state.last_to[0..state.last_to_len], "metacodes-formal-kernel.exe.") != null);
}

test "install removeDropped suffixes .old when target exists and refuses rename on posix" {
    const State = struct {
        renamed: usize = 0,
        last_to: [std.fs.max_path_bytes]u8 = undefined,
        last_to_len: usize = 0,
    };
    const delete_fn = struct {
        fn call(_: *anyopaque, _: std.Io, _: []const u8) anyerror!void {
            return error.AccessDenied;
        }
    }.call;
    const rename_fn = struct {
        fn call(raw: *anyopaque, _: std.Io, _: []const u8, to: []const u8) anyerror!void {
            const state: *State = @ptrCast(@alignCast(raw));
            state.renamed += 1;
            if (state.renamed == 1) return error.PathAlreadyExists;
            @memcpy(state.last_to[0..to.len], to);
            state.last_to_len = to.len;
        }
    }.call;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const old: UnitManifest = .{
        .schema_version = 2,
        .name = "metacodes-cli",
        .release = .{ .version = "0.18.0" },
        .files = &.{.{ .path = "libexec/metacodes/metacodes-formal-kernel.exe", .sha256 = "0" ** 64 }},
    };
    const new: UnitManifest = .{
        .schema_version = 2,
        .name = "metacodes-cli",
        .release = .{ .version = "0.19.0" },
        .files = &.{.{ .path = "libexec/metacodes/metacodes-lean-kernel.exe", .sha256 = "0" ** 64 }},
    };
    var log_buf: [256]u8 = undefined;
    var log_writer: std.Io.Writer.Discarding = .init(&log_buf);
    var posix_state: State = .{};
    try testing.expectError(error.ReplaceRefused, removeDroppedWithOps(arena_state.allocator(), testing.io, "/prefix", old, new, &log_writer.writer, .{
        .ctx = @ptrCast(&posix_state),
        .allow_rename_aside = false,
        .delete_file = delete_fn,
        .rename_aside = rename_fn,
    }));
    try testing.expectEqual(@as(usize, 0), posix_state.renamed);

    var win_state: State = .{};
    try removeDroppedWithOps(arena_state.allocator(), testing.io, "/prefix", old, new, &log_writer.writer, .{
        .ctx = @ptrCast(&win_state),
        .allow_rename_aside = true,
        .delete_file = delete_fn,
        .rename_aside = rename_fn,
    });
    try testing.expectEqual(@as(usize, 2), win_state.renamed);
    try testing.expect(std.mem.endsWith(u8, win_state.last_to[0..win_state.last_to_len], ".1.old"));
}

test "install removeDropped exhausts 65 rename_aside attempts and returns replaceError" {
    const State = struct {
        attempts: usize = 0,
        rename_err: anyerror,
        expected_from: []const u8,
        first_to: [std.fs.max_path_bytes]u8 = undefined,
        first_to_len: usize = 0,
        last_to: [std.fs.max_path_bytes]u8 = undefined,
        last_to_len: usize = 0,
        unexpected_path: bool = false,
    };
    const delete_fn = struct {
        fn call(_: *anyopaque, _: std.Io, _: []const u8) anyerror!void {
            return error.AccessDenied;
        }
    }.call;
    const rename_fn = struct {
        fn call(raw: *anyopaque, _: std.Io, _: []const u8, to: []const u8) anyerror!void {
            const state: *State = @ptrCast(@alignCast(raw));
            var expected_buf: [std.fs.max_path_bytes]u8 = undefined;
            const expected = if (state.attempts == 0)
                try std.fmt.bufPrint(&expected_buf, "{s}.4242.old", .{state.expected_from})
            else
                try std.fmt.bufPrint(&expected_buf, "{s}.4242.{d}.old", .{ state.expected_from, state.attempts });
            if (!std.mem.eql(u8, expected, to)) state.unexpected_path = true;
            if (state.attempts == 0) {
                @memcpy(state.first_to[0..to.len], to);
                state.first_to_len = to.len;
            }
            @memcpy(state.last_to[0..to.len], to);
            state.last_to_len = to.len;
            state.attempts += 1;
            return state.rename_err;
        }
    }.call;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dropped_rel = "libexec/metacodes/metacodes-formal-kernel.exe";
    const prefix = if (is_windows) "C:\\prefix" else "/prefix";
    const expected_from = try std.fs.path.join(arena, &.{ prefix, dropped_rel });
    const expected_first = try std.fmt.allocPrint(arena, "{s}.4242.old", .{expected_from});
    const expected_last = try std.fmt.allocPrint(arena, "{s}.4242.64.old", .{expected_from});
    const old: UnitManifest = .{
        .schema_version = 2,
        .name = "metacodes-cli",
        .release = .{ .version = "0.18.0" },
        .files = &.{.{ .path = dropped_rel, .sha256 = "0" ** 64 }},
    };
    const new: UnitManifest = .{
        .schema_version = 2,
        .name = "metacodes-cli",
        .release = .{ .version = "0.19.0" },
        .files = &.{.{ .path = "libexec/metacodes/metacodes-lean-kernel.exe", .sha256 = "0" ** 64 }},
    };
    const cases = [_]struct {
        rename_err: anyerror,
        expected_err: anyerror,
    }{
        .{ .rename_err = error.PathAlreadyExists, .expected_err = error.PathAlreadyExists },
        .{ .rename_err = error.AccessDenied, .expected_err = error.ReplaceRefused },
    };
    for (cases) |case| {
        var state: State = .{ .rename_err = case.rename_err, .expected_from = expected_from };
        var log_buf: [256]u8 = undefined;
        var log_writer: std.Io.Writer.Discarding = .init(&log_buf);
        try testing.expectError(case.expected_err, removeDroppedWithOps(arena, testing.io, prefix, old, new, &log_writer.writer, .{
            .ctx = @ptrCast(&state),
            .allow_rename_aside = true,
            .pid = 4242,
            .delete_file = delete_fn,
            .rename_aside = rename_fn,
        }));
        try testing.expectEqual(@as(usize, 65), state.attempts);
        try testing.expect(!state.unexpected_path);
        try testing.expectEqualStrings(expected_first, state.first_to[0..state.first_to_len]);
        try testing.expectEqualStrings(expected_last, state.last_to[0..state.last_to_len]);
    }
}

test "install retry after removeDropped failure recovers to new manifest" {
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const prefix = try std.fs.path.join(a, &.{ root, "prefix" });
    const old_unit = try std.fs.path.join(a, &.{ root, "old-unit" });
    const new_unit = try std.fs.path.join(a, &.{ root, "new-unit" });
    const cwd = std.Io.Dir.cwd();

    const writeUnit = struct {
        fn call(alloc: std.mem.Allocator, dir: []const u8, ver: []const u8, entries: []const struct { rel: []const u8, data: []const u8 }) !void {
            const c = std.Io.Dir.cwd();
            var files: std.ArrayList(FileEntry) = .empty;
            for (entries) |e| {
                const full = try std.fs.path.join(alloc, &.{ dir, e.rel });
                try c.createDirPath(testing.io, std.fs.path.dirname(full).?);
                try c.writeFile(testing.io, .{ .sub_path = full, .data = e.data });
                var d: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(e.data, &d, .{});
                try files.append(alloc, .{ .path = e.rel, .sha256 = try alloc.dupe(u8, &std.fmt.bytesToHex(d, .lower)) });
            }
            const m = try std.json.Stringify.valueAlloc(alloc, .{
                .schema_version = 2,
                .name = "metacodes-cli",
                .release = .{ .version = ver, .channel = "stable" },
                .source = .{ .commit = "0123456789ab", .dirty = false },
                .target = .{ .id = "x86_64-linux-gnu" },
                .build = .{ .tui = "embedded" },
                .files = files.items,
            }, .{ .whitespace = .indent_2 });
            try c.writeFile(testing.io, .{ .sub_path = try std.fs.path.join(alloc, &.{ dir, "manifest.json" }), .data = m });
        }
    }.call;

    try writeUnit(a, old_unit, "0.18.2", &.{
        .{ .rel = "bin/metacodes", .data = "old-bin" },
        .{ .rel = "libexec/metacodes/metacodes-formal-kernel", .data = "old-formal" },
    });
    try writeUnit(a, new_unit, "0.19.0", &.{
        .{ .rel = "bin/metacodes", .data = "new-bin" },
        .{ .rel = "libexec/metacodes/metacodes-lean-kernel", .data = "new-kernel" },
    });
    var log_buf: [1024]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&log_buf);
    _ = try run(a, testing.io, old_unit, .{ .prefix = prefix, .self_check = false }, &discarding.writer);

    const old_formal = try std.fs.path.join(a, &.{ prefix, "libexec", "metacodes", "metacodes-formal-kernel" });
    try cwd.deleteFile(testing.io, old_formal);
    try cwd.createDirPath(testing.io, try std.fs.path.join(a, &.{ old_formal, "blocker" }));
    try testing.expectError(error.IsDir, run(a, testing.io, new_unit, .{ .prefix = prefix, .upgrade = true, .self_check = false }, &discarding.writer));
    const mid_manifest = try readUnitManifest(a, testing.io, prefix);
    try testing.expectEqualStrings("0.18.2", mid_manifest.release.version);

    try cwd.deleteTree(testing.io, old_formal);
    try cwd.writeFile(testing.io, .{ .sub_path = old_formal, .data = "old-formal" });
    _ = try run(a, testing.io, new_unit, .{ .prefix = prefix, .upgrade = true, .self_check = false }, &discarding.writer);
    const final_manifest = try readUnitManifest(a, testing.io, prefix);
    try testing.expectEqualStrings("0.19.0", final_manifest.release.version);
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, old_formal, .{}));
    const new_kernel = try std.fs.path.join(a, &.{ prefix, "libexec", "metacodes", "metacodes-lean-kernel" });
    const kernel_bytes = try cwd.readFileAlloc(testing.io, new_kernel, a, .limited(1024));
    try testing.expectEqualStrings("new-kernel", kernel_bytes);
}

/// The manifest of an unpacked AgentCore SDK bundle.
pub fn readSdkManifest(arena: std.mem.Allocator, io: std.Io, bundle: []const u8) !SdkManifest {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ bundle, "manifest.json" }), arena, .limited(4 << 20)) catch
        return error.InvalidSdkBundle;
    const manifest = std.json.parseFromSliceLeaky(SdkManifest, arena, bytes, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidSdkBundle;
    if (!std.mem.eql(u8, manifest.name, sdk_name)) return error.InvalidSdkBundle;
    for (manifest.files) |file| checkRelative(file.path) catch return error.InvalidSdkBundle;
    return manifest;
}

fn finishEarlierRemovals(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, log: *std.Io.Writer) !void {
    const sdk_parent = try std.fs.path.join(arena, &.{ prefix, "sdk" });
    for (try finishStagedSdks(arena, io, sdk_parent)) |kept| try log.print("kept the AgentCore SDK in {s}: {s}\n", .{ kept.path, kept.reason });
}

fn dropSdk(arena: std.mem.Allocator, io: std.Io, prefix: []const u8, log: *std.Io.Writer) !void {
    const sdk_root = try std.fs.path.join(arena, &.{ prefix, "sdk", "agentcore" });
    const sdk_parent = try std.fs.path.join(arena, &.{ prefix, "sdk" });
    try finishEarlierRemovals(arena, io, prefix, log);
    const removal = removeSdk(arena, io, sdk_parent, sdk_root) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return log.print("kept the AgentCore SDK in {s}: {t}\n", .{ sdk_root, err }),
    };
    switch (removal) {
        .absent => {},
        .kept => |kept| try log.print("kept the AgentCore SDK in {s}: {s}\n", .{ kept.path, kept.reason }),
        .removed => |removed| {
            const mb = @as(f64, @floatFromInt(removed.bytes)) / (1024 * 1024);
            if (removed.left) |dir|
                try log.print("removed the AgentCore SDK a previous install left in {s} ({d:.1} MB); kept {s}, which holds files the SDK did not install; {s}\n", .{ sdk_root, mb, dir, sdk_reinstall_hint })
            else
                try log.print("removed the AgentCore SDK a previous install left in {s} ({d:.1} MB); {s}\n", .{ sdk_root, mb, sdk_reinstall_hint });
        },
    }
}

const SdkKept = struct { path: []const u8, reason: []const u8 };

const SdkRemoval = union(enum) {
    absent,
    kept: SdkKept,
    removed: struct { bytes: u64, left: ?[]const u8 },
};

const sdk_removing_name = ".agentcore-removing";

const sdk_reinstall_hint = if (is_windows)
    "to install it again, run install.ps1 with -Sdk <AgentCore bundle>"
else
    "to install it again, run scripts/install.sh with --sdk <AgentCore bundle>, or --dev --with-sdk from a checkout";

fn removeSdk(arena: std.mem.Allocator, io: std.Io, sdk_parent: []const u8, sdk_root: []const u8) !SdkRemoval {
    const cwd = std.Io.Dir.cwd();
    const root_stat = cwd.statFile(io, sdk_root, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => {
            removeIfEmpty(io, sdk_parent);
            return .absent;
        },
        else => |e| return e,
    };
    if (root_stat.kind != .directory) return .{ .kept = .{ .path = sdk_root, .reason = "it is a link, not the folder an installer wrote" } };
    const manifest = readSdkManifest(arena, io, sdk_root) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            cwd.deleteDir(io, sdk_root) catch return .{ .kept = .{ .path = sdk_root, .reason = "it holds no AgentCore SDK manifest" } };
            removeIfEmpty(io, sdk_parent);
            return .absent;
        },
    };
    const bytes = switch (try sdkUse(arena, io, sdk_root, manifest)) {
        .unused => |size| size,
        .in_use => |reason| return .{ .kept = .{ .path = sdk_root, .reason = reason } },
    };
    const staged = (try freeStagingPath(arena, io, sdk_parent)) orelse
        return .{ .kept = .{ .path = sdk_root, .reason = "earlier removals left too many folders beside it" } };
    try std.Io.Dir.rename(cwd, sdk_root, cwd, staged, io);
    var deletion: SdkDeletion = .{};
    const left = deleteSdkFiles(arena, io, staged, manifest, &deletion) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return .{ .kept = try restoreStaged(arena, io, staged, sdk_root, deletion, err) },
    };
    if (left) |rel| {
        std.Io.Dir.rename(cwd, staged, cwd, sdk_root, io) catch return .{ .removed = .{ .bytes = bytes, .left = staged } };
        return .{ .removed = .{ .bytes = bytes, .left = try std.fs.path.join(arena, &.{ sdk_root, rel }) } };
    }
    removeIfEmpty(io, sdk_parent);
    return .{ .removed = .{ .bytes = bytes, .left = null } };
}

const SdkDeletion = struct { at: ?[]const u8 = null, removed: usize = 0 };

fn deletionFailure(arena: std.mem.Allocator, deletion: SdkDeletion, err: anyerror) ![]const u8 {
    const at = try arena.dupe(u8, deletion.at orelse "the folder");
    std.mem.replaceScalar(u8, at, '/', std.fs.path.sep);
    return std.fmt.allocPrint(arena, "{s} could not be removed ({t})", .{ at, err });
}

fn restoreStaged(arena: std.mem.Allocator, io: std.Io, staged: []const u8, sdk_root: []const u8, deletion: SdkDeletion, err: anyerror) !SdkKept {
    const cwd = std.Io.Dir.cwd();
    const failed = try deletionFailure(arena, deletion, err);
    const free = if (cwd.access(io, sdk_root, .{ .follow_symlinks = false })) false else |e| e == error.FileNotFound;
    if (free) {
        if (std.Io.Dir.rename(cwd, staged, cwd, sdk_root, io)) {
            if (deletion.removed == 0) return .{ .path = sdk_root, .reason = failed };
            return .{ .path = sdk_root, .reason = try std.fmt.allocPrint(arena, "{s}; {d} of its files {s} removed before it", .{ failed, deletion.removed, if (deletion.removed == 1) "was" else "were" }) };
        } else |_| {}
    }
    return .{ .path = staged, .reason = try std.fmt.allocPrint(arena, "{s}; the next install finishes removing it", .{failed}) };
}

fn freeStagingPath(arena: std.mem.Allocator, io: std.Io, sdk_parent: []const u8) !?[]const u8 {
    var attempt: usize = 1;
    while (attempt <= 100) : (attempt += 1) {
        const name = if (attempt == 1) sdk_removing_name else try std.fmt.allocPrint(arena, "{s}-{d}", .{ sdk_removing_name, attempt });
        const path = try std.fs.path.join(arena, &.{ sdk_parent, name });
        std.Io.Dir.cwd().access(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return path,
            else => |e| return e,
        };
    }
    return null;
}

fn finishStagedSdks(arena: std.mem.Allocator, io: std.Io, sdk_parent: []const u8) ![]const SdkKept {
    var names: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList(SdkKept) = .empty;
    list: {
        var dir = std.Io.Dir.cwd().openDir(io, sdk_parent, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => break :list,
            else => {
                try kept.append(arena, .{ .path = sdk_parent, .reason = try std.fmt.allocPrint(arena, "{t}", .{err}) });
                break :list;
            },
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch |err| {
            try kept.append(arena, .{ .path = sdk_parent, .reason = try std.fmt.allocPrint(arena, "{t}", .{err}) });
            break :list;
        }) |entry| {
            if (isStagingName(entry.name)) try names.append(arena, try arena.dupe(u8, entry.name));
        }
    }
    for (names.items) |name| {
        const staged = try std.fs.path.join(arena, &.{ sdk_parent, name });
        const reason = finishStagedSdk(arena, io, staged) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => try std.fmt.allocPrint(arena, "{t}", .{err}),
        };
        if (reason) |why| try kept.append(arena, .{ .path = staged, .reason = why });
    }
    return kept.items;
}

fn isStagingName(name: []const u8) bool {
    if (std.mem.eql(u8, name, sdk_removing_name)) return true;
    if (!std.mem.startsWith(u8, name, sdk_removing_name ++ "-")) return false;
    const number = name[sdk_removing_name.len + 1 ..];
    if (number.len == 0) return false;
    for (number) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn finishStagedSdk(arena: std.mem.Allocator, io: std.Io, staged: []const u8) !?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    const stat = try cwd.statFile(io, staged, .{ .follow_symlinks = false });
    if (stat.kind != .directory) return "it is not a folder an installer wrote";
    const manifest = readSdkManifest(arena, io, staged) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            cwd.deleteDir(io, staged) catch return "it holds files the SDK did not install";
            return null;
        },
    };
    var deletion: SdkDeletion = .{};
    const left = deleteSdkFiles(arena, io, staged, manifest, &deletion) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return try deletionFailure(arena, deletion, err),
    };
    if (left) |_| return "it holds files the SDK did not install";
    return null;
}

fn deleteSdkFiles(arena: std.mem.Allocator, io: std.Io, root: []const u8, manifest: SdkManifest, deletion: *SdkDeletion) !?[]const u8 {
    for (try imagesFirst(arena, manifest.files)) |file| {
        deletion.at = file.path;
        if (try unlinkSdkFile(arena, io, root, file.path)) deletion.removed += 1;
    }
    const left = try removeSdkDirs(arena, io, root, manifest, deletion);
    deletion.at = "manifest.json";
    _ = try unlinkSdkFile(arena, io, root, "manifest.json");
    if (left) |rel| return rel;
    deletion.at = null;
    std.Io.Dir.cwd().deleteDir(io, root) catch |err| switch (err) {
        error.DirNotEmpty => return ".",
        error.FileNotFound => {},
        else => |e| return e,
    };
    return null;
}

fn removeIfEmpty(io: std.Io, dir: []const u8) void {
    std.Io.Dir.cwd().deleteDir(io, dir) catch {};
}

fn imagesFirst(arena: std.mem.Allocator, files: []const FileEntry) error{OutOfMemory}![]const FileEntry {
    var ordered: std.ArrayList(FileEntry) = try .initCapacity(arena, files.len);
    for (files) |file| if (isImage(file.path)) ordered.appendAssumeCapacity(file);
    for (files) |file| if (!isImage(file.path)) ordered.appendAssumeCapacity(file);
    return ordered.items;
}

fn isImage(path: []const u8) bool {
    const name = std.fs.path.basenamePosix(path);
    return std.ascii.endsWithIgnoreCase(name, ".dll") or std.ascii.endsWithIgnoreCase(name, ".exe") or
        std.mem.endsWith(u8, name, ".dylib") or std.mem.endsWith(u8, name, ".so") or std.mem.indexOf(u8, name, ".so.") != null;
}

fn unlinkSdkFile(arena: std.mem.Allocator, io: std.Io, root: []const u8, rel: []const u8) !bool {
    const cwd = std.Io.Dir.cwd();
    const path = try std.fs.path.join(arena, &.{ root, rel });
    const stat = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    if (stat.kind != .file or stat.nlink > 1) return false;
    cwd.deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

fn removeSdkDirs(arena: std.mem.Allocator, io: std.Io, sdk_root: []const u8, manifest: SdkManifest, deletion: *SdkDeletion) !?[]const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    for (manifest.files) |file| {
        var dir = std.fs.path.dirnamePosix(file.path);
        while (dir) |d| : (dir = std.fs.path.dirnamePosix(d)) {
            for (dirs.items) |seen| {
                if (std.mem.eql(u8, seen, d)) break;
            } else try dirs.append(arena, d);
        }
    }
    std.mem.sort([]const u8, dirs.items, {}, deeperFirst);
    var left: ?[]const u8 = null;
    for (dirs.items) |rel| {
        deletion.at = rel;
        const path = try std.fs.path.join(arena, &.{ sdk_root, rel });
        std.Io.Dir.cwd().deleteDir(io, path) catch |err| switch (err) {
            error.DirNotEmpty => {
                if (left == null) left = rel;
            },
            error.FileNotFound => {},
            else => |e| return e,
        };
    }
    return left;
}

fn deeperFirst(_: void, a: []const u8, b: []const u8) bool {
    const da = std.mem.count(u8, a, "/");
    const db = std.mem.count(u8, b, "/");
    if (da != db) return da > db;
    return std.mem.lessThan(u8, a, b);
}

const SdkUse = union(enum) {
    unused: u64,
    in_use: []const u8,
};

fn sdkUse(arena: std.mem.Allocator, io: std.Io, sdk_root: []const u8, manifest: SdkManifest) !SdkUse {
    return sdkUseScan(arena, io, sdk_root, manifest) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => .{ .in_use = try std.fmt.allocPrint(arena, "could not read it ({t})", .{err}) },
    };
}

fn sdkUseScan(arena: std.mem.Allocator, io: std.Io, sdk_root: []const u8, manifest: SdkManifest) !SdkUse {
    const process_scan = @import("platform").process_scan;
    var dir = try std.Io.Dir.cwd().openDir(io, sdk_root, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var size: u64 = 0;
    var files: std.ArrayList([:0]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        const rel = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, rel, std.fs.path.sep, '/');
        switch (entry.kind) {
            .directory => continue,
            .file => {},
            .sym_link => return .{ .in_use = try std.fmt.allocPrint(arena, "{s} is a link", .{rel}) },
            else => return .{ .in_use = try std.fmt.allocPrint(arena, "{s} is not part of the SDK", .{rel}) },
        }
        const listed = for (manifest.files) |file| {
            if (std.mem.eql(u8, file.path, rel)) break true;
        } else std.mem.eql(u8, rel, "manifest.json");
        if (!listed) return .{ .in_use = try std.fmt.allocPrint(arena, "{s} is not part of the SDK", .{rel}) };
        const stat = try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false });
        if (stat.nlink > 1) return .{ .in_use = try std.fmt.allocPrint(arena, "{s} has another hard link", .{rel}) };
        size += stat.size;
        try files.append(arena, try std.fs.path.joinZ(arena, &.{ sdk_root, entry.path }));
    }
    const holder = process_scan.openUnder(arena, io, sdk_root, files.items) catch |err| return .{ .in_use = switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unsupported => "this system cannot tell whether a process has it open",
        error.ScanFailed => "could not check whether a process has its files open",
    } };
    if (holder) |held| {
        const rel = if (held.path.len > sdk_root.len and std.mem.startsWith(u8, held.path, sdk_root)) held.path[sdk_root.len + 1 ..] else held.path;
        return .{ .in_use = if (held.pid == 0)
            try std.fmt.allocPrint(arena, "{s} is open in another process", .{rel})
        else
            try std.fmt.allocPrint(arena, "{s} is open in process {d}", .{ rel, held.pid }) };
    }
    const running = process_scan.listUnder(arena, io, sdk_root) catch return .{ .in_use = "could not check which processes run from it" };
    if (running.len > 0) return .{ .in_use = try std.fmt.allocPrint(arena, "process {d} runs {s}", .{ running[0].pid, running[0].exe }) };
    return .{ .unused = size };
}

fn installSdk(arena: std.mem.Allocator, io: std.Io, bundle: []const u8, manifest: SdkManifest, prefix: []const u8, log: *std.Io.Writer) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const destination_root = try std.fs.path.join(arena, &.{ prefix, "sdk", "agentcore" });
    // Replace a previous SDK wholesale: a stale header beside a new library is
    // worse than none.
    cwd.deleteTree(io, destination_root) catch {};
    for (manifest.files) |file| {
        const destination = try std.fs.path.join(arena, &.{ destination_root, file.path });
        try cwd.copyFile(try std.fs.path.join(arena, &.{ bundle, file.path }), cwd, destination, io, .{ .make_path = true });
        try expectDigest(arena, io, destination, file.sha256);
    }
    try cwd.copyFile(
        try std.fs.path.join(arena, &.{ bundle, "manifest.json" }),
        cwd,
        try std.fs.path.join(arena, &.{ destination_root, "manifest.json" }),
        io,
        .{ .make_path = true },
    );
    try log.print("AgentCore SDK: {s} ({d} files verified)\n", .{ destination_root, manifest.files.len });
    return destination_root;
}

const Launcher = struct {
    dir: []const u8,
    path: []const u8,
    body: []const u8,
    /// A symlink sits at `path` and `--force` allows replacing it.
    replace_symlink: bool,
};

/// A launcher, not a symlink: the executable finds its kernels, TinyKG and
/// install.json beside its own physical path either way, but a script keeps
/// working when the directory it sits in is copied or synced. Decides without
/// writing whether the name is free: absent, or this install's own launcher
/// (byte for byte, or one `metacodes install` wrote for this executable in
/// another form). Another metacodes install's launcher is named in `log`.
fn planLauncher(arena: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8, executable: []const u8, force: bool, log: *std.Io.Writer) !Launcher {
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\") != null) return error.LinkOccupied;
    const file_name = if (is_windows) try std.fmt.allocPrint(arena, "{s}.cmd", .{name}) else name;
    const path = try std.fs.path.join(arena, &.{ dir, file_name });
    const body = try launcherBody(arena, executable);
    const pfs = @import("platform").fs;
    const path_z = try arena.dupeZ(u8, path);
    // Never write through a symlink: `~/.local/bin/metacodes -> <a build>` is
    // common, and following it would overwrite that binary with this script.
    if (pfs.isSymlink(path_z.ptr)) {
        if (!force) return error.LinkOccupied;
        return .{ .dir = dir, .path = path, .body = body, .replace_symlink = true };
    }
    if (std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 10))) |existing| {
        if (!std.mem.eql(u8, existing, body) and !force) {
            const target = (try launcherTarget(arena, existing)) orelse return error.LinkOccupied;
            const target_bin = std.fs.path.dirname(target) orelse return error.LinkOccupied;
            const own_bin = std.fs.path.dirname(executable) orelse return error.LinkOccupied;
            // This install's own launcher, written in another form: replace it.
            if (!samePath(io, target_bin, own_bin)) {
                const other_prefix = std.fs.path.dirname(target_bin) orelse target_bin;
                if (recordedVersion(arena, io, other_prefix)) |other_version| {
                    try log.print("{s} runs the metacodes {s} install at {s}\n", .{ path, other_version, other_prefix });
                } else {
                    try log.print("{s} runs {s}, which has no metacodes install record (removed?)\n", .{ path, target });
                }
                return error.LinkOwnedByAnotherInstall;
            }
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        // Something large sits there (a binary, not a launcher).
        error.StreamTooLong => if (!force) return error.LinkOccupied,
        else => return err,
    }
    return .{ .dir = dir, .path = path, .body = body, .replace_symlink = false };
}

fn writeLauncher(arena: std.mem.Allocator, io: std.Io, plan: Launcher, log: *std.Io.Writer) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const pfs = @import("platform").fs;
    const path_z = try arena.dupeZ(u8, plan.path);
    if (plan.replace_symlink) pfs.unlinkPath(path_z.ptr) catch return error.LinkOccupied;
    try cwd.createDirPath(io, plan.dir);
    try cwd.writeFile(io, .{ .sub_path = plan.path, .data = plan.body });
    if (!is_windows) _ = pfs.chmod(path_z.ptr, 0o755);
    try log.print("launcher: {s}\n", .{plan.path});
    return plan.path;
}

/// The installed executable vouches for itself: every runtime asset resolves
/// adjacent and matches, and the state root comes from this install's record.
const lean_kernel_warning =
    "warning: the Lean formal-verification kernel is unavailable or invalid; formal verification is disabled for this install (run 'metacodes doctor' for details, or rerun 'metacodes update' / reinstall to repair)\n";

fn selfCheck(arena: std.mem.Allocator, io: std.Io, outcome: Outcome, log: *std.Io.Writer) !void {
    const process = @import("platform").process;
    const exe_z = try arena.dupeZ(u8, outcome.executable);
    const argv = [_]?[*:0]const u8{ exe_z.ptr, "doctor", "--strict", null };
    const captured = process.capture(&argv, arena, .{ .timeout_ms = 120_000, .inherit_env = false }) catch |err| {
        try log.print("the installed metacodes could not run its self-check (doctor --strict): {s}\n", .{@errorName(err)});
        return error.SelfCheckFailed;
    };
    const verdict = blk: {
        const initial = judgeDoctor(captured, outcome.state_root);
        if (initial != .failed or captured.exit_code != 1) break :blk initial;
        const json_argv = [_]?[*:0]const u8{ exe_z.ptr, "doctor", "--json", "--strict", null };
        const json_captured = process.capture(&json_argv, arena, .{ .timeout_ms = 120_000, .inherit_env = false }) catch break :blk initial;
        break :blk judgeKernelOnlyDoctorJson(arena, json_captured.exit_code, json_captured.stdout, outcome.state_root) orelse initial;
    };
    switch (verdict) {
        .ok, .env_override => switch (outcome.detail) {
            .brief => {},
            .full => try log.writeAll("doctor: ok\n"),
            .verbose => try log.writeAll(captured.stdout),
        },
        .kernel_warning, .env_override_kernel_warning => {
            if (outcome.detail == .verbose) try log.writeAll(captured.stdout);
            try log.writeAll(lean_kernel_warning);
        },
        .failed, .wrong_root => if (outcome.detail == .brief) {
            const report = try doctorReportPath(arena);
            var text: std.Io.Writer.Allocating = .init(arena);
            try writeDoctorOutput(&text.writer, captured);
            if (verdict == .wrong_root) try writeWrongRoot(&text.writer, verdict.wrong_root, outcome.state_root);
            std.Io.Dir.cwd().writeFile(io, .{ .sub_path = report, .data = text.written(), .flags = .{ .exclusive = true } }) catch {
                try log.writeAll(text.written());
                return error.SelfCheckFailed;
            };
            try log.print("the installed metacodes failed its self-check; the details are in {s}\n", .{report});
            return error.SelfCheckFailed;
        } else try writeDoctorOutput(log, captured),
    }
    switch (verdict) {
        .ok, .kernel_warning => {},
        .env_override => |path| try log.print("note: METACODES_HOME ({s}) overrides this install's state root while it is set\n", .{path}),
        .env_override_kernel_warning => |path| try log.print("note: METACODES_HOME ({s}) overrides this install's state root while it is set\n", .{path}),
        .failed => return error.SelfCheckFailed,
        .wrong_root => |reported| {
            try writeWrongRoot(log, reported, outcome.state_root);
            return error.SelfCheckFailed;
        },
    }
}

fn writeWrongRoot(w: *std.Io.Writer, reported: StateRootLine, expected: []const u8) !void {
    try w.print("the installed doctor resolved state_root {s} (source={s}), expected {s} from the install record\n", .{ reported.path, reported.source, expected });
}

fn doctorReportPath(arena: std.mem.Allocator) ![]const u8 {
    const name = try std.fmt.allocPrint(arena, "metacodes-install-{d}.log", .{@import("platform").process.currentPid()});
    return std.fs.path.join(arena, &.{ @import("platform").paths.tempDir(), name });
}

const DoctorVerdict = union(enum) {
    ok,
    env_override: []const u8,
    kernel_warning,
    env_override_kernel_warning: []const u8,
    failed,
    wrong_root: StateRootLine,
};

const DoctorJsonCheck = struct {
    name: []const u8,
    resolved_path: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    expected_sha256: ?[]const u8 = null,
    match: ?bool = null,
    source: ?[]const u8 = null,
    provenance: ?bool = null,
    state: ?[]const u8 = null,
};

const DoctorJsonStateRoot = struct {
    path: ?[]const u8 = null,
    source: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
};

const DoctorJsonReport = struct {
    checks: []const DoctorJsonCheck,
    state_root: ?DoctorJsonStateRoot = null,
};

fn isKernelDoctorCheck(name: []const u8) bool {
    return std.mem.eql(u8, name, "formal_kernel") or std.mem.eql(u8, name, "project_kernel");
}

fn doctorJsonCheckFailed(check: DoctorJsonCheck) bool {
    if (isKernelDoctorCheck(check.name)) {
        if (check.state) |st| {
            if (std.mem.eql(u8, st, "not_installed") or
                std.mem.eql(u8, st, "disabled_by_config") or
                std.mem.eql(u8, st, "downloading"))
            {
                return check.resolved_path != null or check.source != null;
            }
            if (std.mem.eql(u8, st, "corrupt") or
                std.mem.eql(u8, st, "digest_mismatch") or
                std.mem.eql(u8, st, "env_override"))
            {
                return true;
            }
            if (std.mem.eql(u8, st, "legacy_env_warning")) {
                if (check.resolved_path == null and check.source == null) return false;
            } else if (!std.mem.eql(u8, st, "installed_ok")) {
                return true;
            }
        }
    }
    if (check.resolved_path == null) {
        if (check.source != null) return true;
        const optional = isKernelDoctorCheck(check.name) or std.mem.eql(u8, check.name, "tinykgd");
        return !optional or check.expected_sha256 != null;
    }
    if (check.expected_sha256 != null and check.match != true) return true;
    if (check.match) |matched| if (!matched) return true;
    if (check.provenance) |valid| if (!valid) return true;
    if (isKernelDoctorCheck(check.name) and check.provenance != true) return true;
    return false;
}

fn judgeKernelOnlyDoctorJson(arena: std.mem.Allocator, exit_code: i32, stdout: []const u8, state_root_path: []const u8) ?DoctorVerdict {
    if (exit_code != 1) return null;
    const parsed = std.json.parseFromSlice(DoctorJsonReport, arena, stdout, .{ .ignore_unknown_fields = true }) catch return null;
    const state = parsed.value.state_root orelse return null;
    if (state.@"error" != null) return null;
    const root_path = state.path orelse return null;
    const root_source = state.source orelse return null;
    const env_override_path: ?[]const u8 = if (std.mem.eql(u8, root_source, "install") and std.mem.eql(u8, root_path, state_root_path))
        null
    else if (is_windows and std.mem.eql(u8, root_source, "env"))
        root_path
    else
        return null;
    if (parsed.value.checks.len != 5) return null;
    var seen = [_]bool{false} ** 5;
    var kernel_failed = false;
    for (parsed.value.checks) |check| {
        const slot: usize = if (std.mem.eql(u8, check.name, "ripgrep"))
            0
        else if (std.mem.eql(u8, check.name, "tinykg"))
            1
        else if (std.mem.eql(u8, check.name, "formal_kernel"))
            2
        else if (std.mem.eql(u8, check.name, "project_kernel"))
            3
        else if (std.mem.eql(u8, check.name, "tinykgd"))
            4
        else
            return null;
        if (seen[slot]) return null;
        seen[slot] = true;
        if (doctorJsonCheckFailed(check)) {
            if (!isKernelDoctorCheck(check.name)) return null;
            kernel_failed = true;
        }
    }
    for (seen) |present| if (!present) return null;
    if (!kernel_failed) return null;
    if (env_override_path) |path| return .{ .env_override_kernel_warning = path };
    return .kernel_warning;
}

fn judgeDoctor(captured: @import("platform").process.Captured, state_root_path: []const u8) DoctorVerdict {
    if (captured.exit_code != 0) return .failed;
    const reported = parseStateRootLine(captured.stdout) orelse return .failed;
    if (std.mem.eql(u8, reported.source, "install") and std.mem.eql(u8, reported.path, state_root_path)) return .ok;
    // Windows always hands the child the caller's environment, so an exported
    // METACODES_HOME legitimately wins there; POSIX must read the record.
    if (is_windows and std.mem.eql(u8, reported.source, "env")) return .{ .env_override = reported.path };
    return .{ .wrong_root = reported };
}

fn writeDoctorOutput(log: *std.Io.Writer, captured: @import("platform").process.Captured) !void {
    try log.print("doctor --strict exited with {d}:\n", .{captured.exit_code});
    try log.writeAll(captured.stdout);
    if (captured.stderr.len > 0) try log.writeAll(captured.stderr);
}

const StateRootLine = struct { path: []const u8, source: []const u8 };

/// `state_root <path> source=<source> error=<error>` from `doctor` text output.
fn parseStateRootLine(text: []const u8) ?StateRootLine {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, "state_root ")) continue;
        const rest = line["state_root ".len..];
        const source_at = std.mem.lastIndexOf(u8, rest, " source=") orelse return null;
        const after = rest[source_at + " source=".len ..];
        const source_end = std.mem.indexOfScalar(u8, after, ' ') orelse after.len;
        return .{ .path = rest[0..source_at], .source = after[0..source_end] };
    }
    return null;
}

fn realPathAlloc(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(io, &buffer);
    return arena.dupe(u8, buffer[0..len]);
}

fn expectDigest(arena: std.mem.Allocator, io: std.Io, path: []const u8, expected: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_artifact_bytes));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &hex, expected)) return error.DigestMismatch;
}

/// A manifest path stays inside its root.
fn checkRelative(path: []const u8) !void {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return error.UnsupportedManifest;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return error.UnsupportedManifest;
}

fn samePath(io: std.Io, a: []const u8, b: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    var a_dir = cwd.openDir(io, a, .{}) catch return false;
    defer a_dir.close(io);
    var b_dir = cwd.openDir(io, b, .{}) catch return false;
    defer b_dir.close(io);
    var a_buf: [std.fs.max_path_bytes]u8 = undefined;
    var b_buf: [std.fs.max_path_bytes]u8 = undefined;
    const a_len = a_dir.realPath(io, &a_buf) catch return false;
    const b_len = b_dir.realPath(io, &b_buf) catch return false;
    return std.mem.eql(u8, a_buf[0..a_len], b_buf[0..b_len]);
}

// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",

    fn init(self: *Fixture) !void {
        self.tmp = testing.tmpDir(.{});
        const len = try self.tmp.dir.realPath(testing.io, &self.root_buf);
        self.root = self.root_buf[0..len];
    }

    fn path(self: *const Fixture, arena: std.mem.Allocator, rel: []const u8) ![]const u8 {
        const native = try arena.dupe(u8, rel);
        if (is_windows) std.mem.replaceScalar(u8, native, '/', std.fs.path.sep);
        return std.fs.path.join(arena, &.{ self.root, native });
    }

    /// A minimal v2 unit under `unit/` whose manifest lists `files`.
    fn unit(self: *Fixture, arena: std.mem.Allocator, version: []const u8, files: []const [2][]const u8) ![]const u8 {
        return self.channelUnit(arena, version, null, files);
    }

    fn channelUnit(self: *Fixture, arena: std.mem.Allocator, version: []const u8, channel: ?Channel, files: []const [2][]const u8) ![]const u8 {
        var entries: std.ArrayList(FileEntry) = .empty;
        for (files) |file| {
            const rel = try std.fs.path.join(arena, &.{ "unit", file[0] });
            if (std.fs.path.dirname(rel)) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
            try self.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = file[1] });
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(file[1], &digest, .{});
            const hex = std.fmt.bytesToHex(digest, .lower);
            try entries.append(arena, .{ .path = file[0], .sha256 = try arena.dupe(u8, &hex) });
        }
        const manifest = try std.json.Stringify.valueAlloc(arena, .{
            .schema_version = unit_schema,
            .name = unit_name,
            .release = .{ .version = version, .channel = channel },
            .build = .{ .tui = "embedded" },
            .files = entries.items,
        }, .{ .emit_null_optional_fields = false });
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "unit/manifest.json", .data = manifest });
        return self.path(arena, "unit");
    }
};

const unit_files = [_][2][]const u8{
    .{ "bin/metacodes", "exe" },
    .{ "libexec/metacodes/metacodes-lean-kernel", "kernel" },
    .{ "vendor/tinykg/tinykgd", "daemon" },
};

fn read(arena: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 20));
}

test "a fresh shared install uses the home state root" {
    const home = if (is_windows) "C:\\Users\\person" else "/home/person";
    const expected = if (is_windows) "C:\\Users\\person\\.metacodes" else "/home/person/.metacodes";
    const actual = try chooseStateRoot(testing.allocator, .{ .prefix = "", .shared_state = true }, null, home);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "a shared install upgrades the legacy relative state root" {
    const home = if (is_windows) "C:\\Users\\person" else "/home/person";
    const options: Options = .{ .prefix = "", .shared_state = true };
    const expected = if (is_windows) "C:\\Users\\person\\.metacodes" else "/home/person/.metacodes";
    const actual = try chooseStateRoot(testing.allocator, options, "state", home);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
    try testing.expectEqualStrings("state", try chooseStateRoot(testing.allocator, .{ .prefix = "" }, "state", null));
}

test "an explicit directory takes precedence over a shared install and the record" {
    const explicit = if (is_windows) "D:\\new-state" else "/new-state";
    const previous = if (is_windows) "C:\\old-state" else "/old-state";
    const options: Options = .{ .prefix = "", .state_dir = explicit, .shared_state = true };
    try testing.expectEqualStrings(explicit, try chooseStateRoot(testing.allocator, options, previous, null));
}

test "shared install keeps a recorded absolute or customized relative state root" {
    const absolute = if (is_windows) "D:\\saved-state" else "/saved-state";
    const options: Options = .{ .prefix = "", .shared_state = true };
    try testing.expectEqualStrings(absolute, try chooseStateRoot(testing.allocator, options, absolute, null));
    try testing.expectEqualStrings("custom-state", try chooseStateRoot(testing.allocator, options, "custom-state", null));
}

test "install copies and verifies the unit, records its own state root" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    const source = try fixture.unit(arena, "0.3.0", &unit_files);
    const prefix = try fixture.path(arena, "opt/mc-a");
    var log: std.Io.Writer.Allocating = .init(arena);

    const outcome = try run(arena, testing.io, source, .{ .prefix = prefix, .self_check = false }, &log.writer);
    try testing.expectEqual(@as(usize, unit_files.len), outcome.files);
    try testing.expectEqualStrings("kernel", try read(arena, try std.fs.path.join(arena, &.{ prefix, "libexec/metacodes/metacodes-lean-kernel" })));
    try testing.expect((try read(arena, try std.fs.path.join(arena, &.{ prefix, "manifest.json" }))).len > 0);

    // The record util/state_root.zig reads: a prefix-relative root.
    const record = try read(arena, try std.fs.path.join(arena, &.{ prefix, install_manifest_rel }));
    try testing.expect(std.mem.indexOf(u8, record, "\"state_root\": \"state\"") != null);
    var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = try std.fs.path.join(arena, &.{ prefix, "bin", "metacodes" });
    const resolved = try state_root.resolveFrom(.{ .exe_path = exe, .home = "/home/u" }, &resolved_buf);
    try testing.expectEqual(state_root.Source.install, resolved.source);
    try testing.expectEqualStrings(outcome.state_root, resolved.path);
    try std.Io.Dir.cwd().access(testing.io, outcome.state_root, .{});

    // Reinstalling the same version over itself is allowed.
    _ = try run(arena, testing.io, source, .{ .prefix = prefix, .self_check = false }, &log.writer);
}

test "two installs on one machine keep separate state roots" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    const source = try fixture.unit(arena, "0.3.0", &unit_files);
    var log: std.Io.Writer.Allocating = .init(arena);
    const shared = try fixture.path(arena, "srv/shared-state");
    const a = try run(arena, testing.io, source, .{ .prefix = try fixture.path(arena, "a"), .self_check = false }, &log.writer);
    const b = try run(arena, testing.io, source, .{ .prefix = try fixture.path(arena, "b"), .self_check = false }, &log.writer);
    const c = try run(arena, testing.io, source, .{ .prefix = try fixture.path(arena, "c"), .state_dir = shared, .self_check = false }, &log.writer);
    try testing.expect(!std.mem.eql(u8, a.state_root, b.state_root));
    try testing.expectEqualStrings(shared, c.state_root);
    const record = try read(arena, try std.fs.path.join(arena, &.{ c.prefix, install_manifest_rel }));
    try testing.expect(std.mem.indexOf(u8, record, shared) != null);
}

test "install refuses a foreign or differently versioned prefix unless forced" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);

    try fixture.tmp.dir.createDirPath(testing.io, "home-dir");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "home-dir/notes.txt", .data = "mine" });
    const source = try fixture.unit(arena, "0.3.0", &unit_files);
    const foreign = try fixture.path(arena, "home-dir");
    try testing.expectError(error.PrefixOccupied, run(arena, testing.io, source, .{ .prefix = foreign, .self_check = false }, &log.writer));
    try testing.expectEqualStrings("mine", try read(arena, try std.fs.path.join(arena, &.{ foreign, "notes.txt" })));
    _ = try run(arena, testing.io, source, .{ .prefix = foreign, .force = true, .self_check = false }, &log.writer);

    const prefix = try fixture.path(arena, "opt/mc");
    _ = try run(arena, testing.io, source, .{ .prefix = prefix, .self_check = false }, &log.writer);
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const newer = try fixture.unit(arena, "0.4.0", &unit_files);
    try testing.expectError(error.DifferentVersionInstalled, run(arena, testing.io, newer, .{ .prefix = prefix, .self_check = false }, &log.writer));
    _ = try run(arena, testing.io, newer, .{ .prefix = prefix, .force = true, .self_check = false }, &log.writer);
    // --upgrade replaces another version but never foreign files.
    try fixture.tmp.dir.createDirPath(testing.io, "home-dir2");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "home-dir2/notes.txt", .data = "mine" });
    try testing.expectError(error.PrefixOccupied, run(arena, testing.io, newer, .{ .prefix = try fixture.path(arena, "home-dir2"), .upgrade = true, .self_check = false }, &log.writer));

    try testing.expectError(error.PrefixNotAbsolute, run(arena, testing.io, newer, .{ .prefix = "relative/prefix", .self_check = false }, &log.writer));
    try testing.expectError(error.StateDirNotAbsolute, run(arena, testing.io, newer, .{ .prefix = prefix, .state_dir = "state", .force = true, .self_check = false }, &log.writer));
}

test "install refuses a tampered unit and a tree that is not a release unit" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const source = try fixture.unit(arena, "0.3.0", &unit_files);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "unit/vendor/tinykg/tinykgd", .data = "swapped" });
    try testing.expectError(error.DigestMismatch, run(arena, testing.io, source, .{ .prefix = try fixture.path(arena, "p1"), .self_check = false }, &log.writer));

    try fixture.tmp.dir.createDirPath(testing.io, "dev/bin");
    try testing.expectError(error.NotAReleaseUnit, run(arena, testing.io, try fixture.path(arena, "dev"), .{ .prefix = try fixture.path(arena, "p2"), .self_check = false }, &log.writer));

    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "dev/manifest.json", .data = "{\"schema_version\":1,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"0.1.0\"},\"files\":[]}" });
    try testing.expectError(error.UnsupportedManifest, run(arena, testing.io, try fixture.path(arena, "dev"), .{ .prefix = try fixture.path(arena, "p3"), .self_check = false }, &log.writer));
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "dev/manifest.json", .data = "{\"schema_version\":2,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"0.1.0\"},\"files\":[{\"path\":\"../../etc/passwd\",\"sha256\":\"x\"}]}" });
    try testing.expectError(error.UnsupportedManifest, run(arena, testing.io, try fixture.path(arena, "dev"), .{ .prefix = try fixture.path(arena, "p4"), .self_check = false }, &log.writer));
}

test "install places the SDK bundle and a launcher" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const source = try fixture.unit(arena, "0.3.0", &unit_files);

    try fixture.tmp.dir.createDirPath(testing.io, "sdk-bundle/include/metask");
    const header = "/* agentcore */\n";
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "sdk-bundle/include/metask/agentcore.h", .data = header });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(header, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "sdk-bundle/manifest.json",
        .data = try std.fmt.allocPrint(arena, "{{\"schema_version\":1,\"name\":\"agentcore\",\"files\":[{{\"path\":\"include/metask/agentcore.h\",\"sha256\":\"{s}\"}}]}}", .{&hex}),
    });
    const prefix = try fixture.path(arena, "opt/mc");
    const bin_dir = try fixture.path(arena, "local/bin");
    const outcome = try run(arena, testing.io, source, .{
        .prefix = prefix,
        .sdk = .{ .install = try fixture.path(arena, "sdk-bundle") },
        .link_dir = bin_dir,
        .link_name = "mc-a",
        .self_check = false,
    }, &log.writer);
    try testing.expectEqualStrings(header, try read(arena, try std.fs.path.join(arena, &.{ outcome.sdk.?, "include/metask/agentcore.h" })));
    const launcher = try read(arena, outcome.launcher.?);
    try testing.expect(std.mem.indexOf(u8, launcher, outcome.executable) != null);

    // Another install's launcher of the same name is not overwritten silently.
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "local/bin/mc-b", .data = "#!/bin/sh\nexec /elsewhere/bin/metacodes \"$@\"\n" });
    try testing.expectError(error.LinkOccupied, run(arena, testing.io, source, .{ .prefix = prefix, .link_dir = bin_dir, .link_name = "mc-b", .self_check = false }, &log.writer));

    // A bundle of the wrong unit is not an SDK.
    try testing.expectError(error.InvalidSdkBundle, run(arena, testing.io, source, .{ .prefix = prefix, .sdk = .{ .install = source }, .self_check = false }, &log.writer));
}

fn sdkBundle(fixture: *Fixture, arena: std.mem.Allocator, rel: []const u8) ![]const u8 {
    const files = [_][2][]const u8{ .{ "lib/libagentcore.a", "library" }, .{ "include/metask/agentcore.h", "/* agentcore */\n" } };
    var entries: std.ArrayList(FileEntry) = .empty;
    for (files) |file| {
        const sub_path = try std.fs.path.join(arena, &.{ rel, file[0] });
        try fixture.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(sub_path).?);
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = file[1] });
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(file[1], &digest, .{});
        try entries.append(arena, .{ .path = file[0], .sha256 = try arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower)) });
    }
    const manifest = try std.json.Stringify.valueAlloc(arena, .{ .schema_version = 1, .name = sdk_name, .files = entries.items }, .{});
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ rel, "manifest.json" }), .data = manifest });
    return fixture.path(arena, rel);
}

fn sdkRemains(fixture: *Fixture) bool {
    fixture.tmp.dir.access(testing.io, "opt/mc/sdk/agentcore/lib/libagentcore.a", .{}) catch return false;
    return true;
}

test "an install that drops the SDK removes the one a previous install left once nothing uses it" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    const sdk_root = try fixture.path(arena, "opt/mc/sdk/agentcore");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .sdk = .{ .install = try sdkBundle(&fixture, arena, "bundle") }, .self_check = false }, &log.writer);
    try testing.expect(sdkRemains(&fixture));

    _ = try run(arena, testing.io, try fixture.unit(arena, "0.4.0", &unit_files), .{ .prefix = prefix, .upgrade = true, .self_check = false }, &log.writer);
    try testing.expect(sdkRemains(&fixture));
    try testing.expect((try measure(arena, testing.io, prefix)).sdk != null);

    try fixture.tmp.dir.createDirPath(testing.io, "elsewhere");
    try std.Io.Dir.hardLink(fixture.tmp.dir, "opt/mc/sdk/agentcore/lib/libagentcore.a", fixture.tmp.dir, "elsewhere/libagentcore.a", testing.io, .{});
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expect(sdkRemains(&fixture));
    try testing.expect(std.mem.indexOf(u8, log.written(), try std.fmt.allocPrint(arena, "kept the AgentCore SDK in {s}: lib/libagentcore.a has another hard link\n", .{sdk_root})) != null);
    try fixture.tmp.dir.deleteFile(testing.io, "elsewhere/libagentcore.a");

    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "opt/mc/sdk/agentcore/lib/notes.txt", .data = "mine" });
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expect(sdkRemains(&fixture));
    try testing.expect(std.mem.indexOf(u8, log.written(), "lib/notes.txt is not part of the SDK\n") != null);
    try fixture.tmp.dir.deleteFile(testing.io, "opt/mc/sdk/agentcore/lib/notes.txt");

    const held = try std.fs.path.join(arena, &.{ sdk_root, "lib/libagentcore.a" });
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "exec 3<\"$0\"; exec sleep 60", held },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        if (try @import("platform").process_scan.heldOpenByOthers(try arena.dupeZ(u8, held))) break;
        try std.Io.sleep(testing.io, .fromMilliseconds(10), .awake);
    }
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    child.kill(testing.io);
    try testing.expect(sdkRemains(&fixture));
    try testing.expect(std.mem.indexOf(u8, log.written(), "lib/libagentcore.a is open in ") != null);

    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expect(!sdkRemains(&fixture));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk", .{}));
    try testing.expect(std.mem.indexOf(u8, log.written(), try std.fmt.allocPrint(arena, "removed the AgentCore SDK a previous install left in {s} (0.0 MB); to install it again, run ", .{sdk_root})) != null);
    try testing.expect((try measure(arena, testing.io, prefix)).sdk == null);

    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expect(std.mem.indexOf(u8, log.written(), "AgentCore SDK") == null);
}

test "an install that drops the SDK says so only with --verbose, and how to install it again" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .sdk = .{ .install = try sdkBundle(&fixture, arena, "bundle") }, .self_check = false }, &log.writer);
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.4.0", &unit_files), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .self_check = false }, &log.writer);
    try testing.expect(!sdkRemains(&fixture));
    try testing.expect(std.mem.indexOf(u8, log.written(), "AgentCore SDK") == null);

    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .{ .install = try sdkBundle(&fixture, arena, "bundle-again") }, .self_check = false }, &log.writer);
    try fixture.tmp.dir.createDirPath(testing.io, "elsewhere");
    try std.Io.Dir.hardLink(fixture.tmp.dir, "opt/mc/sdk/agentcore/lib/libagentcore.a", fixture.tmp.dir, "elsewhere/libagentcore.a", testing.io, .{});
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .self_check = false }, &log.writer);
    try testing.expect(sdkRemains(&fixture));
    try testing.expect(std.mem.indexOf(u8, log.written(), "AgentCore SDK") == null);
    try fixture.tmp.dir.deleteFile(testing.io, "elsewhere/libagentcore.a");

    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expect(!sdkRemains(&fixture));
    try testing.expect(std.mem.indexOf(u8, log.written(), "; to install it again, run scripts/install.sh with --sdk <AgentCore bundle>, or --dev --with-sdk from a checkout\n") != null);
}

test "removing the SDK leaves a file that appeared after the check, and its folders" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    const sdk_root = try fixture.path(arena, "opt/mc/sdk/agentcore");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .sdk = .{ .install = try sdkBundle(&fixture, arena, "bundle") }, .self_check = false }, &log.writer);
    const manifest = try readSdkManifest(arena, testing.io, sdk_root);
    try testing.expect((try sdkUse(arena, testing.io, sdk_root, manifest)) == .unused);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "opt/mc/sdk/agentcore/lib/mine.txt", .data = "mine" });
    var deletion: SdkDeletion = .{};
    try testing.expectEqualStrings("lib", (try deleteSdkFiles(arena, testing.io, sdk_root, manifest, &deletion)).?);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk/agentcore/manifest.json", .{}));
    try testing.expect(!sdkRemains(&fixture));
    try fixture.tmp.dir.access(testing.io, "opt/mc/sdk/agentcore/lib/mine.txt", .{});
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk/agentcore/include", .{}));
}

test "an install that drops the SDK finishes one that was cut short" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .sdk = .{ .install = try sdkBundle(&fixture, arena, "bundle") }, .self_check = false }, &log.writer);
    try fixture.tmp.dir.deleteFile(testing.io, "opt/mc/sdk/agentcore/lib/libagentcore.a");
    try fixture.tmp.dir.deleteDir(testing.io, "opt/mc/sdk/agentcore/lib");
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk", .{}));
    try testing.expect(std.mem.indexOf(u8, log.written(), "removed the AgentCore SDK a previous install left in ") != null);

    try fixture.tmp.dir.createDirPath(testing.io, "opt/mc/sdk/agentcore");
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk", .{}));
    try testing.expect(std.mem.indexOf(u8, log.written(), "AgentCore SDK") == null);

    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .{ .install = try sdkBundle(&fixture, arena, "bundle-again") }, .self_check = false }, &log.writer);
    try std.Io.Dir.rename(fixture.tmp.dir, "opt/mc/sdk/agentcore", fixture.tmp.dir, "opt/mc/sdk/.agentcore-removing", testing.io);
    try fixture.tmp.dir.deleteFile(testing.io, "opt/mc/sdk/.agentcore-removing/include/metask/agentcore.h");
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk", .{}));
    try testing.expect(std.mem.indexOf(u8, log.written(), "AgentCore SDK") == null);
}

test "an install that drops the SDK keeps a folder it cannot read and still installs" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .sdk = .{ .install = try sdkBundle(&fixture, arena, "bundle") }, .self_check = false }, &log.writer);
    const locked = try arena.dupeZ(u8, try fixture.path(arena, "opt/mc/sdk/agentcore/include"));
    try testing.expectEqual(@as(c_int, 0), @import("platform").fs.chmod(locked.ptr, 0));
    defer _ = @import("platform").fs.chmod(locked.ptr, 0o755);
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.4.0", &unit_files), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expect(sdkRemains(&fixture));
    try testing.expect(std.mem.indexOf(u8, log.written(), "kept the AgentCore SDK in ") != null);
    try testing.expectEqualStrings("0.4.0", (try readUnitManifest(arena, testing.io, prefix)).release.version);
}

test "a removal that fails after the rename puts the SDK back, and the next install finishes it" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    const sdk_root = try fixture.path(arena, "opt/mc/sdk/agentcore");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .sdk = .{ .install = try sdkBundle(&fixture, arena, "bundle") }, .self_check = false }, &log.writer);
    const lib = try fixture.path(arena, "opt/mc/sdk/agentcore/lib/libagentcore.a");
    try chflags(arena, "uchg", lib);
    defer chflags(arena, "nouchg", lib) catch {};
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.4.0", &unit_files), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expectEqualStrings("0.4.0", (try readUnitManifest(arena, testing.io, prefix)).release.version);
    try testing.expect(std.mem.indexOf(u8, log.written(), try std.fmt.allocPrint(arena, "kept the AgentCore SDK in {s}: lib/libagentcore.a could not be removed (", .{sdk_root})) != null);
    try testing.expect(sdkRemains(&fixture));
    try fixture.tmp.dir.access(testing.io, "opt/mc/sdk/agentcore/include/metask/agentcore.h", .{});
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk/.agentcore-removing", .{}));

    try chflags(arena, "nouchg", lib);
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk", .{}));
}

test "a removal that fails part way puts what is left back where the SDK was and names the file" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    const sdk_root = try fixture.path(arena, "opt/mc/sdk/agentcore");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .sdk = .{ .install = try sdkBundle(&fixture, arena, "bundle") }, .self_check = false }, &log.writer);
    const pfs = @import("platform").fs;
    const sealed = try arena.dupeZ(u8, try fixture.path(arena, "opt/mc/sdk/agentcore/include/metask"));
    try testing.expectEqual(@as(c_int, 0), pfs.chmod(sealed.ptr, 0o555));
    defer _ = pfs.chmod(sealed.ptr, 0o755);
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.4.0", &unit_files), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expectEqualStrings("0.4.0", (try readUnitManifest(arena, testing.io, prefix)).release.version);
    try testing.expect(std.mem.indexOf(u8, log.written(), try std.fmt.allocPrint(arena, "kept the AgentCore SDK in {s}: include/metask/agentcore.h could not be removed (", .{sdk_root})) != null);
    try testing.expect(std.mem.indexOf(u8, log.written(), "); 1 of its files was removed before it\n") != null);
    try fixture.tmp.dir.access(testing.io, "opt/mc/sdk/agentcore/include/metask/agentcore.h", .{});
    try fixture.tmp.dir.access(testing.io, "opt/mc/sdk/agentcore/manifest.json", .{});
    try testing.expect(!sdkRemains(&fixture));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk/.agentcore-removing", .{}));

    try testing.expectEqual(@as(c_int, 0), pfs.chmod(sealed.ptr, 0o755));
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk", .{}));
    try testing.expect(std.mem.indexOf(u8, log.written(), "removed the AgentCore SDK a previous install left in ") != null);
}

test "an earlier removal that cannot be finished names the file it could not remove" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const staged = try sdkBundle(&fixture, arena, "opt/mc/sdk/.agentcore-removing");
    const pfs = @import("platform").fs;
    const sealed = try arena.dupeZ(u8, try fixture.path(arena, "opt/mc/sdk/.agentcore-removing/include/metask"));
    try testing.expectEqual(@as(c_int, 0), pfs.chmod(sealed.ptr, 0o555));
    defer _ = pfs.chmod(sealed.ptr, 0o755);
    try dropSdk(arena, testing.io, try fixture.path(arena, "opt/mc"), &log.writer);
    try testing.expect(std.mem.indexOf(u8, log.written(), try std.fmt.allocPrint(arena, "kept the AgentCore SDK in {s}: include/metask/agentcore.h could not be removed (", .{staged})) != null);
    try fixture.tmp.dir.access(testing.io, "opt/mc/sdk/.agentcore-removing/include/metask/agentcore.h", .{});
}

test "a removal that cannot put the SDK back leaves it beside the folder that took its place" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    const sdk_root = try fixture.path(arena, "opt/mc/sdk/agentcore");
    const staged = try fixture.path(arena, "opt/mc/sdk/.agentcore-removing");
    _ = try sdkBundle(&fixture, arena, "opt/mc/sdk/.agentcore-removing");
    try fixture.tmp.dir.createDirPath(testing.io, "opt/mc/sdk/agentcore");
    const occupied = try restoreStaged(arena, testing.io, staged, sdk_root, .{ .at = "lib/libagentcore.a" }, error.AccessDenied);
    try testing.expectEqualStrings(staged, occupied.path);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s} could not be removed (AccessDenied); the next install finishes removing it", .{try std.fs.path.join(arena, &.{ "lib", "libagentcore.a" })}), occupied.reason);
    try fixture.tmp.dir.access(testing.io, "opt/mc/sdk/.agentcore-removing/lib/libagentcore.a", .{});

    try fixture.tmp.dir.deleteDir(testing.io, "opt/mc/sdk/agentcore");
    const restored = try restoreStaged(arena, testing.io, staged, sdk_root, .{ .at = null, .removed = 2 }, error.AccessDenied);
    try testing.expectEqualStrings(sdk_root, restored.path);
    try testing.expectEqualStrings("the folder could not be removed (AccessDenied); 2 of its files were removed before it", restored.reason);
    try testing.expect(sdkRemains(&fixture));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk/.agentcore-removing", .{}));
}

fn sdkWithLibrary(fixture: *Fixture, arena: std.mem.Allocator) ![]const u8 {
    const root = try sdkBundle(fixture, arena, "opt/mc/sdk/agentcore");
    const library = try fixture.path(arena, "opt/mc/sdk/agentcore/lib/metask_agentcore.dll");
    try std.Io.Dir.cwd().copyFile("C:\\Windows\\System32\\version.dll", std.Io.Dir.cwd(), library, testing.io, .{});
    var manifest = try readSdkManifest(arena, testing.io, root);
    var files: std.ArrayList(FileEntry) = .empty;
    try files.appendSlice(arena, manifest.files);
    try files.append(arena, .{ .path = "lib/metask_agentcore.dll", .sha256 = try arena.dupe(u8, &(try fileDigest(testing.io, library))) });
    manifest.files = files.items;
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "opt/mc/sdk/agentcore/manifest.json", .data = try std.json.Stringify.valueAlloc(arena, .{ .schema_version = 1, .name = sdk_name, .files = manifest.files }, .{}) });
    return library;
}

fn sdkComplete(fixture: *Fixture, arena: std.mem.Allocator) !void {
    for ([_][]const u8{ "lib/libagentcore.a", "lib/metask_agentcore.dll", "include/metask/agentcore.h", "manifest.json" }) |rel| {
        try fixture.tmp.dir.access(testing.io, try std.fmt.allocPrint(arena, "opt/mc/sdk/agentcore/{s}", .{rel}), .{});
    }
}

test "an install that drops the SDK keeps it where it is while a process has its library loaded" {
    if (!is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    const sdk_root = try fixture.path(arena, "opt/mc/sdk/agentcore");
    const library = try std.unicode.utf8ToUtf16LeAllocZ(arena, try sdkWithLibrary(&fixture, arena));
    const module = LoadLibraryW(library.ptr) orelse return error.TestUnexpectedResult;
    var loaded = true;
    defer if (loaded) {
        _ = FreeLibrary(module);
    };
    try dropSdk(arena, testing.io, prefix, &log.writer);
    try testing.expect(std.mem.indexOf(u8, log.written(), try std.fmt.allocPrint(arena, "kept the AgentCore SDK in {s}: {s} is open in another process\n", .{ sdk_root, try std.fs.path.join(arena, &.{ "lib", "metask_agentcore.dll" }) })) != null);
    try sdkComplete(&fixture, arena);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk/.agentcore-removing", .{}));

    _ = FreeLibrary(module);
    loaded = false;
    log.clearRetainingCapacity();
    try dropSdk(arena, testing.io, prefix, &log.writer);
    try testing.expect(std.mem.indexOf(u8, log.written(), try std.fmt.allocPrint(arena, "removed the AgentCore SDK a previous install left in {s} ", .{sdk_root})) != null);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk", .{}));
}

test "an install that drops the SDK keeps it where it is while a process has a read-only library of it loaded" {
    if (!is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    const sdk_root = try fixture.path(arena, "opt/mc/sdk/agentcore");
    const library = try std.unicode.utf8ToUtf16LeAllocZ(arena, try sdkWithLibrary(&fixture, arena));
    try testing.expect(SetFileAttributesW(library.ptr, FILE_ATTRIBUTE_READONLY) != 0);
    defer _ = SetFileAttributesW(library.ptr, FILE_ATTRIBUTE_NORMAL);
    const module = LoadLibraryW(library.ptr) orelse return error.TestUnexpectedResult;
    var loaded = true;
    defer if (loaded) {
        _ = FreeLibrary(module);
    };
    try dropSdk(arena, testing.io, prefix, &log.writer);
    try testing.expect(std.mem.indexOf(u8, log.written(), try std.fmt.allocPrint(arena, "kept the AgentCore SDK in {s}: {s} could not be removed (", .{ sdk_root, try std.fs.path.join(arena, &.{ "lib", "metask_agentcore.dll" }) })) != null);
    try testing.expect(std.mem.indexOf(u8, log.written(), "removed before it") == null);
    try sdkComplete(&fixture, arena);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk/.agentcore-removing", .{}));

    _ = FreeLibrary(module);
    loaded = false;
    log.clearRetainingCapacity();
    try dropSdk(arena, testing.io, prefix, &log.writer);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk", .{}));
}

extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?std.os.windows.HMODULE;
extern "kernel32" fn FreeLibrary(hLibModule: std.os.windows.HMODULE) callconv(.winapi) c_int;
extern "kernel32" fn SetFileAttributesW(lpFileName: [*:0]const u16, dwFileAttributes: u32) callconv(.winapi) c_int;
const FILE_ATTRIBUTE_READONLY: u32 = 0x1;
const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;

fn chflags(arena: std.mem.Allocator, flag: []const u8, path: []const u8) !void {
    const result = try std.process.run(arena, testing.io, .{ .argv = &.{ "/usr/bin/chflags", flag, path } });
    if (result.term != .exited or result.term.exited != 0) return error.ChflagsFailed;
}

test "a removal an earlier install could not finish does not stop this one from removing the SDK" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .sdk = .{ .install = try sdkBundle(&fixture, arena, "bundle") }, .self_check = false }, &log.writer);
    try fixture.tmp.dir.createDirPath(testing.io, "opt/mc/sdk/.agentcore-removing");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "opt/mc/sdk/.agentcore-removing/notes.txt", .data = "mine" });
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.4.0", &unit_files), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expect(!sdkRemains(&fixture));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk/agentcore", .{}));
    try fixture.tmp.dir.access(testing.io, "opt/mc/sdk/.agentcore-removing/notes.txt", .{});
    try testing.expect(std.mem.indexOf(u8, log.written(), try std.fmt.allocPrint(arena, "kept the AgentCore SDK in {s}: ", .{try fixture.path(arena, "opt/mc/sdk/.agentcore-removing")})) != null);
    try testing.expect(std.mem.indexOf(u8, log.written(), "removed the AgentCore SDK a previous install left in ") != null);
    var sdk_dir = try fixture.tmp.dir.openDir(testing.io, "opt/mc/sdk", .{ .iterate = true });
    defer sdk_dir.close(testing.io);
    var it = sdk_dir.iterate();
    var entries: usize = 0;
    while (try it.next(testing.io)) |_| entries += 1;
    try testing.expectEqual(@as(usize, 1), entries);
}

test "only .agentcore-removing and .agentcore-removing-<n> are folders an earlier removal left" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .sdk = .{ .install = try sdkBundle(&fixture, arena, "bundle") }, .self_check = false }, &log.writer);
    for ([_][]const u8{ ".agentcore-removing.bak", ".agentcore-removing-", ".agentcore-removing-2x", ".agentcore-removing-3" }) |name| {
        _ = try sdkBundle(&fixture, arena, try std.fmt.allocPrint(arena, "opt/mc/sdk/{s}", .{name}));
    }
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .self_check = false }, &log.writer);
    try testing.expect(!sdkRemains(&fixture));
    for ([_][]const u8{ ".agentcore-removing.bak", ".agentcore-removing-", ".agentcore-removing-2x" }) |name| {
        try fixture.tmp.dir.access(testing.io, try std.fmt.allocPrint(arena, "opt/mc/sdk/{s}/lib/libagentcore.a", .{name}), .{});
    }
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk/.agentcore-removing-3", .{}));
}

test "an install that installs an SDK first finishes a removal an earlier install left" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .self_check = false }, &log.writer);
    _ = try sdkBundle(&fixture, arena, "opt/mc/sdk/.agentcore-removing");
    try fixture.tmp.dir.deleteFile(testing.io, "opt/mc/sdk/.agentcore-removing/include/metask/agentcore.h");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.4.0", &unit_files), .{ .prefix = prefix, .upgrade = true, .sdk = .{ .install = try sdkBundle(&fixture, arena, "bundle") }, .self_check = false }, &log.writer);
    try testing.expect(sdkRemains(&fixture));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/sdk/.agentcore-removing", .{}));
}

test "an install that drops the SDK keeps it while a program from it runs" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    const bundle = try sdkBundle(&fixture, arena, "bundle");
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const waits_on_stdin = builtin.os.tag == .macos;
    const source = if (waits_on_stdin) @import("platform").paths.selfExeRealPath(&exe_buf) orelse return error.SkipZigTest else "/bin/sleep";
    try fixture.tmp.dir.createDirPath(testing.io, "bundle/bin");
    const copied = try fixture.path(arena, "bundle/bin/sleep");
    try std.Io.Dir.cwd().copyFile(source, std.Io.Dir.cwd(), copied, testing.io, .{});
    var manifest = try readSdkManifest(arena, testing.io, bundle);
    var files: std.ArrayList(FileEntry) = .empty;
    try files.appendSlice(arena, manifest.files);
    try files.append(arena, .{ .path = "bin/sleep", .sha256 = try arena.dupe(u8, &(try fileDigest(testing.io, copied))) });
    manifest.files = files.items;
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "bundle/manifest.json", .data = try std.json.Stringify.valueAlloc(arena, .{ .schema_version = 1, .name = sdk_name, .files = manifest.files }, .{}) });
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .sdk = .{ .install = bundle }, .self_check = false }, &log.writer);
    const program = try fixture.path(arena, "opt/mc/sdk/agentcore/bin/sleep");
    var child = try std.process.spawn(testing.io, .{ .argv = &.{ program, if (waits_on_stdin) "--listen=-" else "60" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(testing.io);
    const sdk_root = try fixture.path(arena, "opt/mc/sdk/agentcore");
    var running = false;
    var tries: usize = 0;
    while (!running and tries < 200) : (tries += 1) {
        running = (try @import("platform").process_scan.listUnder(arena, testing.io, sdk_root)).len > 0;
        if (!running) try std.Io.sleep(testing.io, .fromMilliseconds(10), .awake);
    }
    try testing.expect(running);
    try std.Io.sleep(testing.io, .fromMilliseconds(300), .awake);
    try testing.expect((try @import("platform").process_scan.listUnder(arena, testing.io, sdk_root)).len > 0);
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.4.0", &unit_files), .{ .prefix = prefix, .upgrade = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expect(sdkRemains(&fixture));
    try fixture.tmp.dir.access(testing.io, "opt/mc/sdk/agentcore/bin/sleep", .{});
    try testing.expect(std.mem.indexOf(u8, log.written(), try std.fmt.allocPrint(arena, "kept the AgentCore SDK in {s}: ", .{sdk_root})) != null);
}

test "an install that drops the SDK leaves a linked SDK folder and its target alone" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    const target = try sdkBundle(&fixture, arena, "shared/agentcore");
    try fixture.tmp.dir.createDirPath(testing.io, "opt/mc/sdk");
    try fixture.tmp.dir.symLink(testing.io, target, "opt/mc/sdk/agentcore", .{ .is_directory = true });
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .force = true, .sdk = .drop, .verbose = true, .self_check = false }, &log.writer);
    try testing.expect(sdkRemains(&fixture));
    try fixture.tmp.dir.access(testing.io, "shared/agentcore/manifest.json", .{});
    try testing.expect(std.mem.indexOf(u8, log.written(), "is a link, not the folder an installer wrote\n") != null);
}

test "a failed install of a version may be retried without --force; a bad SDK writes nothing" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const source = try fixture.unit(arena, "0.3.0", &unit_files);
    const prefix = try fixture.path(arena, "opt/mc");

    try testing.expectError(error.InvalidSdkBundle, run(arena, testing.io, source, .{ .prefix = prefix, .sdk = .{ .install = try fixture.path(arena, "no-sdk") }, .self_check = false }, &log.writer));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, prefix, .{}));

    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "unit/vendor/tinykg/tinykgd", .data = "damaged" });
    try testing.expectError(error.DigestMismatch, run(arena, testing.io, source, .{ .prefix = prefix, .self_check = false }, &log.writer));
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "unit/vendor/tinykg/tinykgd", .data = "daemon" });
    _ = try run(arena, testing.io, source, .{ .prefix = prefix, .self_check = false }, &log.writer);
}

test "install names the prefix by its physical path" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const source = try fixture.unit(arena, "0.3.0", &unit_files);
    try fixture.tmp.dir.createDirPath(testing.io, "real/opt");
    try fixture.tmp.dir.symLink(testing.io, "real/opt", "alias", .{ .is_directory = true });
    const outcome = try run(arena, testing.io, source, .{ .prefix = try fixture.path(arena, "alias"), .self_check = false }, &log.writer);
    try testing.expectEqualStrings(try fixture.path(arena, "real/opt"), outcome.prefix);
    try testing.expectEqualStrings(try fixture.path(arena, "real/opt/state"), outcome.state_root);
    // What the installed executable resolves from its own real path.
    var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = try state_root.resolveFrom(.{ .exe_path = outcome.executable }, &resolved_buf);
    try testing.expectEqualStrings(outcome.state_root, resolved.path);
}

test "the launcher never writes through a symlink and quotes its path" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const source = try fixture.unit(arena, "0.3.0", &unit_files);
    try fixture.tmp.dir.createDirPath(testing.io, "dev/zig-out/bin");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "dev/zig-out/bin/metacodes", .data = "developer build" });
    try fixture.tmp.dir.createDirPath(testing.io, "local/bin");
    const target = try fixture.path(arena, "dev/zig-out/bin/metacodes");
    try fixture.tmp.dir.symLink(testing.io, target, "local/bin/metacodes", .{});
    const bin_dir = try fixture.path(arena, "local/bin");
    const prefix = try fixture.path(arena, "it's $HOME `x`");

    try testing.expectError(error.LinkOccupied, run(arena, testing.io, source, .{ .prefix = prefix, .link_dir = bin_dir, .self_check = false }, &log.writer));
    // Refused before anything is written: not even the prefix it created.
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "it's $HOME `x`", .{}));
    const outcome = try run(arena, testing.io, source, .{ .prefix = prefix, .link_dir = bin_dir, .force = true, .self_check = false }, &log.writer);
    // A taken launcher name stops an upgrade before it replaces a single file.
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "local/bin/other", .data = "#!/bin/sh\necho other\n" });
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const newer = try fixture.unit(arena, "0.4.0", &.{.{ "bin/metacodes", "exe 0.4" }});
    try testing.expectError(error.LinkOccupied, run(arena, testing.io, newer, .{ .prefix = prefix, .link_dir = bin_dir, .link_name = "other", .upgrade = true, .self_check = false }, &log.writer));
    try testing.expectEqualStrings("exe", try read(arena, try std.fs.path.join(arena, &.{ prefix, "bin", "metacodes" })));
    try testing.expectEqualStrings("developer build", try read(arena, target)); // untouched
    const launcher = try read(arena, outcome.launcher.?);
    const expected_exec = try std.fmt.allocPrint(arena, "exec '{s}/it'\\''s $HOME `x`/bin/metacodes' \"$@\"\n", .{fixture.root});
    try testing.expect(std.mem.endsWith(u8, launcher, expected_exec));
}

test "upgrade replaces another version, drops its retired files and keeps the state root" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);

    const old_files = unit_files ++ [_][2][]const u8{.{ "share/doc/OLD.md", "retired" }};
    const prefix = try fixture.path(arena, "opt/mc");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &old_files), .{ .prefix = prefix, .self_check = false }, &log.writer);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "opt/mc/state/config.json", .data = "{}" });
    try fixture.tmp.dir.deleteTree(testing.io, "unit");

    const newer = try fixture.unit(arena, "0.4.0", &unit_files);
    const outcome = try run(arena, testing.io, newer, .{ .prefix = prefix, .upgrade = true, .self_check = false }, &log.writer);
    try testing.expectEqualStrings("0.4.0", outcome.version);
    try testing.expect(std.mem.indexOf(u8, try read(arena, try fixture.path(arena, "opt/mc/etc/metacodes/install.json")), "0.4.0") != null);
    try testing.expectError(error.FileNotFound, read(arena, try fixture.path(arena, "opt/mc/share/doc/OLD.md")));
    try testing.expectEqualStrings("daemon", try read(arena, try fixture.path(arena, "opt/mc/vendor/tinykg/tinykgd")));
    try testing.expectEqualStrings("{}", try read(arena, try fixture.path(arena, "opt/mc/state/config.json")));
    // Reinstalling the same version removes nothing.
    _ = try run(arena, testing.io, newer, .{ .prefix = prefix, .upgrade = true, .self_check = false }, &log.writer);
    try testing.expectEqualStrings("exe", try read(arena, try fixture.path(arena, "opt/mc/bin/metacodes")));
}

test "a reinstall or upgrade keeps the recorded state root unless --state-dir names another" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);

    const prefix = try fixture.path(arena, "opt/mc");
    const shared = try fixture.path(arena, "home/.metacodes");
    const record_path = try fixture.path(arena, "opt/mc/etc/metacodes/install.json");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .state_dir = shared, .self_check = false }, &log.writer);
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const newer = try fixture.unit(arena, "0.4.0", &unit_files);

    // No --state-dir on the upgrade: the absolute root stays.
    const upgraded = try run(arena, testing.io, newer, .{ .prefix = prefix, .upgrade = true, .self_check = false }, &log.writer);
    try testing.expectEqualStrings(shared, upgraded.state_root);
    try testing.expect(std.mem.indexOf(u8, try read(arena, record_path), shared) != null);
    // Same version again, still no --state-dir: unchanged.
    try testing.expectEqualStrings(shared, (try run(arena, testing.io, newer, .{ .prefix = prefix, .self_check = false }, &log.writer)).state_root);

    // An explicit --state-dir re-points it.
    const other = try fixture.path(arena, "elsewhere");
    try testing.expectEqualStrings(other, (try run(arena, testing.io, newer, .{ .prefix = prefix, .state_dir = other, .self_check = false }, &log.writer)).state_root);

    // A fresh install defaults to <prefix>/state, and keeps it relative.
    const fresh = try fixture.path(arena, "opt/fresh");
    const first = try run(arena, testing.io, newer, .{ .prefix = fresh, .self_check = false }, &log.writer);
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ fresh, "state" }), first.state_root);
    try testing.expect(std.mem.indexOf(u8, try read(arena, try fixture.path(arena, "opt/fresh/etc/metacodes/install.json")), "\"state_root\": \"state\"") != null);
}

const bundled_models_fixture = "[models]\ndefault = 200000\n";

const LegacyFixture = struct {
    fixture: Fixture = .{ .tmp = undefined },
    prefix: []const u8 = "",
    home: []const u8 = "",
    shared: []const u8 = "",
    legacy: []const u8 = "",
    newer: []const u8 = "",

    fn init(self: *LegacyFixture, arena: std.mem.Allocator) !void {
        try self.fixture.init();
        self.prefix = try self.fixture.path(arena, "opt/mc");
        self.home = try self.fixture.path(arena, "home");
        self.shared = try self.fixture.path(arena, "home/.metacodes");
        self.legacy = try self.fixture.path(arena, "opt/mc/state");
        var log: std.Io.Writer.Allocating = .init(arena);
        _ = try run(arena, testing.io, try self.fixture.unit(arena, "0.16.0", &unit_files), .{ .prefix = self.prefix, .self_check = false, .local_config_template = "template" }, &log.writer);
        try self.fixture.tmp.dir.deleteTree(testing.io, "unit");
        self.newer = try self.fixture.unit(arena, "0.17.0", &unit_files);
    }

    fn put(self: *LegacyFixture, arena: std.mem.Allocator, rel: []const u8, data: []const u8) !void {
        const full = try self.fixture.path(arena, rel);
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(full).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = full, .data = data });
    }

    fn upgrade(self: *LegacyFixture, arena: std.mem.Allocator, log: *std.Io.Writer) !Outcome {
        return run(arena, testing.io, self.newer, .{ .prefix = self.prefix, .upgrade = true, .shared_state = true, .home = self.home, .self_check = false, .local_config_template = "template", .bundled_models = bundled_models_fixture }, log);
    }

    fn record(self: *LegacyFixture, arena: std.mem.Allocator) ![]u8 {
        return read(arena, try self.fixture.path(arena, "opt/mc/etc/metacodes/install.json"));
    }
};

test "the switch to the shared root moves the legacy state there, beside what MetaWork left (#1238)" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var legacy: LegacyFixture = .{};
    try legacy.init(arena);
    defer legacy.fixture.tmp.cleanup();
    try legacy.put(arena, "opt/mc/state/auth.json", "auth");
    try legacy.put(arena, "opt/mc/state/oauth/metask.json", "oauth");
    try legacy.put(arena, "opt/mc/state/projects/p/s1/transcript.jsonl", "session");
    try legacy.put(arena, "opt/mc/state/agentcore/sessions/cli/artifact", "cli artifact");
    try legacy.put(arena, "opt/mc/state/cache/models/m.json", "old cache");
    try legacy.put(arena, "home/.metacodes/agentcore/sessions/metawork/artifact", "metawork artifact");
    try legacy.put(arena, "home/.metacodes/cache/models/m.json", "new cache");

    var log: std.Io.Writer.Allocating = .init(arena);
    const outcome = try legacy.upgrade(arena, &log.writer);
    try testing.expectEqualStrings(legacy.shared, outcome.state_root);
    try testing.expect(std.mem.indexOf(u8, try legacy.record(arena), legacy.shared) != null);
    try testing.expectEqualStrings("auth", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/auth.json")));
    try testing.expectEqualStrings("oauth", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/oauth/metask.json")));
    try testing.expectEqualStrings("session", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/projects/p/s1/transcript.jsonl")));
    try testing.expectEqualStrings("cli artifact", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/agentcore/sessions/cli/artifact")));
    try testing.expectEqualStrings("metawork artifact", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/agentcore/sessions/metawork/artifact")));
    try testing.expectEqualStrings("new cache", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/cache/models/m.json")));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, legacy.legacy, .{}));
    try testing.expect(std.mem.indexOf(u8, log.written(), "moved your settings, sign-in and sessions") != null);
}

test "the switch keeps the legacy root when the shared root already holds another sign-in (#1238)" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var legacy: LegacyFixture = .{};
    try legacy.init(arena);
    defer legacy.fixture.tmp.cleanup();
    try legacy.put(arena, "opt/mc/state/auth.json", "current");
    try legacy.put(arena, "home/.metacodes/auth.json", "stale");

    var log: std.Io.Writer.Allocating = .init(arena);
    const outcome = try legacy.upgrade(arena, &log.writer);
    try testing.expectEqualStrings(legacy.legacy, outcome.state_root);
    try testing.expect(std.mem.indexOf(u8, try legacy.record(arena), "\"state_root\": \"state\"") != null);
    try testing.expectEqualStrings("current", try read(arena, try legacy.fixture.path(arena, "opt/mc/state/auth.json")));
    try testing.expectEqualStrings("stale", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/auth.json")));
    try testing.expect(std.mem.indexOf(u8, log.written(), "already holds another set") != null);
}

test "the switch with nothing in the legacy root moves nothing and says nothing about it (#1238)" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var legacy: LegacyFixture = .{};
    try legacy.init(arena);
    defer legacy.fixture.tmp.cleanup();

    var log: std.Io.Writer.Allocating = .init(arena);
    const outcome = try legacy.upgrade(arena, &log.writer);
    try testing.expectEqualStrings(legacy.shared, outcome.state_root);
    try testing.expect(std.mem.indexOf(u8, log.written(), "your settings") == null);
}

test "a shared root holding only the bundled models.toml takes the legacy state and its own models.toml (#1238)" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var legacy: LegacyFixture = .{};
    try legacy.init(arena);
    defer legacy.fixture.tmp.cleanup();
    try legacy.put(arena, "opt/mc/state/auth.json", "auth");
    try legacy.put(arena, "opt/mc/state/models.toml", "[models]\nmine = 1000\n");
    try legacy.put(arena, "home/.metacodes/models.toml", bundled_models_fixture);

    var log: std.Io.Writer.Allocating = .init(arena);
    const outcome = try legacy.upgrade(arena, &log.writer);
    try testing.expectEqualStrings(legacy.shared, outcome.state_root);
    try testing.expectEqualStrings("auth", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/auth.json")));
    try testing.expectEqualStrings("[models]\nmine = 1000\n", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/models.toml")));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, legacy.legacy, .{}));
    var shared = try std.Io.Dir.cwd().openDir(testing.io, legacy.shared, .{ .iterate = true });
    defer shared.close(testing.io);
    var entries = shared.iterate();
    while (try entries.next(testing.io)) |entry| try testing.expect(std.mem.indexOf(u8, entry.name, ".replaced-") == null);
    try testing.expect(std.mem.indexOf(u8, log.written(), "moved your settings, sign-in and sessions") != null);
}

test "a shared root holding an older known bundled models.toml takes the legacy state and its own models.toml" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var legacy: LegacyFixture = .{};
    try legacy.init(arena);
    defer legacy.fixture.tmp.cleanup();
    const old_stock = "[models]\n\"older\" = 128000\n";
    const known = [_][]const u8{ old_stock, bundled_models_fixture };
    try legacy.put(arena, "opt/mc/state/auth.json", "auth");
    try legacy.put(arena, "opt/mc/state/models.toml", "[models]\nmine = 1000\n");
    try legacy.put(arena, "home/.metacodes/models.toml", old_stock);

    var log: std.Io.Writer.Allocating = .init(arena);
    const outcome = try run(arena, testing.io, legacy.newer, .{
        .prefix = legacy.prefix,
        .upgrade = true,
        .shared_state = true,
        .home = legacy.home,
        .self_check = false,
        .local_config_template = "template",
        .bundled_models = bundled_models_fixture,
        .known_bundled_models = &known,
    }, &log.writer);
    try testing.expectEqualStrings(legacy.shared, outcome.state_root);
    try testing.expectEqualStrings("[models]\nmine = 1000\n", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/models.toml")));
}

test "a shared root whose models.toml differs from the bundled one keeps the legacy root (#1238)" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var legacy: LegacyFixture = .{};
    try legacy.init(arena);
    defer legacy.fixture.tmp.cleanup();
    try legacy.put(arena, "opt/mc/state/auth.json", "auth");
    try legacy.put(arena, "home/.metacodes/models.toml", bundled_models_fixture ++ "edited = 1\n");

    var log: std.Io.Writer.Allocating = .init(arena);
    const outcome = try legacy.upgrade(arena, &log.writer);
    try testing.expectEqualStrings(legacy.legacy, outcome.state_root);
    try testing.expectEqualStrings("auth", try read(arena, try legacy.fixture.path(arena, "opt/mc/state/auth.json")));
    try testing.expectEqualStrings(bundled_models_fixture ++ "edited = 1\n", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/models.toml")));
    try testing.expect(std.mem.indexOf(u8, log.written(), "already holds another set") != null);
}

test "a legacy models.toml that cannot be moved, a link or another spelling, never reports moved with it left behind (#1238)" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    {
        var legacy: LegacyFixture = .{};
        try legacy.init(arena);
        defer legacy.fixture.tmp.cleanup();
        try legacy.put(arena, "opt/mc/state/auth.json", "auth");
        try legacy.put(arena, "opt/mc/state/mine.toml", "[models]\nmine = 1000\n");
        try legacy.fixture.tmp.dir.symLink(testing.io, "mine.toml", "opt/mc/state/models.toml", .{});
        try legacy.put(arena, "home/.metacodes/models.toml", bundled_models_fixture);

        var log: std.Io.Writer.Allocating = .init(arena);
        const outcome = try legacy.upgrade(arena, &log.writer);
        try testing.expectEqualStrings(legacy.legacy, outcome.state_root);
        try testing.expectEqualStrings("auth", try read(arena, try legacy.fixture.path(arena, "opt/mc/state/auth.json")));
        try testing.expectEqualStrings("[models]\nmine = 1000\n", try read(arena, try legacy.fixture.path(arena, "opt/mc/state/models.toml")));
        try testing.expectEqualStrings(bundled_models_fixture, try read(arena, try legacy.fixture.path(arena, "home/.metacodes/models.toml")));
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try legacy.fixture.path(arena, "home/.metacodes/auth.json"), .{}));
        try testing.expect(std.mem.indexOf(u8, log.written(), "kept your settings, sign-in and sessions") != null);
    }
    {
        var legacy: LegacyFixture = .{};
        try legacy.init(arena);
        defer legacy.fixture.tmp.cleanup();
        try legacy.put(arena, "opt/mc/state/auth.json", "auth");
        try legacy.put(arena, "opt/mc/state/MODELS.TOML", "[models]\nmine = 1000\n");
        try legacy.put(arena, "home/.metacodes/models.toml", bundled_models_fixture);

        var log: std.Io.Writer.Allocating = .init(arena);
        const outcome = try legacy.upgrade(arena, &log.writer);
        if (std.mem.eql(u8, outcome.state_root, legacy.shared)) {
            try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, legacy.legacy, .{}));
            try testing.expectEqualStrings("[models]\nmine = 1000\n", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/MODELS.TOML")));
            try testing.expectEqualStrings("auth", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/auth.json")));
        } else {
            try testing.expectEqualStrings(legacy.legacy, outcome.state_root);
            try testing.expectEqualStrings("[models]\nmine = 1000\n", try read(arena, try legacy.fixture.path(arena, "opt/mc/state/MODELS.TOML")));
            try testing.expectEqualStrings("auth", try read(arena, try legacy.fixture.path(arena, "opt/mc/state/auth.json")));
        }
    }
}

test "a file the install cannot replace is refused as such, not as a bare AccessDenied" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .self_check = false }, &log.writer);
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const newer = try fixture.unit(arena, "0.4.0", &[_][2][]const u8{ .{ "bin/metacodes", "exe 0.4" }, unit_files[1], unit_files[2] });
    const bin = try arena.dupeZ(u8, try fixture.path(arena, "opt/mc/bin"));
    try testing.expectEqual(@as(c_int, 0), @import("platform").fs.chmod(bin.ptr, 0o500));
    defer _ = @import("platform").fs.chmod(bin.ptr, 0o700);
    try testing.expectError(error.ReplaceRefused, run(arena, testing.io, newer, .{ .prefix = prefix, .upgrade = true, .self_check = false }, &log.writer));
}

test "a .metacodes-new copy an interrupted install left beside a file does not stop the next install" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .self_check = false }, &log.writer);
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const newer = try fixture.unit(arena, "0.4.0", &[_][2][]const u8{ .{ "bin/metacodes", "exe 0.4" }, unit_files[1], unit_files[2] });
    const leftovers = [_][]const u8{ "opt/mc/bin/metacodes.metacodes-new", "opt/mc/manifest.json.metacodes-new" };
    for (leftovers) |rel| try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = "half a copy" });

    const outcome = try run(arena, testing.io, newer, .{ .prefix = prefix, .upgrade = true, .self_check = false }, &log.writer);
    try testing.expectEqualStrings("0.4.0", outcome.version);
    try testing.expect((try measure(arena, testing.io, prefix)).intact());
    try testing.expectEqualStrings("exe 0.4", try read(arena, try fixture.path(arena, "opt/mc/bin/metacodes")));
    for (leftovers) |rel| try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, rel, .{}));
}

test "a replace that fails removes the copy it staged beside the file" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .self_check = false }, &log.writer);
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const newer = try fixture.unit(arena, "0.4.0", &[_][2][]const u8{ .{ "bin/metacodes", "exe 0.4" }, unit_files[1], unit_files[2] });
    try fixture.tmp.dir.deleteFile(testing.io, "opt/mc/vendor/tinykg/tinykgd");
    try fixture.tmp.dir.createDirPath(testing.io, "opt/mc/vendor/tinykg/tinykgd/occupied");

    try testing.expectError(error.ReplaceFailed, run(arena, testing.io, newer, .{ .prefix = prefix, .upgrade = true, .self_check = false }, &log.writer));
    try testing.expectEqualStrings("exe 0.4", try read(arena, try fixture.path(arena, "opt/mc/bin/metacodes")));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/vendor/tinykg/tinykgd.metacodes-new", .{}));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "opt/mc/bin/metacodes.metacodes-new", .{}));
}

test "a marker naming the legacy root does not adopt a shared root entry it never listed (#1238)" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var legacy: LegacyFixture = .{};
    try legacy.init(arena);
    defer legacy.fixture.tmp.cleanup();
    try legacy.put(arena, "opt/mc/state/auth.json", "auth");
    try legacy.put(arena, "home/.metacodes/oauth/metask.json", "oauth");
    try legacy.put(arena, "home/.metacodes/config.json", "someone else's config");
    const marker = legacy.legacy;
    try legacy.put(arena, "home/.metacodes/.metacodes-migration", marker);

    var log: std.Io.Writer.Allocating = .init(arena);
    const outcome = try legacy.upgrade(arena, &log.writer);
    try testing.expectEqualStrings(legacy.legacy, outcome.state_root);
    try testing.expectEqualStrings("auth", try read(arena, try legacy.fixture.path(arena, "opt/mc/state/auth.json")));
    try testing.expectEqualStrings("someone else's config", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/config.json")));
    try testing.expectEqualStrings("oauth", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/oauth/metask.json")));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try legacy.fixture.path(arena, "home/.metacodes/auth.json"), .{}));
    try testing.expectEqualStrings(marker, try read(arena, try legacy.fixture.path(arena, "home/.metacodes/.metacodes-migration")));
    try testing.expect(std.mem.indexOf(u8, log.written(), "already holds another set") != null);
}

test "a journal line cut short by a crash lists nothing, so a shared root entry of that name stays someone else's (#1238)" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var legacy: LegacyFixture = .{};
    try legacy.init(arena);
    defer legacy.fixture.tmp.cleanup();
    try legacy.put(arena, "opt/mc/state/auth.json", "auth");
    try legacy.put(arena, "home/.metacodes/config.json", "moved config");
    try legacy.put(arena, "home/.metacodes/oauth/metask.json", "someone else's oauth");
    const marker = try std.fmt.allocPrint(arena, "{s}\nconfig.json\noauth", .{legacy.legacy});
    try legacy.put(arena, "home/.metacodes/.metacodes-migration", marker);

    var log: std.Io.Writer.Allocating = .init(arena);
    const outcome = try legacy.upgrade(arena, &log.writer);
    try testing.expectEqualStrings(legacy.legacy, outcome.state_root);
    try testing.expectEqualStrings("auth", try read(arena, try legacy.fixture.path(arena, "opt/mc/state/auth.json")));
    try testing.expectEqualStrings("someone else's oauth", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/oauth/metask.json")));
    try testing.expectEqualStrings("moved config", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/config.json")));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try legacy.fixture.path(arena, "home/.metacodes/auth.json"), .{}));
    try testing.expectEqualStrings(marker, try read(arena, try legacy.fixture.path(arena, "home/.metacodes/.metacodes-migration")));
    try testing.expect(std.mem.indexOf(u8, log.written(), "already holds another set") != null);
}

test "a rerun after every entry was moved removes the marker that names the legacy root (#1238)" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var legacy: LegacyFixture = .{};
    try legacy.init(arena);
    defer legacy.fixture.tmp.cleanup();
    try legacy.put(arena, "home/.metacodes/auth.json", "auth");
    try legacy.put(arena, "home/.metacodes/.metacodes-migration", try std.fmt.allocPrint(arena, "{s}\nauth.json\n", .{legacy.legacy}));

    var log: std.Io.Writer.Allocating = .init(arena);
    const outcome = try legacy.upgrade(arena, &log.writer);
    try testing.expectEqualStrings(legacy.shared, outcome.state_root);
    try testing.expectEqualStrings("auth", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/auth.json")));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try legacy.fixture.path(arena, "home/.metacodes/.metacodes-migration"), .{}));
    try testing.expectEqualStrings("", log.written());
}

test "the marker lists each entry before it is moved (#1238)" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var legacy: LegacyFixture = .{};
    try legacy.init(arena);
    defer legacy.fixture.tmp.cleanup();
    try std.Io.Dir.cwd().deleteFile(testing.io, try legacy.fixture.path(arena, "opt/mc/state/.env.example"));
    try legacy.put(arena, "opt/mc/state/auth.json", "auth");
    try legacy.put(arena, "home/.metacodes/logs/new.log", "new log");
    const locked = try arena.dupeZ(u8, legacy.legacy);
    try testing.expectEqual(@as(c_int, 0), @import("platform").fs.chmod(locked.ptr, 0o500));
    defer _ = @import("platform").fs.chmod(locked.ptr, 0o700);
    try legacy.put(arena, "home/.metacodes/.metacodes-migration", try std.fmt.allocPrint(arena, "{s}\n", .{legacy.legacy}));

    var log: std.Io.Writer.Allocating = .init(arena);
    const outcome = try run(arena, testing.io, legacy.newer, .{ .prefix = legacy.prefix, .upgrade = true, .shared_state = true, .home = legacy.home, .self_check = false }, &log.writer);
    try testing.expectEqualStrings(legacy.legacy, outcome.state_root);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}\nauth.json\n", .{legacy.legacy}), try read(arena, try legacy.fixture.path(arena, "home/.metacodes/.metacodes-migration")));
}

test "a move interrupted part way is finished by the next run (#1238)" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var legacy: LegacyFixture = .{};
    try legacy.init(arena);
    defer legacy.fixture.tmp.cleanup();
    try legacy.put(arena, "opt/mc/state/auth.json", "auth");
    try legacy.put(arena, "opt/mc/state/projects/p/s1/transcript.jsonl", "session");
    try legacy.put(arena, "home/.metacodes/config.json", "config");
    try legacy.put(arena, "home/.metacodes/oauth/metask.json", "oauth");
    try legacy.put(arena, "home/.metacodes/.metacodes-migration", try std.fmt.allocPrint(arena, "{s}\nconfig.json\noauth\n", .{legacy.legacy}));

    var log: std.Io.Writer.Allocating = .init(arena);
    const outcome = try legacy.upgrade(arena, &log.writer);
    try testing.expectEqualStrings(legacy.shared, outcome.state_root);
    try testing.expectEqualStrings("auth", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/auth.json")));
    try testing.expectEqualStrings("session", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/projects/p/s1/transcript.jsonl")));
    try testing.expectEqualStrings("config", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/config.json")));
    try testing.expectEqualStrings("oauth", try read(arena, try legacy.fixture.path(arena, "home/.metacodes/oauth/metask.json")));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, legacy.legacy, .{}));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try legacy.fixture.path(arena, "home/.metacodes/.metacodes-migration"), .{}));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "moved your settings, sign-in and sessions from {s} to {s}\n", .{ legacy.legacy, legacy.shared }), log.written());
}

test "a failed move after the bundled models.toml was set aside puts it back (#1238)" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var legacy: LegacyFixture = .{};
    try legacy.init(arena);
    defer legacy.fixture.tmp.cleanup();
    try std.Io.Dir.cwd().deleteFile(testing.io, try legacy.fixture.path(arena, "opt/mc/state/.env.example"));
    try legacy.put(arena, "opt/mc/state/models.toml", "[models]\nmine = 1000\n");
    try legacy.put(arena, "home/.metacodes/models.toml", bundled_models_fixture);
    const locked = try arena.dupeZ(u8, legacy.legacy);
    try testing.expectEqual(@as(c_int, 0), @import("platform").fs.chmod(locked.ptr, 0o500));
    defer _ = @import("platform").fs.chmod(locked.ptr, 0o700);

    var log: std.Io.Writer.Allocating = .init(arena);
    const outcome = try run(arena, testing.io, legacy.newer, .{ .prefix = legacy.prefix, .upgrade = true, .shared_state = true, .home = legacy.home, .self_check = false, .bundled_models = bundled_models_fixture }, &log.writer);
    try testing.expectEqualStrings(legacy.legacy, outcome.state_root);
    try testing.expectEqualStrings(bundled_models_fixture, try read(arena, try legacy.fixture.path(arena, "home/.metacodes/models.toml")));
    try testing.expectEqualStrings("[models]\nmine = 1000\n", try read(arena, try legacy.fixture.path(arena, "opt/mc/state/models.toml")));
    var shared = try std.Io.Dir.cwd().openDir(testing.io, legacy.shared, .{ .iterate = true });
    defer shared.close(testing.io);
    var entries = shared.iterate();
    while (try entries.next(testing.io)) |entry| try testing.expect(std.mem.indexOf(u8, entry.name, ".replaced-") == null);
    try testing.expect(std.mem.indexOf(u8, log.written(), "failed (") != null);
}

test "a move that fails part way is undone and the legacy root kept (#1238)" {
    if (is_windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var legacy: LegacyFixture = .{};
    try legacy.init(arena);
    defer legacy.fixture.tmp.cleanup();
    try legacy.put(arena, "opt/mc/state/auth.json", "auth");
    try legacy.put(arena, "opt/mc/state/config.json", "config");
    try legacy.put(arena, "opt/mc/state/logs/old.log", "old log");
    try legacy.put(arena, "home/.metacodes/logs/new.log", "new log");
    const locked = try arena.dupeZ(u8, try legacy.fixture.path(arena, "home/.metacodes/logs"));
    try testing.expectEqual(@as(c_int, 0), @import("platform").fs.chmod(locked.ptr, 0o500));
    defer _ = @import("platform").fs.chmod(locked.ptr, 0o700);

    var log: std.Io.Writer.Allocating = .init(arena);
    const outcome = try legacy.upgrade(arena, &log.writer);
    try testing.expectEqualStrings(legacy.legacy, outcome.state_root);
    try testing.expect(std.mem.indexOf(u8, try legacy.record(arena), "\"state_root\": \"state\"") != null);
    try testing.expectEqualStrings("auth", try read(arena, try legacy.fixture.path(arena, "opt/mc/state/auth.json")));
    try testing.expectEqualStrings("config", try read(arena, try legacy.fixture.path(arena, "opt/mc/state/config.json")));
    try testing.expectEqualStrings("old log", try read(arena, try legacy.fixture.path(arena, "opt/mc/state/logs/old.log")));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, try legacy.fixture.path(arena, "home/.metacodes/auth.json"), .{}));
    try testing.expect(std.mem.indexOf(u8, log.written(), "failed (") != null);
}

test "install and upgrade rewrite the .env.example template and never create or touch .env (#486)" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    const example = try fixture.path(arena, "opt/mc/state/.env.example");
    const env = try fixture.path(arena, "opt/mc/state/.env");

    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{
        .prefix = prefix,
        .self_check = false,
        .local_config_template = "# template 0.3.0\n",
    }, &log.writer);
    try testing.expectEqualStrings("# template 0.3.0\n", try read(arena, example));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, env, .{}));

    // The user's file survives an upgrade byte for byte; the template follows
    // the version installed.
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "opt/mc/state/.env", .data = "DEEPSEEK_API_KEY=mine\n" });
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.4.0", &unit_files), .{
        .prefix = prefix,
        .upgrade = true,
        .self_check = false,
        .local_config_template = "# template 0.4.0\n",
    }, &log.writer);
    try testing.expectEqualStrings("# template 0.4.0\n", try read(arena, example));
    try testing.expectEqualStrings("DEEPSEEK_API_KEY=mine\n", try read(arena, env));
}

test "the record names its update source: set, kept across reinstalls, replaced and cleared" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    const unit = try fixture.unit(arena, "0.3.0", &unit_files);

    // A fresh install without either option: the default, and no member.
    const fresh = try run(arena, testing.io, unit, .{ .prefix = prefix, .self_check = false }, &log.writer);
    try testing.expect(fresh.update_source == .default_release);
    try testing.expect(std.mem.indexOf(u8, try read(arena, try fixture.path(arena, "opt/mc/etc/metacodes/install.json")), "update_source") == null);
    try testing.expect((try readRecord(arena, testing.io, prefix)).update_source == .default_release);

    const mirror = try release_source.parseBase(arena, "https://mirror.example/metacodes/releases/");
    const named = try run(arena, testing.io, unit, .{ .prefix = prefix, .update_source = .{ .set = mirror }, .self_check = false }, &log.writer);
    try testing.expect(named.update_source == .default_release);
    try testing.expect(std.mem.indexOf(u8, try read(arena, try fixture.path(arena, "opt/mc/etc/metacodes/install.json")), "update_source") == null);
    const kept = try run(arena, testing.io, unit, .{ .prefix = prefix, .self_check = false }, &log.writer);
    try testing.expect(kept.update_source == .default_release);
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const newer = try fixture.unit(arena, "0.4.0", &unit_files);
    _ = try run(arena, testing.io, newer, .{ .prefix = prefix, .upgrade = true, .self_check = false }, &log.writer);
    try testing.expect((try readRecord(arena, testing.io, prefix)).update_source == .default_release);

    const checkout = try release_source.parseCheckout(arena, "/home/me/src/metacodes");
    _ = try run(arena, testing.io, newer, .{ .prefix = prefix, .update_source = .{ .set = checkout }, .self_check = false }, &log.writer);
    try testing.expect((try readRecord(arena, testing.io, prefix)).update_source.eql(checkout));
    const stable_again = try fixture.channelUnit(arena, "0.4.0", .stable, &unit_files);
    _ = try run(arena, testing.io, stable_again, .{ .prefix = prefix, .self_check = false }, &log.writer);
    try testing.expect((try readRecord(arena, testing.io, prefix)).update_source == .default_release);
    try testing.expect(std.mem.indexOf(u8, try read(arena, try fixture.path(arena, "opt/mc/etc/metacodes/install.json")), "update_source") == null);
}

test "a stable unit over a development install updates from the default base; --checkout and a pre unit keep their choice; --release-base records nothing" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    const record_path = try fixture.path(arena, "opt/mc/etc/metacodes/install.json");
    const checkout = try release_source.parseCheckout(arena, "/home/me/src/metacodes");

    const dev = try fixture.channelUnit(arena, "0.3.0-dev", .pre, &unit_files);
    _ = try run(arena, testing.io, dev, .{ .prefix = prefix, .update_source = .{ .set = checkout }, .self_check = false }, &log.writer);
    const pre_kept = try run(arena, testing.io, dev, .{ .prefix = prefix, .self_check = false }, &log.writer);
    try testing.expect(pre_kept.update_source.eql(checkout));
    try testing.expect((try readRecord(arena, testing.io, prefix)).update_source.eql(checkout));

    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const stable = try fixture.channelUnit(arena, "0.3.0", .stable, &unit_files);
    log.clearRetainingCapacity();
    const switched = try run(arena, testing.io, stable, .{ .prefix = prefix, .upgrade = true, .self_check = false, .verbose = true }, &log.writer);
    try testing.expect(switched.update_source == .default_release);
    try testing.expect((try readRecord(arena, testing.io, prefix)).update_source == .default_release);
    try testing.expect(std.mem.indexOf(u8, try read(arena, record_path), "update_source") == null);
    try testing.expect(std.mem.indexOf(u8, log.written(), "updates from: " ++ release_source.default_release_base ++ "\n") != null);
    try testing.expect(std.mem.indexOf(u8, log.written(), "/home/me/src/metacodes") == null);

    log.clearRetainingCapacity();
    const dev_at_tag = try run(arena, testing.io, stable, .{ .prefix = prefix, .update_source = .{ .set = checkout }, .self_check = false }, &log.writer);
    try testing.expect(dev_at_tag.update_source.eql(checkout));
    try testing.expect((try readRecord(arena, testing.io, prefix)).update_source.eql(checkout));

    const mirror = try release_source.parseBase(arena, "https://mirror.example/metacodes/releases");
    const named = try run(arena, testing.io, stable, .{ .prefix = prefix, .update_source = .{ .set = mirror }, .self_check = false }, &log.writer);
    try testing.expect(named.update_source == .default_release);
    try testing.expect((try readRecord(arena, testing.io, prefix)).update_source == .default_release);
}

test "a malformed update_source is dropped with a note and never costs the state root" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    const shared = try fixture.path(arena, "home/.metacodes");
    const unit = try fixture.unit(arena, "0.3.0", &unit_files);
    _ = try run(arena, testing.io, unit, .{ .prefix = prefix, .state_dir = shared, .self_check = false }, &log.writer);

    for ([_][]const u8{
        "\"update_source\": \"https://mirror.example/r\"",
        "\"update_source\": {\"kind\": \"release\", \"base\": \"http://mirror.example/r\"}",
        "\"update_source\": {\"kind\": \"checkout\", \"path\": \"relative\"}",
    }) |member| {
        const record = try std.fmt.allocPrint(arena, "{{\"schema_version\": \"{s}\", \"version\": \"0.3.0\", \"state_root\": \"{s}\", {s}}}\n", .{ state_root.manifest_schema, shared, member });
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "opt/mc/etc/metacodes/install.json", .data = record });
        const read_back = try readRecord(arena, testing.io, prefix);
        try testing.expect(read_back.invalid_update_source);
        try testing.expectEqualStrings(shared, read_back.state_root);

        log.clearRetainingCapacity();
        const outcome = try run(arena, testing.io, unit, .{ .prefix = prefix, .self_check = false }, &log.writer);
        try testing.expectEqualStrings(shared, outcome.state_root);
        try testing.expect(outcome.update_source == .default_release);
        try testing.expect(std.mem.indexOf(u8, log.written(), "ignoring the install record's update_source") != null);
    }
}

test "measuring an install for update: intact, a missing or altered file, a half-written record, a damaged SDK" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    try testing.expectError(error.NoInstallRecord, measure(arena, testing.io, prefix));

    const sdk_dir = try fixture.path(arena, "sdk");
    try fixture.tmp.dir.createDirPath(testing.io, "sdk/lib");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "sdk/lib/libagentcore.a", .data = "lib" });
    const lib_hex = std.fmt.bytesToHex(blk: {
        var d: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash("lib", &d, .{});
        break :blk d;
    }, .lower);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "sdk/manifest.json", .data = try std.fmt.allocPrint(arena, "{{\"name\":\"agentcore\",\"files\":[{{\"path\":\"lib/libagentcore.a\",\"sha256\":\"{s}\"}}]}}", .{&lib_hex}) });
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.0", &unit_files), .{ .prefix = prefix, .sdk = .{ .install = sdk_dir }, .self_check = false }, &log.writer);

    const intact = try measure(arena, testing.io, prefix);
    try testing.expect(intact.intact());
    try testing.expectEqualStrings("0.3.0", intact.installedVersion());
    try testing.expect(intact.sdk != null);

    // An altered file.
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "opt/mc/vendor/tinykg/tinykgd", .data = "tampered" });
    try testing.expect(std.mem.indexOf(u8, (try measure(arena, testing.io, prefix)).problem.?, "vendor/tinykg/tinykgd") != null);
    // A missing one.
    try fixture.tmp.dir.deleteFile(testing.io, "opt/mc/vendor/tinykg/tinykgd");
    try testing.expect(std.mem.indexOf(u8, (try measure(arena, testing.io, prefix)).problem.?, "vendor/tinykg/tinykgd") != null);
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .self_check = false }, &log.writer);
    try testing.expect((try measure(arena, testing.io, prefix)).intact());

    // A damaged SDK file.
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "opt/mc/sdk/agentcore/lib/libagentcore.a", .data = "x" });
    try testing.expect(std.mem.indexOf(u8, (try measure(arena, testing.io, prefix)).problem.?, "sdk/agentcore/lib/libagentcore.a") != null);
    _ = try run(arena, testing.io, try fixture.path(arena, "unit"), .{ .prefix = prefix, .sdk = .{ .install = sdk_dir }, .self_check = false }, &log.writer);

    // The record already names the next version, the manifest is still the
    // old one: not intact, and the higher version is the installed one.
    const record = try std.fmt.allocPrint(arena, "{{\"schema_version\": \"{s}\", \"version\": \"0.4.0\", \"state_root\": \"state\"}}\n", .{state_root.manifest_schema});
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "opt/mc/etc/metacodes/install.json", .data = record });
    const half = try measure(arena, testing.io, prefix);
    try testing.expect(!half.intact());
    try testing.expectEqualStrings("0.4.0", half.installedVersion());
    // Without manifest.json at all.
    try fixture.tmp.dir.deleteFile(testing.io, "opt/mc/manifest.json");
    const bare = try measure(arena, testing.io, prefix);
    try testing.expect(bare.manifest == null and !bare.intact());
    try testing.expectEqualStrings("0.4.0", bare.installedVersion());
}

test "the doctor state_root line parses paths with spaces" {
    const line = parseStateRootLine("tinykg x\nstate_root /a b/state source=install error=-\n").?;
    try testing.expectEqualStrings("/a b/state", line.path);
    try testing.expectEqualStrings("install", line.source);
    try testing.expect(parseStateRootLine("ripgrep /x\n") == null);
}

fn doctorUnit(fixture: *Fixture, arena: std.mem.Allocator, version: []const u8, reported_root: []const u8, exit_code: u8) ![]const u8 {
    const script = try std.fmt.allocPrint(arena,
        \\#!/bin/sh
        \\echo 'ripgrep /opt/mc/bin/rg sha256=0123'
        \\echo 'tinykg_daemon /opt/mc/vendor/tinykg/tinykgd sha256=4567'
        \\echo 'state_root {s} source=install error=-'
        \\echo 'doctor diagnostic' >&2
        \\exit {d}
        \\
    , .{ reported_root, exit_code });
    const files = [_][2][]const u8{ .{ "bin/metacodes", script }, unit_files[1], unit_files[2] };
    const dir = try fixture.unit(arena, version, &files);
    try fixture.tmp.dir.deleteFile(testing.io, "unit/bin/metacodes");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "unit/bin/metacodes", .data = script, .flags = .{ .permissions = .executable_file } });
    return dir;
}

test "a release install prints nothing of its own, a checkout install its paths and doctor: ok, verbose the doctor's report" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();

    const prefix = try fixture.path(arena, "opt/mc");
    const unit = try doctorUnit(&fixture, arena, "0.4.0", try std.fs.path.join(arena, &.{ prefix, "state" }), 0);
    const bin_dir = try fixture.path(arena, "bin");

    var brief: std.Io.Writer.Allocating = .init(arena);
    const released = try run(arena, testing.io, unit, .{ .prefix = prefix, .link_dir = bin_dir, .link_name = "mc", .local_config_template = "# template\n" }, &brief.writer);
    try testing.expectEqualStrings("", brief.written());
    try testing.expectEqual(Detail.brief, released.detail);
    try testing.expectEqualStrings("mc", released.command());

    var full: std.Io.Writer.Allocating = .init(arena);
    const checkout: UpdateSource = .{ .checkout = try fixture.path(arena, "src") };
    const built = try run(arena, testing.io, unit, .{ .prefix = prefix, .link_dir = bin_dir, .link_name = "mc", .update_source = .{ .set = checkout } }, &full.writer);
    try testing.expectEqual(Detail.full, built.detail);
    for ([_][]const u8{ "installed metacodes 0.4.0: 3 files verified under ", "state root: ", "updates from: the checkout ", "launcher: ", "\ndoctor: ok\n" }) |line| {
        try testing.expect(std.mem.indexOf(u8, full.written(), line) != null);
    }
    try testing.expect(std.mem.indexOf(u8, full.written(), "sha256=") == null);
    try testing.expect(std.mem.indexOf(u8, full.written(), "doctor diagnostic") == null);

    var verbose: std.Io.Writer.Allocating = .init(arena);
    const detailed = try run(arena, testing.io, unit, .{ .prefix = prefix, .update_source = .{ .set = .default_release }, .verbose = true }, &verbose.writer);
    try testing.expectEqual(Detail.verbose, detailed.detail);
    try testing.expect(std.mem.indexOf(u8, verbose.written(), "updates from: ") != null);
    try testing.expect(std.mem.indexOf(u8, verbose.written(), "ripgrep /opt/mc/bin/rg sha256=0123\ntinykg_daemon /opt/mc/vendor/tinykg/tinykgd sha256=4567\nstate_root ") != null);
    try testing.expect(std.mem.indexOf(u8, verbose.written(), "doctor: ok") == null);
}

test "a failing doctor's report goes to a file for a release install and to the log for a checkout install" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();

    const failing = try doctorUnit(&fixture, arena, "0.4.0", try fixture.path(arena, "opt/a/state"), 3);
    var log: std.Io.Writer.Allocating = .init(arena);
    try testing.expectError(error.SelfCheckFailed, run(arena, testing.io, failing, .{ .prefix = try fixture.path(arena, "opt/a") }, &log.writer));
    const report = try doctorReportPath(arena);
    defer std.Io.Dir.cwd().deleteFile(testing.io, report) catch {};
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "the installed metacodes failed its self-check; the details are in {s}\n", .{report}), log.written());
    const saved = try read(arena, report);
    try testing.expect(std.mem.startsWith(u8, saved, "doctor --strict exited with 3:\nripgrep /opt/mc/bin/rg sha256=0123\n"));
    try testing.expect(std.mem.indexOf(u8, saved, "doctor diagnostic\n") != null);

    log.clearRetainingCapacity();
    const checkout: UpdateSource = .{ .checkout = try fixture.path(arena, "src") };
    try testing.expectError(error.SelfCheckFailed, run(arena, testing.io, failing, .{ .prefix = try fixture.path(arena, "opt/a"), .update_source = .{ .set = checkout } }, &log.writer));
    try testing.expect(std.mem.indexOf(u8, log.written(), "doctor --strict exited with 3:\nripgrep /opt/mc/bin/rg sha256=0123\n") != null);
    try testing.expect(std.mem.indexOf(u8, log.written(), "doctor diagnostic\n") != null);

    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const elsewhere = try doctorUnit(&fixture, arena, "0.4.0", "/somewhere/else", 0);
    log.clearRetainingCapacity();
    try testing.expectError(error.SelfCheckFailed, run(arena, testing.io, elsewhere, .{ .prefix = try fixture.path(arena, "opt/b"), .verbose = true }, &log.writer));
    try testing.expect(std.mem.indexOf(u8, log.written(), "doctor --strict exited with 0:\nripgrep ") != null);
    try testing.expect(std.mem.indexOf(u8, log.written(), "the installed doctor resolved state_root /somewhere/else (source=install)") != null);
}

test "a release install prints only the line about moved state, and nothing when a switch moves nothing (#1238)" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();

    const home = try fixture.path(arena, "home");
    const shared = try std.fs.path.join(arena, &.{ home, ".metacodes" });
    const unit = try doctorUnit(&fixture, arena, "0.4.0", shared, 0);
    var log: std.Io.Writer.Allocating = .init(arena);

    const empty = try fixture.path(arena, "opt/empty");
    _ = try run(arena, testing.io, unit, .{ .prefix = empty, .self_check = false }, &log.writer);
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, unit, .{ .prefix = empty, .shared_state = true, .upgrade = true, .home = home }, &log.writer);
    try testing.expectEqualStrings("", log.written());

    try fixture.tmp.dir.deleteTree(testing.io, "home");
    const prefix = try fixture.path(arena, "opt/mc");
    _ = try run(arena, testing.io, unit, .{ .prefix = prefix, .self_check = false }, &log.writer);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "opt/mc/state/auth.json", .data = "{}" });
    log.clearRetainingCapacity();
    const outcome = try run(arena, testing.io, unit, .{ .prefix = prefix, .shared_state = true, .upgrade = true, .home = home }, &log.writer);
    try testing.expectEqualStrings(shared, outcome.state_root);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "moved your settings, sign-in and sessions from {s}{c}state to {s}\n", .{ prefix, std.fs.path.sep, shared }), log.written());
}

test "upgrade never moves an install to an older version unless asked" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const prefix = try fixture.path(arena, "opt/mc");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.4.0", &unit_files), .{ .prefix = prefix, .self_check = false }, &log.writer);
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const older = try fixture.unit(arena, "0.3.9", &.{.{ "bin/metacodes", "exe 0.3.9" }});

    // What an unattended "latest release" rerun does: refused, nothing replaced.
    log.clearRetainingCapacity();
    try testing.expectError(error.NewerVersionInstalled, run(arena, testing.io, older, .{ .prefix = prefix, .upgrade = true, .self_check = false }, &log.writer));
    try testing.expect(std.mem.indexOf(u8, log.written(), "holds metacodes 0.4.0, newer than 0.3.9") != null);
    try testing.expectEqualStrings("exe", try read(arena, try std.fs.path.join(arena, &.{ prefix, "bin", "metacodes" })));
    try testing.expect(std.mem.indexOf(u8, try read(arena, try fixture.path(arena, "opt/mc/etc/metacodes/install.json")), "0.4.0") != null);

    // Asked for: replaced, and said so.
    log.clearRetainingCapacity();
    const outcome = try run(arena, testing.io, older, .{ .prefix = prefix, .upgrade = true, .allow_downgrade = true, .self_check = false }, &log.writer);
    try testing.expectEqualStrings("0.3.9", outcome.version);
    try testing.expect(std.mem.indexOf(u8, log.written(), "replacing metacodes 0.4.0 with the older 0.3.9") != null);
    try testing.expectEqualStrings("exe 0.3.9", try read(arena, try std.fs.path.join(arena, &.{ prefix, "bin", "metacodes" })));

    // A newer version upgrades without asking; --force replaces either way.
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const newer = try fixture.unit(arena, "0.4.1", &unit_files);
    _ = try run(arena, testing.io, newer, .{ .prefix = prefix, .upgrade = true, .self_check = false }, &log.writer);
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    _ = try run(arena, testing.io, try fixture.unit(arena, "0.3.9", &unit_files), .{ .prefix = prefix, .force = true, .self_check = false }, &log.writer);
}

/// `isOlder` over one table: install.sh `version_older` and install.ps1
/// `Test-OlderVersion` copy the order, and scripts/tests/test_install_scripts.py
/// holds both to these rows (it reads them between the markers).
/// { candidate, installed, candidate precedes installed }
const version_order_cases = [_]struct { []const u8, []const u8, bool }{
    // BEGIN version order cases
    // The project's own versions: a release, the development builds around it, build metadata.
    .{ "0.3.1", "0.3.2-dev+5d9bef266f95", true },
    .{ "0.3.2-dev+5d9bef266f95", "0.3.2", true },
    .{ "0.2.2-dev+210d57de39ab.dirty", "0.3.1", true },
    .{ "0.3.2-dev+aaaa", "0.2.2-dev+210d57de39ab.dirty", false },
    .{ "0.5.0", "0.5.1-dev+fde6a685bb3d", true },
    // Builds of one version differ only in metadata: no order, no downgrade.
    .{ "0.3.2-dev+aaaa", "0.3.2-dev+bbbb.dirty", false },
    .{ "0.3.1", "0.3.1", false },
    .{ "1.0.0+build.1", "1.0.0", false },
    // Numbers compare as numbers at any length, past a double's precision too.
    .{ "0.9.0", "0.10.0", true },
    .{ "2.0.0", "10.0.0", true },
    .{ "9007199254740993.0.0", "9007199254740994.0.0", true },
    .{ "18446744073709551614.0.0", "18446744073709551615.0.0", true },
    // Pre-release identifiers: numbers numerically, before alphanumerics, which compare in ASCII order.
    .{ "1.0.0-2", "1.0.0-10", true },
    .{ "1.0.0-10", "1.0.0-2", false },
    .{ "1.0.0-1", "1.0.0-a", true },
    .{ "1.0.0-a", "1.0.0-1", false },
    .{ "1.0.0-B", "1.0.0-a", true },
    .{ "1.0.0-a", "1.0.0-B", false },
    .{ "1.0.0-alpha-1", "1.0.0-alpha-2", true },
    // The semver.org precedence chain, each neighbour both ways.
    .{ "1.0.0-alpha", "1.0.0-alpha.1", true },
    .{ "1.0.0-alpha.1", "1.0.0-alpha", false },
    .{ "1.0.0-alpha.1", "1.0.0-alpha.beta", true },
    .{ "1.0.0-alpha.beta", "1.0.0-alpha.1", false },
    .{ "1.0.0-alpha.beta", "1.0.0-beta", true },
    .{ "1.0.0-beta", "1.0.0-alpha.beta", false },
    .{ "1.0.0-beta", "1.0.0-beta.2", true },
    .{ "1.0.0-beta.2", "1.0.0-beta", false },
    .{ "1.0.0-beta.2", "1.0.0-beta.11", true },
    .{ "1.0.0-beta.11", "1.0.0-beta.2", false },
    .{ "1.0.0-beta.11", "1.0.0-rc.1", true },
    .{ "1.0.0-rc.1", "1.0.0-beta.11", false },
    .{ "1.0.0-rc.1", "1.0.0", true },
    .{ "1.0.0", "1.0.0-rc.1", false },
    // A version that does not parse is never older, on either side.
    .{ "nightly", "0.3.1", false },
    .{ "0.3.1", "nightly", false },
    .{ "01.0.0", "2.0.0", false },
    .{ "1.0", "2.0.0", false },
    .{ "1.0.0.0", "2.0.0", false },
    .{ "1.0.0-", "2.0.0", false },
    .{ "1.0.0+", "2.0.0", false },
    .{ "1.0.0-a..b", "2.0.0", false },
    .{ "1.0.0-a.", "2.0.0", false },
    .{ "1.0.0-01", "2.0.0", false },
    .{ "1.0.0-a_b", "2.0.0", false },
    .{ "1.0.0+a_b", "2.0.0", false },
    .{ "1.0.0", "18446744073709551616.0.0", false },
    // END version order cases
};

test "version order: pre-releases, build metadata and unparseable versions" {
    for (version_order_cases) |case| {
        if (isOlder(case[0], case[1]) != case[2]) {
            std.debug.print("isOlder(\"{s}\", \"{s}\") != {}\n", .{ case[0], case[1], case[2] });
            return error.TestUnexpectedResult;
        }
    }
}

test "launcherTarget reads back what launcherBody writes, and nothing else" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const paths: []const []const u8 = if (is_windows)
        &.{ "C:\\Users\\a b\\opt\\mc\\bin\\metacodes.exe", "C:\\100%\\done%%\\bin\\metacodes.exe" }
    else
        &.{ "/opt/mc/bin/metacodes", "/home/u/it's $HOME `x`/bin/metacodes", "/a''b/bin/metacodes" };
    for (paths) |path| {
        const body = try launcherBody(arena, path);
        try testing.expectEqualStrings(path, (try launcherTarget(arena, body)).?);
    }
    try testing.expect(try launcherTarget(arena, "#!/bin/sh\nexec /elsewhere/bin/metacodes \"$@\"\n") == null);
    try testing.expect(try launcherTarget(arena, "\x7fELF\x02\x01\x01") == null);
    try testing.expect(try launcherTarget(arena, "") == null);
}

test "the launcher passes its own path on as METACODES_LAUNCHER; the form before that still reads back (#482)" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "#!/bin/sh\n# metacodes launcher written by `metacodes install`\nexport METACODES_LAUNCHER=\"$0\"\nexec '/opt/mc/bin/metacodes' \"$@\"\n",
        try launcherBody(arena, "/opt/mc/bin/metacodes"),
    );
    // Every launcher written before #482: still this install's own, so a
    // rerun replaces it without --force.
    const before = "#!/bin/sh\n# metacodes launcher written by `metacodes install`\nexec '/opt/mc/bin/metacodes' \"$@\"\n";
    try testing.expectEqualStrings("/opt/mc/bin/metacodes", (try launcherTarget(arena, before)).?);
}

test "a launcher held by another metacodes install is named; this install's own in another form is replaced" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    var log: std.Io.Writer.Allocating = .init(arena);
    const bin_dir = try fixture.path(arena, "local/bin");
    const dev_prefix = try fixture.path(arena, "opt/metacodes-dev");
    const release_prefix = try fixture.path(arena, "opt/metacodes");

    // A development install owns the `metacodes` launcher (the layout a
    // `--dev --link-name metacodes` install leaves).
    const dev = try run(arena, testing.io, try fixture.unit(arena, "0.2.2-dev+210d57de39ab", &unit_files), .{ .prefix = dev_prefix, .link_dir = bin_dir, .self_check = false }, &log.writer);
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const release = try fixture.unit(arena, "0.3.1", &unit_files);

    log.clearRetainingCapacity();
    try testing.expectError(error.LinkOwnedByAnotherInstall, run(arena, testing.io, release, .{ .prefix = release_prefix, .link_dir = bin_dir, .upgrade = true, .self_check = false }, &log.writer));
    const expected = try std.fmt.allocPrint(arena, "{s} runs the metacodes 0.2.2-dev+210d57de39ab install at {s}\n", .{ dev.launcher.?, dev.prefix });
    try testing.expect(std.mem.indexOf(u8, log.written(), expected) != null);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, release_prefix, .{}));
    // Side by side under another name works.
    _ = try run(arena, testing.io, release, .{ .prefix = release_prefix, .link_dir = bin_dir, .link_name = "metacodes-release", .self_check = false }, &log.writer);

    // The dev install's own launcher, written in an older form, is not "taken".
    const older_form = try std.fmt.allocPrint(arena, "#!/bin/sh\n# metacodes launcher written by `metacodes install`\n# (an older form)\nexec '{s}' \"$@\"\n", .{dev.executable});
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "local/bin/metacodes", .data = older_form });
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const dev_again = try run(arena, testing.io, try fixture.unit(arena, "0.3.2-dev+aaaa", &unit_files), .{ .prefix = dev_prefix, .link_dir = bin_dir, .upgrade = true, .self_check = false }, &log.writer);
    try testing.expectEqualStrings(try launcherBody(arena, dev_again.executable), try read(arena, dev_again.launcher.?));

    // A launcher whose install is gone is still not overwritten silently.
    try std.Io.Dir.cwd().deleteTree(testing.io, dev_prefix);
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const release_again = try fixture.unit(arena, "0.3.1", &unit_files);
    log.clearRetainingCapacity();
    try testing.expectError(error.LinkOwnedByAnotherInstall, run(arena, testing.io, release_again, .{ .prefix = release_prefix, .link_dir = bin_dir, .self_check = false }, &log.writer));
    try testing.expect(std.mem.indexOf(u8, log.written(), "has no metacodes install record") != null);
    _ = try run(arena, testing.io, release_again, .{ .prefix = release_prefix, .link_dir = bin_dir, .force = true, .self_check = false }, &log.writer);
}

test "a reinstall replaces a linked install record instead of writing through it" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    const source = try fixture.unit(arena, "0.3.0", &unit_files);
    const prefix = try fixture.path(arena, "opt/mc-a");
    var log: std.Io.Writer.Allocating = .init(arena);
    _ = try run(arena, testing.io, source, .{ .prefix = prefix, .self_check = false }, &log.writer);

    const record_path = try std.fs.path.join(arena, &.{ prefix, install_manifest_rel });
    const record = try read(arena, record_path);
    const outside = try std.mem.concat(arena, u8, &.{ record, "\n" });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "outside.json", .data = outside });
    try std.Io.Dir.cwd().deleteFile(testing.io, record_path);
    try std.Io.Dir.cwd().symLink(testing.io, try fixture.path(arena, "outside.json"), record_path, .{});

    _ = try run(arena, testing.io, source, .{ .prefix = prefix, .self_check = false }, &log.writer);
    try testing.expectEqualStrings(outside, try read(arena, try fixture.path(arena, "outside.json")));
    const pfs = @import("platform").fs;
    try testing.expectEqual(pfs.PathStat.Kind.regular, (try pfs.statNoFollow(try arena.dupeZ(u8, record_path))).kind);
    try testing.expectEqualStrings(record, try read(arena, record_path));
}

fn kernelDoctorUnit(fixture: *Fixture, arena: std.mem.Allocator, version: []const u8, reported_root: []const u8, json_doc: []const u8, exit_code: u8) ![]const u8 {
    const script = try std.fmt.allocPrint(arena,
        \\#!/bin/sh
        \\for arg in "$@"; do
        \\  if [ "$arg" = "--json" ]; then
        \\    printf '%s\n' '{s}'
        \\    exit {d}
        \\  fi
        \\done
        \\echo 'ripgrep /opt/mc/bin/rg sha256=0123'
        \\echo 'state_root {s} source=install error=-'
        \\echo 'formal_kernel missing'
        \\exit {d}
        \\
    , .{ json_doc, exit_code, reported_root, exit_code });
    const files = [_][2][]const u8{ .{ "bin/metacodes", script }, unit_files[1], unit_files[2] };
    try fixture.tmp.dir.deleteTree(testing.io, "unit");
    const dir = try fixture.unit(arena, version, &files);
    try fixture.tmp.dir.deleteFile(testing.io, "unit/bin/metacodes");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "unit/bin/metacodes", .data = script, .flags = .{ .permissions = .executable_file } });
    return dir;
}

fn doctorJsonFixture(arena: std.mem.Allocator, state_root_path: []const u8, rg_ok: bool, formal_json: []const u8, project_json: []const u8) ![]const u8 {
    const rg_json = if (rg_ok)
        "{\"name\":\"ripgrep\",\"resolved_path\":\"/opt/mc/bin/rg\",\"sha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"expected_sha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"match\":true,\"source\":\"adjacent\",\"provenance\":null}"
    else
        "{\"name\":\"ripgrep\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"match\":false,\"source\":null,\"provenance\":null}";
    return std.fmt.allocPrint(arena, "{{\"checks\":[{s},{{\"name\":\"tinykg\",\"resolved_path\":\"/opt/mc/vendor/tinykg/tinykg\",\"sha256\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"expected_sha256\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"match\":true,\"source\":\"adjacent\",\"provenance\":true}},{s},{s},{{\"name\":\"tinykgd\",\"resolved_path\":\"/opt/mc/vendor/tinykg/tinykgd\",\"sha256\":\"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc\",\"expected_sha256\":\"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc\",\"match\":true,\"source\":\"adjacent\",\"provenance\":true}}],\"state_root\":{{\"path\":\"{s}\",\"source\":\"install\",\"error\":null}}}}", .{ rg_json, formal_json, project_json, state_root_path });
}

test "install selfCheck warns and succeeds when pinned kernel is missing" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    const prefix = try fixture.path(arena, "opt/mc");
    const state = try std.fs.path.join(arena, &.{ prefix, "state" });
    const old_unit = try fixture.unit(arena, "0.3.0", &unit_files);
    var log: std.Io.Writer.Allocating = .init(arena);
    _ = try run(arena, testing.io, old_unit, .{ .prefix = prefix, .self_check = false }, &log.writer);
    const missing_formal = "{\"name\":\"formal_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null}";
    const missing_project = "{\"name\":\"project_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null}";
    const json_doc = try doctorJsonFixture(arena, state, true, missing_formal, missing_project);
    const new_unit = try kernelDoctorUnit(&fixture, arena, "0.4.0", state, json_doc, 1);
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, new_unit, .{ .prefix = prefix, .upgrade = true }, &log.writer);
    try testing.expect(std.mem.indexOf(u8, log.written(), lean_kernel_warning) != null);
}

test "install selfCheck passes without a word when the on-demand Lean kernel is not installed" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    const prefix = try fixture.path(arena, "opt/mc");
    const state = try std.fs.path.join(arena, &.{ prefix, "state" });
    const not_installed_formal = "{\"name\":\"formal_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null,\"state\":\"not_installed\"}";
    const not_installed_project = "{\"name\":\"project_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null,\"state\":\"not_installed\"}";
    const json_doc = try doctorJsonFixture(arena, state, true, not_installed_formal, not_installed_project);
    const unit = try kernelDoctorUnit(&fixture, arena, "0.4.0", state, json_doc, 0);
    var log: std.Io.Writer.Allocating = .init(arena);
    _ = try run(arena, testing.io, unit, .{ .prefix = prefix }, &log.writer);
    try testing.expect(std.mem.indexOf(u8, log.written(), "warning") == null);
    try testing.expect(std.mem.indexOf(u8, log.written(), "self-check") == null);
}

test "install keeps a Lean kernel an older unit listed when it matches the new unit's pin, and removes one that does not" {
    if (is_windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const cwd = std.Io.Dir.cwd();
    const Entry = struct { rel: []const u8, data: []const u8 };
    const writeUnit = struct {
        fn call(alloc: std.mem.Allocator, dir: []const u8, ver: []const u8, entries: []const Entry, lean_pin: []const u8) !void {
            const c = std.Io.Dir.cwd();
            var files: std.ArrayList(FileEntry) = .empty;
            for (entries) |e| {
                const full = try std.fs.path.join(alloc, &.{ dir, e.rel });
                try c.createDirPath(testing.io, std.fs.path.dirname(full).?);
                try c.writeFile(testing.io, .{ .sub_path = full, .data = e.data });
                var d: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(e.data, &d, .{});
                try files.append(alloc, .{ .path = e.rel, .sha256 = try alloc.dupe(u8, &std.fmt.bytesToHex(d, .lower)) });
            }
            const m = try std.json.Stringify.valueAlloc(alloc, .{
                .schema_version = 2,
                .name = "metacodes-cli",
                .release = .{ .version = ver, .channel = "stable" },
                .build = .{ .tui = "embedded" },
                .components = &[_]UnitManifest.Component{.{ .name = "lean_kernel", .sha256 = lean_pin }},
                .files = files.items,
            }, .{ .whitespace = .indent_2 });
            try c.writeFile(testing.io, .{ .sub_path = try std.fs.path.join(alloc, &.{ dir, "manifest.json" }), .data = m });
        }
    }.call;
    const digest = struct {
        fn of(alloc: std.mem.Allocator, data: []const u8) ![]const u8 {
            var d: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &d, .{});
            return alloc.dupe(u8, &std.fmt.bytesToHex(d, .lower));
        }
    }.of;
    for ([_]struct { pinned: []const u8, kept: bool }{ .{ .pinned = "dev-kernel", .kept = true }, .{ .pinned = "release-kernel", .kept = false } }, 0..) |case, i| {
        const prefix = try std.fs.path.join(a, &.{ root, try std.fmt.allocPrint(a, "prefix-{d}", .{i}) });
        const old_unit = try std.fs.path.join(a, &.{ root, try std.fmt.allocPrint(a, "old-{d}", .{i}) });
        const new_unit = try std.fs.path.join(a, &.{ root, try std.fmt.allocPrint(a, "new-{d}", .{i}) });
        try writeUnit(a, old_unit, "0.19.0-dev", &.{
            .{ .rel = "bin/metacodes", .data = "old-bin" },
            .{ .rel = lean_kernel_rel, .data = "dev-kernel" },
            .{ .rel = lean_kernel_rel ++ ".provenance.json", .data = "{}" },
        }, try digest(a, "dev-kernel"));
        try writeUnit(a, new_unit, "0.19.0", &.{.{ .rel = "bin/metacodes", .data = "new-bin" }}, try digest(a, case.pinned));
        var log_buf: [1024]u8 = undefined;
        var discarding: std.Io.Writer.Discarding = .init(&log_buf);
        _ = try run(a, testing.io, old_unit, .{ .prefix = prefix, .self_check = false }, &discarding.writer);
        _ = try run(a, testing.io, new_unit, .{ .prefix = prefix, .upgrade = true, .self_check = false }, &discarding.writer);
        const kernel = try std.fs.path.join(a, &.{ prefix, lean_kernel_rel });
        const sidecar = try std.fs.path.join(a, &.{ prefix, lean_kernel_rel ++ ".provenance.json" });
        if (case.kept) {
            try testing.expectEqualStrings("dev-kernel", try cwd.readFileAlloc(testing.io, kernel, a, .limited(1024)));
            try cwd.access(testing.io, sidecar, .{});
        } else {
            try testing.expectError(error.FileNotFound, cwd.access(testing.io, kernel, .{}));
            try testing.expectError(error.FileNotFound, cwd.access(testing.io, sidecar, .{}));
            try testing.expectError(error.FileNotFound, cwd.access(testing.io, try std.fs.path.join(a, &.{ prefix, "libexec" }), .{}));
        }
    }
}

test "install selfCheck warns and succeeds when pinned kernel bytes are corrupt" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    const prefix = try fixture.path(arena, "opt/mc");
    const state = try std.fs.path.join(arena, &.{ prefix, "state" });
    const old_unit = try fixture.unit(arena, "0.3.0", &unit_files);
    var log: std.Io.Writer.Allocating = .init(arena);
    _ = try run(arena, testing.io, old_unit, .{ .prefix = prefix, .self_check = false }, &log.writer);
    const corrupt_formal = "{\"name\":\"formal_kernel\",\"resolved_path\":\"/opt/mc/libexec/metacodes/metacodes-lean-kernel\",\"sha256\":\"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\",\"expected_sha256\":\"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\",\"match\":true,\"source\":\"adjacent\",\"provenance\":false}";
    const corrupt_project = "{\"name\":\"project_kernel\",\"resolved_path\":\"/opt/mc/libexec/metacodes/metacodes-lean-kernel\",\"sha256\":\"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\",\"expected_sha256\":\"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee\",\"match\":true,\"source\":\"adjacent\",\"provenance\":false}";
    const json_doc = try doctorJsonFixture(arena, state, true, corrupt_formal, corrupt_project);
    const new_unit = try kernelDoctorUnit(&fixture, arena, "0.4.0", state, json_doc, 1);
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, new_unit, .{ .prefix = prefix, .upgrade = true }, &log.writer);
    try testing.expect(std.mem.indexOf(u8, log.written(), lean_kernel_warning) != null);
}

test "install selfCheck warns and succeeds when pinned kernel sha256 mismatches" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    const prefix = try fixture.path(arena, "opt/mc");
    const state = try std.fs.path.join(arena, &.{ prefix, "state" });
    const old_unit = try fixture.unit(arena, "0.3.0", &unit_files);
    var log: std.Io.Writer.Allocating = .init(arena);
    _ = try run(arena, testing.io, old_unit, .{ .prefix = prefix, .self_check = false }, &log.writer);
    const mismatch_formal = "{\"name\":\"formal_kernel\",\"resolved_path\":\"/opt/mc/libexec/metacodes/metacodes-lean-kernel\",\"sha256\":\"ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff\",\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":\"adjacent\",\"provenance\":true}";
    const mismatch_project = "{\"name\":\"project_kernel\",\"resolved_path\":\"/opt/mc/libexec/metacodes/metacodes-lean-kernel\",\"sha256\":\"ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff\",\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":\"adjacent\",\"provenance\":true}";
    const json_doc = try doctorJsonFixture(arena, state, true, mismatch_formal, mismatch_project);
    const new_unit = try kernelDoctorUnit(&fixture, arena, "0.4.0", state, json_doc, 1);
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, new_unit, .{ .prefix = prefix, .upgrade = true }, &log.writer);
    try testing.expect(std.mem.indexOf(u8, log.written(), lean_kernel_warning) != null);
}

test "install selfCheck fails when pinned ripgrep is missing or state_root mismatches" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    const prefix = try fixture.path(arena, "opt/mc");
    const state = try std.fs.path.join(arena, &.{ prefix, "state" });
    const old_unit = try fixture.unit(arena, "0.3.0", &unit_files);
    var log: std.Io.Writer.Allocating = .init(arena);
    _ = try run(arena, testing.io, old_unit, .{ .prefix = prefix, .self_check = false }, &log.writer);
    const missing_formal = "{\"name\":\"formal_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null}";
    const missing_project = "{\"name\":\"project_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null}";
    const bad_rg_doc = try doctorJsonFixture(arena, state, false, missing_formal, missing_project);
    const bad_rg_unit = try kernelDoctorUnit(&fixture, arena, "0.4.0", state, bad_rg_doc, 1);
    log.clearRetainingCapacity();
    try testing.expectError(error.SelfCheckFailed, run(arena, testing.io, bad_rg_unit, .{ .prefix = prefix, .upgrade = true }, &log.writer));
    const wrong_root_doc = try doctorJsonFixture(arena, "/other/state", true, missing_formal, missing_project);
    const wrong_root_unit = try kernelDoctorUnit(&fixture, arena, "0.4.1", state, wrong_root_doc, 1);
    log.clearRetainingCapacity();
    try testing.expectError(error.SelfCheckFailed, run(arena, testing.io, wrong_root_unit, .{ .prefix = prefix, .upgrade = true }, &log.writer));
}

test "install judgeKernelOnlyDoctorJson accepts only kernel failures with healthy state_root" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const missing_formal = "{\"name\":\"formal_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null}";
    const missing_project = "{\"name\":\"project_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null}";
    const ok_doc = try doctorJsonFixture(arena, "/opt/mc/state", true, missing_formal, missing_project);
    try testing.expectEqual(DoctorVerdict.kernel_warning, judgeKernelOnlyDoctorJson(arena, 1, ok_doc, "/opt/mc/state").?);
    try testing.expect(judgeKernelOnlyDoctorJson(arena, 0, ok_doc, "/opt/mc/state") == null);
    try testing.expect(judgeKernelOnlyDoctorJson(arena, 1, "not json", "/opt/mc/state") == null);
    try testing.expect(judgeKernelOnlyDoctorJson(arena, 1, ok_doc, "/wrong/state") == null);
    const bad_rg_doc = try doctorJsonFixture(arena, "/opt/mc/state", false, missing_formal, missing_project);
    try testing.expect(judgeKernelOnlyDoctorJson(arena, 1, bad_rg_doc, "/opt/mc/state") == null);
    const ok_formal = "{\"name\":\"formal_kernel\",\"resolved_path\":\"/opt/mc/libexec/metacodes/metacodes-lean-kernel\",\"sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":true,\"source\":\"adjacent\",\"provenance\":true}";
    const ok_project = "{\"name\":\"project_kernel\",\"resolved_path\":\"/opt/mc/libexec/metacodes/metacodes-lean-kernel\",\"sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":true,\"source\":\"adjacent\",\"provenance\":true}";
    const none_failed_doc = try doctorJsonFixture(arena, "/opt/mc/state", true, ok_formal, ok_project);
    try testing.expect(judgeKernelOnlyDoctorJson(arena, 1, none_failed_doc, "/opt/mc/state") == null);
    const unknown_check = "{\"name\":\"unknown_check\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null}";
    const unknown_check_doc = try doctorJsonFixture(arena, "/opt/mc/state", true, missing_formal, unknown_check);
    try testing.expect(judgeKernelOnlyDoctorJson(arena, 1, unknown_check_doc, "/opt/mc/state") == null);
    const duplicate_check_doc = try doctorJsonFixture(arena, "/opt/mc/state", true, missing_formal, missing_formal);
    try testing.expect(judgeKernelOnlyDoctorJson(arena, 1, duplicate_check_doc, "/opt/mc/state") == null);
    const rg_ok_json = "{\"name\":\"ripgrep\",\"resolved_path\":\"/opt/mc/bin/rg\",\"sha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"expected_sha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"match\":true,\"source\":\"adjacent\",\"provenance\":null}";
    const tinykg_ok_json = "{\"name\":\"tinykg\",\"resolved_path\":\"/opt/mc/vendor/tinykg/tinykg\",\"sha256\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"expected_sha256\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"match\":true,\"source\":\"adjacent\",\"provenance\":true}";
    const tinykgd_ok_json = "{\"name\":\"tinykgd\",\"resolved_path\":\"/opt/mc/vendor/tinykg/tinykgd\",\"sha256\":\"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc\",\"expected_sha256\":\"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc\",\"match\":true,\"source\":\"adjacent\",\"provenance\":true}";
    const four_checks_doc = try std.fmt.allocPrint(
        arena,
        "{{\"checks\":[{s},{s},{s},{s}],\"state_root\":{{\"path\":\"/opt/mc/state\",\"source\":\"install\",\"error\":null}}}}",
        .{ rg_ok_json, tinykg_ok_json, missing_formal, tinykgd_ok_json },
    );
    try testing.expect(judgeKernelOnlyDoctorJson(arena, 1, four_checks_doc, "/opt/mc/state") == null);
    const six_checks_doc = try std.fmt.allocPrint(
        arena,
        "{{\"checks\":[{s},{s},{s},{s},{s},{s}],\"state_root\":{{\"path\":\"/opt/mc/state\",\"source\":\"install\",\"error\":null}}}}",
        .{ rg_ok_json, tinykg_ok_json, missing_formal, missing_project, tinykgd_ok_json, ok_formal },
    );
    try testing.expect(judgeKernelOnlyDoctorJson(arena, 1, six_checks_doc, "/opt/mc/state") == null);
    const missing_state_root_doc = try std.fmt.allocPrint(
        arena,
        "{{\"checks\":[{s},{s},{s},{s},{s}]}}",
        .{ rg_ok_json, tinykg_ok_json, missing_formal, missing_project, tinykgd_ok_json },
    );
    try testing.expect(judgeKernelOnlyDoctorJson(arena, 1, missing_state_root_doc, "/opt/mc/state") == null);

    const not_installed_formal = "{\"name\":\"formal_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null,\"state\":\"not_installed\"}";
    const not_installed_project = "{\"name\":\"project_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null,\"state\":\"not_installed\"}";
    const not_installed_doc = try doctorJsonFixture(arena, "/opt/mc/state", true, not_installed_formal, not_installed_project);
    try testing.expect(judgeKernelOnlyDoctorJson(arena, 1, not_installed_doc, "/opt/mc/state") == null);

    const disabled_formal = "{\"name\":\"formal_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null,\"state\":\"disabled_by_config\"}";
    const disabled_doc = try doctorJsonFixture(arena, "/opt/mc/state", true, disabled_formal, not_installed_project);
    try testing.expect(judgeKernelOnlyDoctorJson(arena, 1, disabled_doc, "/opt/mc/state") == null);

    const forged_not_installed = "{\"name\":\"formal_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":\"env\",\"provenance\":null,\"state\":\"not_installed\"}";
    const forged_doc = try doctorJsonFixture(arena, "/opt/mc/state", true, forged_not_installed, not_installed_project);
    try testing.expectEqual(DoctorVerdict.kernel_warning, judgeKernelOnlyDoctorJson(arena, 1, forged_doc, "/opt/mc/state").?);

    const env_fail_formal = "{\"name\":\"formal_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":\"env\",\"provenance\":null,\"state\":\"env_override\"}";
    const env_fail_doc = try doctorJsonFixture(arena, "/opt/mc/state", true, env_fail_formal, not_installed_project);
    try testing.expectEqual(DoctorVerdict.kernel_warning, judgeKernelOnlyDoctorJson(arena, 1, env_fail_doc, "/opt/mc/state").?);

    const corrupt_formal = "{\"name\":\"formal_kernel\",\"resolved_path\":\"/opt/mc/libexec/metacodes/metacodes-lean-kernel\",\"sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":true,\"source\":\"adjacent\",\"provenance\":false,\"state\":\"corrupt\"}";
    const corrupt_doc = try doctorJsonFixture(arena, "/opt/mc/state", true, corrupt_formal, not_installed_project);
    try testing.expectEqual(DoctorVerdict.kernel_warning, judgeKernelOnlyDoctorJson(arena, 1, corrupt_doc, "/opt/mc/state").?);

    const unknown_state_formal = "{\"name\":\"formal_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":null,\"match\":null,\"source\":null,\"provenance\":null,\"state\":\"mystery\"}";
    const unknown_state_doc = try doctorJsonFixture(arena, "/opt/mc/state", true, unknown_state_formal, not_installed_project);
    try testing.expectEqual(DoctorVerdict.kernel_warning, judgeKernelOnlyDoctorJson(arena, 1, unknown_state_doc, "/opt/mc/state").?);
}

test "install judgeKernelOnlyDoctorJson agrees with doctor on legacy_env_warning without resolved path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const legacy_absent = "{\"name\":\"formal_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null,\"state\":\"legacy_env_warning\"}";
    const not_installed_project = "{\"name\":\"project_kernel\",\"resolved_path\":null,\"sha256\":null,\"expected_sha256\":\"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd\",\"match\":false,\"source\":null,\"provenance\":null,\"state\":\"not_installed\"}";
    const doc = try doctorJsonFixture(arena, "/opt/mc/state", true, legacy_absent, not_installed_project);
    try testing.expect(judgeKernelOnlyDoctorJson(arena, 1, doc, "/opt/mc/state") == null);
    try testing.expect(!doctorJsonCheckFailed(.{
        .name = "formal_kernel",
        .resolved_path = null,
        .expected_sha256 = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
        .match = false,
        .source = null,
        .provenance = null,
        .state = "legacy_env_warning",
    }));
    try testing.expect(doctorJsonCheckFailed(.{
        .name = "formal_kernel",
        .resolved_path = null,
        .expected_sha256 = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
        .match = false,
        .source = "env",
        .provenance = null,
        .state = "legacy_env_warning",
    }));
}

test "removeDropped renames a locked Windows executable aside and refuses non-executable or POSIX lock failures" {
    const State = struct {
        delete_err: ?anyerror = null,
        rename_ok: bool = true,
        renamed_from: ?[]const u8 = null,
        renamed_to: ?[]const u8 = null,
        arena: std.mem.Allocator,

        fn delete(ctx: *anyopaque, _: std.Io, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.delete_err) |err| return err;
        }

        fn rename(ctx: *anyopaque, _: std.Io, from: []const u8, to: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.renamed_from = self.arena.dupe(u8, from) catch return error.Unexpected;
            self.renamed_to = self.arena.dupe(u8, to) catch return error.Unexpected;
            if (!self.rename_ok) return error.Unexpected;
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dropped_rel = "bin/" ++ @import("metacodes-base").util.product_executable.names[1] ++ ".exe";
    const old_exe: UnitManifest = .{
        .schema_version = unit_schema,
        .name = unit_name,
        .release = .{ .version = "0.18.0", .channel = "stable" },
        .files = &.{.{ .path = dropped_rel, .sha256 = "0" ** 64 }},
    };
    const new_empty: UnitManifest = .{
        .schema_version = unit_schema,
        .name = unit_name,
        .release = .{ .version = "0.19.0", .channel = "stable" },
        .files = &.{},
    };
    const prefix = if (is_windows) "C:\\prefix" else "/prefix";
    const expected_from = try std.fs.path.join(arena, &.{ prefix, dropped_rel });
    const expected_to = try std.fmt.allocPrint(arena, "{s}.4242.old", .{expected_from});
    const expected_notice = try std.fmt.allocPrint(arena, "moved {s} aside to {s}.4242.old", .{ dropped_rel, dropped_rel });

    for ([_]anyerror{ error.AccessDenied, error.PermissionDenied, error.InUse, error.FileBusy }) |lock_err| {
        var state: State = .{ .delete_err = lock_err, .arena = arena };
        var log: std.Io.Writer.Allocating = .init(arena);
        try removeDroppedWithOps(arena, testing.io, prefix, old_exe, new_empty, &log.writer, .{
            .allow_rename_aside = true,
            .pid = 4242,
            .ctx = @ptrCast(&state),
            .delete_file = State.delete,
            .rename_aside = State.rename,
        });
        try testing.expectEqualStrings(expected_from, state.renamed_from.?);
        try testing.expectEqualStrings(expected_to, state.renamed_to.?);
        try testing.expect(std.mem.indexOf(u8, log.written(), expected_notice) != null);
    }

    var failed_rename: State = .{ .delete_err = error.AccessDenied, .rename_ok = false, .arena = arena };
    var failed_log: std.Io.Writer.Allocating = .init(arena);
    try testing.expectError(error.ReplaceRefused, removeDroppedWithOps(arena, testing.io, prefix, old_exe, new_empty, &failed_log.writer, .{
        .allow_rename_aside = true,
        .pid = 4242,
        .ctx = @ptrCast(&failed_rename),
        .delete_file = State.delete,
        .rename_aside = State.rename,
    }));

    var posix_state: State = .{ .delete_err = error.AccessDenied, .arena = arena };
    var posix_log: std.Io.Writer.Allocating = .init(arena);
    try testing.expectError(error.ReplaceRefused, removeDroppedWithOps(arena, testing.io, prefix, old_exe, new_empty, &posix_log.writer, .{
        .allow_rename_aside = false,
        .pid = 4242,
        .ctx = @ptrCast(&posix_state),
        .delete_file = State.delete,
        .rename_aside = State.rename,
    }));
    try testing.expect(posix_state.renamed_from == null);

    const old_asset: UnitManifest = .{
        .schema_version = unit_schema,
        .name = unit_name,
        .release = .{ .version = "0.18.0", .channel = "stable" },
        .files = &.{.{ .path = "share/doc/old.md", .sha256 = "0" ** 64 }},
    };
    var asset_state: State = .{ .delete_err = error.AccessDenied, .arena = arena };
    var asset_log: std.Io.Writer.Allocating = .init(arena);
    try testing.expectError(error.ReplaceRefused, removeDroppedWithOps(arena, testing.io, prefix, old_asset, new_empty, &asset_log.writer, .{
        .allow_rename_aside = true,
        .pid = 4242,
        .ctx = @ptrCast(&asset_state),
        .delete_file = State.delete,
        .rename_aside = State.rename,
    }));
    try testing.expect(asset_state.renamed_from == null);

    var missing_state: State = .{ .delete_err = error.FileNotFound, .arena = arena };
    var missing_log: std.Io.Writer.Allocating = .init(arena);
    try removeDroppedWithOps(arena, testing.io, prefix, old_exe, new_empty, &missing_log.writer, .{
        .allow_rename_aside = true,
        .pid = 4242,
        .ctx = @ptrCast(&missing_state),
        .delete_file = State.delete,
        .rename_aside = State.rename,
    });
    try testing.expect(missing_state.renamed_from == null);
    try testing.expectEqual(@as(usize, 0), missing_log.written().len);
}

test "removeLegacyTui removes exact legacy binary and preserves neighbors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const prefix = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    try tmp.dir.createDirPath(testing.io, "bin");
    const live_cli = if (is_windows) "bin/metacodes.exe" else "bin/metacodes";
    const live_rg = if (is_windows) "bin/rg.exe" else "bin/rg";
    const keep_files = [_][]const u8{
        live_cli,
        live_rg,
        "bin/metacodes-tui.bak",
        "bin/metacodes-tui-helper",
        "bin/other",
    };
    for (keep_files) |rel| try tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = "keep" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = legacy_tui_rel, .data = "legacy" });

    const new_manifest: UnitManifest = .{
        .schema_version = 2,
        .name = unit_name,
        .release = .{ .version = "0.19.0", .channel = "stable" },
        .build = .{ .tui = "embedded" },
        .files = &.{.{ .path = live_cli, .sha256 = "a" ** 64 }},
    };
    var log: std.Io.Writer.Allocating = .init(a);
    removeLegacyTui(a, testing.io, prefix, new_manifest, &log.writer);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, legacy_tui_rel, .{}));
    for (keep_files) |rel| try tmp.dir.access(testing.io, rel, .{});

    var second_log: std.Io.Writer.Allocating = .init(a);
    removeLegacyTui(a, testing.io, prefix, new_manifest, &second_log.writer);
    try testing.expectEqualStrings("", second_log.written());

    try tmp.dir.writeFile(testing.io, .{ .sub_path = legacy_tui_rel, .data = "downgrade-tui" });
    const old_manifest: UnitManifest = .{
        .schema_version = 2,
        .name = unit_name,
        .release = .{ .version = "0.18.2", .channel = "stable" },
        .files = &.{.{ .path = legacy_tui_rel, .sha256 = "b" ** 64 }},
    };
    var downgrade_log: std.Io.Writer.Allocating = .init(a);
    removeLegacyTui(a, testing.io, prefix, old_manifest, &downgrade_log.writer);
    try tmp.dir.access(testing.io, legacy_tui_rel, .{});
}

test "removeLegacyTuiWithOps warns and preserves file on Windows exhausted rename attempts and POSIX permission errors" {
    const State = struct {
        delete_err: anyerror,
        rename_err: anyerror = error.PathAlreadyExists,
        rename_calls: usize = 0,
        fn delete(ctx: *anyopaque, _: std.Io, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.delete_err;
        }
        fn rename(ctx: *anyopaque, _: std.Io, _: []const u8, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.rename_calls += 1;
            return self.rename_err;
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const new_manifest: UnitManifest = .{
        .schema_version = 2,
        .name = unit_name,
        .release = .{ .version = "0.19.0", .channel = "stable" },
        .build = .{ .tui = "embedded" },
        .files = &.{.{ .path = "bin/metacodes", .sha256 = "a" ** 64 }},
    };

    var win_state: State = .{ .delete_err = error.AccessDenied, .rename_err = error.PathAlreadyExists };
    var win_log: std.Io.Writer.Allocating = .init(a);
    removeLegacyTuiWithOps(a, testing.io, "/prefix", "bin/metacodes-tui.exe", new_manifest, &win_log.writer, .{
        .allow_rename_aside = true,
        .pid = 777,
        .ctx = @ptrCast(&win_state),
        .delete_file = State.delete,
        .rename_aside = State.rename,
    }, 777);
    try testing.expectEqual(@as(usize, 65), win_state.rename_calls);
    try testing.expect(std.mem.indexOf(u8, win_log.written(), "warning:") != null);
    try testing.expect(std.mem.indexOf(u8, win_log.written(), "bin/metacodes-tui.exe") != null);

    var posix_state: State = .{ .delete_err = error.PermissionDenied };
    var posix_log: std.Io.Writer.Allocating = .init(a);
    removeLegacyTuiWithOps(a, testing.io, "/prefix", "bin/metacodes-tui", new_manifest, &posix_log.writer, .{
        .allow_rename_aside = false,
        .pid = 777,
        .ctx = @ptrCast(&posix_state),
        .delete_file = State.delete,
        .rename_aside = State.rename,
    }, 777);
    try testing.expectEqual(@as(usize, 0), posix_state.rename_calls);
    try testing.expect(std.mem.indexOf(u8, posix_log.written(), "warning:") != null);
    try testing.expect(std.mem.indexOf(u8, posix_log.written(), "bin/metacodes-tui") != null);
}

test "removeFileWithOps renames locked bin/metacodes-tui.exe aside on Windows" {
    const State = struct {
        renamed_from: ?[]const u8 = null,
        renamed_to: ?[]const u8 = null,
        arena: std.mem.Allocator,
        fn delete(_: *anyopaque, _: std.Io, _: []const u8) anyerror!void {
            return error.AccessDenied;
        }
        fn rename(ctx: *anyopaque, _: std.Io, from: []const u8, to: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.renamed_from = try self.arena.dupe(u8, from);
            self.renamed_to = try self.arena.dupe(u8, to);
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var state: State = .{ .arena = a };
    var log: std.Io.Writer.Allocating = .init(a);
    try testing.expect(isDroppedExecutable("bin/metacodes-tui.exe"));
    try removeFileWithOps(a, testing.io, "/prefix", "bin/metacodes-tui.exe", &log.writer, .{
        .allow_rename_aside = true,
        .pid = 777,
        .ctx = @ptrCast(&state),
        .delete_file = State.delete,
        .rename_aside = State.rename,
    }, 777);
    const expected_from = try std.fs.path.join(a, &.{ "/prefix", "bin/metacodes-tui.exe" });
    const expected_to = try std.fmt.allocPrint(a, "{s}.777.old", .{expected_from});
    try testing.expectEqualStrings(expected_from, state.renamed_from.?);
    try testing.expectEqualStrings(expected_to, state.renamed_to.?);
}

test "readUnitManifest requires build.tui while readInstalledUnitManifest accepts 0.18.x without it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "manifest.json",
        .data = "{\"schema_version\":2,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"0.18.2\",\"channel\":\"stable\"},\"files\":[]}",
    });
    const old = try readInstalledUnitManifest(a, testing.io, root);
    try testing.expect(old.build.tui == null);
    try testing.expect((try readUnitManifest(a, testing.io, root)).build.tui == null);

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "manifest.json",
        .data = "{\"schema_version\":2,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"0.19.0\",\"channel\":\"stable\"},\"files\":[]}",
    });
    try testing.expectError(error.UnsupportedManifest, readUnitManifest(a, testing.io, root));
    var install_log: std.Io.Writer.Allocating = .init(a);
    try testing.expectError(error.UnsupportedManifest, run(a, testing.io, root, .{ .prefix = try std.fs.path.join(a, &.{ root, "dst" }), .self_check = false }, &install_log.writer));

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "manifest.json",
        .data = "{\"schema_version\":2,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"0.19.0\",\"channel\":\"stable\"},\"build\":{\"tui\":null},\"files\":[]}",
    });
    try testing.expectError(error.UnsupportedManifest, readUnitManifest(a, testing.io, root));
    try testing.expect((try readInstalledUnitManifest(a, testing.io, root)).build.tui == null);

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "manifest.json",
        .data = "{\"schema_version\":2,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"0.19.0\",\"channel\":\"stable\"},\"build\":{\"tui\":\"embedded\"},\"files\":[]}",
    });
    const embedded = try readUnitManifest(a, testing.io, root);
    try testing.expectEqualStrings("embedded", embedded.build.tui.?);

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "manifest.json",
        .data = "{\"schema_version\":2,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"0.19.0\",\"channel\":\"stable\"},\"build\":{\"tui\":\"separate\"},\"files\":[]}",
    });
    try testing.expectError(error.UnsupportedManifest, readUnitManifest(a, testing.io, root));
    try testing.expectError(error.UnsupportedManifest, readInstalledUnitManifest(a, testing.io, root));
}

test "readUnitManifest accepts a unit older than 0.18.3 without build.tui so update can downgrade to it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];

    inline for (.{ "0.18.2", "0.18.0", "0.17.9", "0.18.2-rc.1" }) |version| {
        try tmp.dir.writeFile(testing.io, .{
            .sub_path = "manifest.json",
            .data = "{\"schema_version\":2,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"" ++ version ++ "\",\"channel\":\"stable\"},\"target\":{\"id\":\"aarch64-macos\"},\"files\":[]}",
        });
        const manifest = try readUnitManifest(a, testing.io, root);
        try testing.expectEqualStrings(version, manifest.release.version);
        try testing.expect(manifest.build.tui == null);
    }

    inline for (.{ "separate", "", "EMBEDDED" }) |bad| {
        try tmp.dir.writeFile(testing.io, .{
            .sub_path = "manifest.json",
            .data = "{\"schema_version\":2,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"0.18.2\",\"channel\":\"stable\"},\"build\":{\"tui\":\"" ++ bad ++ "\"},\"files\":[]}",
        });
        try testing.expectError(error.UnsupportedManifest, readUnitManifest(a, testing.io, root));
    }
}

test "readUnitManifest still requires build.tui from 0.18.3 on and for versions it cannot read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];

    inline for (.{ "0.18.3", "0.18.3-dev", "0.18.3-dev+0123456789ab", "0.19.0", "1.0.0", "not-a-version", "" }) |version| {
        try tmp.dir.writeFile(testing.io, .{
            .sub_path = "manifest.json",
            .data = "{\"schema_version\":2,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"" ++ version ++ "\",\"channel\":\"stable\"},\"files\":[]}",
        });
        try testing.expectError(error.UnsupportedManifest, readUnitManifest(a, testing.io, root));
        try testing.expect((try readInstalledUnitManifest(a, testing.io, root)).build.tui == null);
    }

    inline for (.{ "embedded", "off" }) |tui| {
        try tmp.dir.writeFile(testing.io, .{
            .sub_path = "manifest.json",
            .data = "{\"schema_version\":2,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"0.18.3\",\"channel\":\"stable\"},\"build\":{\"tui\":\"" ++ tui ++ "\"},\"files\":[]}",
        });
        try testing.expectEqualStrings(tui, (try readUnitManifest(a, testing.io, root)).build.tui.?);
    }
}

test "readUnitManifest accepts schema 2 with optional Lean fields and rejects unknown versions" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "manifest.json",
        .data = "{\"schema_version\":2,\"name\":\"metacodes-cli\",\"release\":{\"version\":\"0.19.0\",\"channel\":\"stable\"},\"build\":{\"tui\":\"embedded\"},\"components\":[{\"role\":\"runtime_asset\",\"name\":\"lean_kernel\",\"delivery\":\"on_demand\",\"archive\":{\"name\":\"metacodes-lean-kernel-0.19.0-aarch64-macos.tar.xz\",\"sha256\":\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\",\"bytes\":1234}}],\"files\":[]}",
    });
    const v2_installed = try readInstalledUnitManifest(a, testing.io, root);
    try testing.expectEqual(@as(u32, 2), v2_installed.schema_version);
    const v2_new = try readUnitManifest(a, testing.io, root);
    try testing.expectEqual(@as(u32, 2), v2_new.schema_version);

    inline for (.{ "1", "3", "4" }) |bad_ver| {
        try tmp.dir.writeFile(testing.io, .{
            .sub_path = "manifest.json",
            .data = "{\"schema_version\":" ++ bad_ver ++ ",\"name\":\"metacodes-cli\",\"release\":{\"version\":\"0.19.0\",\"channel\":\"stable\"},\"build\":{\"tui\":\"embedded\"},\"files\":[]}",
        });
        try testing.expectError(error.UnsupportedManifest, readUnitManifest(a, testing.io, root));
        try testing.expectError(error.UnsupportedManifest, readInstalledUnitManifest(a, testing.io, root));
    }
}

test "install into a prefix that holds only Lean component files an earlier uninstall left succeeds without --force, and one with other files is still refused" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    const unit = try fixture.unit(arena, "0.4.0", &unit_files);
    for ([_]bool{ false, true }) |foreign| {
        const prefix = try fixture.path(arena, if (foreign) "opt/foreign" else "opt/lean-only");
        for ([_][]const u8{ lean_kernel_name, lean_kernel_name ++ ".provenance.json", "install.lock", "downloads/archive.partial", "retired-0123/x", lean_kernel_name ++ ".4242.old" }) |rel| {
            const path = try std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes", rel });
            try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
            try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "x" });
        }
        if (foreign) try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ prefix, "libexec", "metacodes", "notes.txt" }), .data = "mine" });
        var log: std.Io.Writer.Allocating = .init(arena);
        if (foreign) {
            try testing.expectError(error.PrefixOccupied, run(arena, testing.io, unit, .{ .prefix = prefix, .self_check = false }, &log.writer));
        } else {
            const outcome = try run(arena, testing.io, unit, .{ .prefix = prefix, .self_check = false }, &log.writer);
            try testing.expectEqualStrings("0.4.0", outcome.version);
        }
    }
}

test "install upgrade summarizes dropped files into one line in brief mode and lists each file under --verbose" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];

    const writeUnit = struct {
        fn call(alloc: std.mem.Allocator, dir: []const u8, ver: []const u8, entries: []const [2][]const u8) !void {
            const c = std.Io.Dir.cwd();
            var files: std.ArrayList(FileEntry) = .empty;
            for (entries) |entry| {
                const full = try std.fs.path.join(alloc, &.{ dir, entry[0] });
                try c.createDirPath(testing.io, std.fs.path.dirname(full).?);
                try c.writeFile(testing.io, .{ .sub_path = full, .data = entry[1] });
                var d: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(entry[1], &d, .{});
                try files.append(alloc, .{ .path = entry[0], .sha256 = try alloc.dupe(u8, &std.fmt.bytesToHex(d, .lower)) });
            }
            const m = try std.json.Stringify.valueAlloc(alloc, .{
                .schema_version = unit_schema,
                .name = unit_name,
                .release = .{ .version = ver, .channel = "stable" },
                .build = .{ .tui = "embedded" },
                .files = files.items,
            }, .{ .whitespace = .indent_2 });
            try c.writeFile(testing.io, .{ .sub_path = try std.fs.path.join(alloc, &.{ dir, "manifest.json" }), .data = m });
        }
    }.call;

    const bin_rel = if (is_windows) "bin/metacodes.exe" else "bin/metacodes";
    const old_unit = try std.fs.path.join(arena, &.{ root, "old-unit" });
    const single_old = try std.fs.path.join(arena, &.{ root, "single-old" });
    const new_unit = try std.fs.path.join(arena, &.{ root, "new-unit" });
    try writeUnit(arena, old_unit, "0.18.0", &.{
        .{ bin_rel, "old-bin" },
        .{ "share/doc/old-1.md", "1" },
        .{ "share/doc/old-2.md", "2" },
        .{ "share/doc/old-3.md", "3" },
        .{ "share/doc/old-4.md", "4" },
    });
    try writeUnit(arena, single_old, "0.18.1", &.{
        .{ bin_rel, "old-bin" },
        .{ "share/doc/only-old.md", "1" },
    });
    try writeUnit(arena, new_unit, "0.19.0", &.{
        .{ bin_rel, "new-bin" },
    });

    const brief_prefix = try std.fs.path.join(arena, &.{ root, "brief" });
    var setup_log: std.Io.Writer.Allocating = .init(arena);
    _ = try run(arena, testing.io, old_unit, .{ .prefix = brief_prefix, .self_check = false }, &setup_log.writer);
    var brief_log: std.Io.Writer.Allocating = .init(arena);
    const brief_outcome = try run(arena, testing.io, new_unit, .{ .prefix = brief_prefix, .upgrade = true, .self_check = false }, &brief_log.writer);
    try testing.expectEqual(Detail.brief, brief_outcome.detail);
    try testing.expect(std.mem.indexOf(u8, brief_log.written(), "removed 4 files from the previous version\n") != null);
    try testing.expect(std.mem.indexOf(u8, brief_log.written(), "(not part of this version)") == null);
    try testing.expect(std.mem.indexOf(u8, brief_log.written(), "share/doc/old-1.md") == null);

    const verbose_prefix = try std.fs.path.join(arena, &.{ root, "verbose" });
    setup_log.clearRetainingCapacity();
    _ = try run(arena, testing.io, old_unit, .{ .prefix = verbose_prefix, .self_check = false }, &setup_log.writer);
    var verbose_log: std.Io.Writer.Allocating = .init(arena);
    const verbose_outcome = try run(arena, testing.io, new_unit, .{ .prefix = verbose_prefix, .upgrade = true, .verbose = true, .self_check = false }, &verbose_log.writer);
    try testing.expectEqual(Detail.verbose, verbose_outcome.detail);
    try testing.expect(std.mem.indexOf(u8, verbose_log.written(), "removed share/doc/old-1.md (not part of this version)\n") != null);
    try testing.expect(std.mem.indexOf(u8, verbose_log.written(), "removed share/doc/old-4.md (not part of this version)\n") != null);
    try testing.expect(std.mem.indexOf(u8, verbose_log.written(), "files from the previous version") == null);

    const single_prefix = try std.fs.path.join(arena, &.{ root, "single" });
    setup_log.clearRetainingCapacity();
    _ = try run(arena, testing.io, single_old, .{ .prefix = single_prefix, .self_check = false }, &setup_log.writer);
    var single_log: std.Io.Writer.Allocating = .init(arena);
    _ = try run(arena, testing.io, new_unit, .{ .prefix = single_prefix, .upgrade = true, .self_check = false }, &single_log.writer);
    try testing.expect(std.mem.indexOf(u8, single_log.written(), "removed 1 file from the previous version\n") != null);
    try testing.expect(std.mem.indexOf(u8, single_log.written(), "(not part of this version)") == null);
}

test "install: metacode alias takeover, sign-in notice, upgrade without --link, and opt-outs" {
    if (is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{ .tmp = undefined };
    try fixture.init();
    defer fixture.tmp.cleanup();
    const cwd = std.Io.Dir.cwd();

    const home = try fixture.path(arena, "home");
    const prefix = try std.fs.path.join(arena, &.{ home, ".local", "opt", "metacodes" });
    const link_dir = try std.fs.path.join(arena, &.{ home, ".local", "bin" });
    const data_dir = try std.fs.path.join(arena, &.{ home, ".metacode" });
    try cwd.createDirPath(testing.io, link_dir);
    try cwd.createDirPath(testing.io, data_dir);

    const old_path = try std.fs.path.join(arena, &.{ link_dir, "metacode" });
    const old_bytes = "ELF...\"format\":\"metacode-distribution-identity-v1\",\"product_version\":\"0.2.33\"...";
    try cwd.writeFile(testing.io, .{ .sub_path = old_path, .data = old_bytes });
    try cwd.writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ data_dir, "install.json" }),
        .data = try std.json.Stringify.valueAlloc(arena, .{
            .source = "website-install-script",
            .install_dir = link_dir,
            .installed_version = "0.2.33",
        }, .{}),
    });

    const source = try fixture.unit(arena, "0.19.3", &unit_files);
    var log: std.Io.Writer.Allocating = .init(arena);
    _ = try run(arena, testing.io, source, .{
        .prefix = prefix,
        .shared_state = true,
        .link_dir = link_dir,
        .home = home,
        .metacode_data_dir = data_dir,
        .path_env = link_dir,
        .self_check = false,
    }, &log.writer);

    const legacy_path = try std.fs.path.join(arena, &.{ link_dir, "metacode-legacy" });
    try testing.expectEqualStrings(old_bytes, try read(arena, legacy_path));
    const alias_body = try read(arena, old_path);
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ prefix, "bin", "metacodes" }), (try launcherTarget(arena, alias_body)).?);
    try testing.expect(std.mem.indexOf(u8, log.written(), "warning: ") != null);
    try testing.expect(std.mem.indexOf(u8, log.written(), "sign in") != null);

    try cwd.deleteFile(testing.io, old_path);
    log.clearRetainingCapacity();
    _ = try run(arena, testing.io, source, .{
        .prefix = prefix,
        .upgrade = true,
        .home = home,
        .metacode_data_dir = data_dir,
        .path_env = link_dir,
        .self_check = false,
    }, &log.writer);
    try cwd.access(testing.io, old_path, .{});

    try cwd.deleteFile(testing.io, old_path);
    _ = try run(arena, testing.io, source, .{
        .prefix = prefix,
        .upgrade = true,
        .no_alias = true,
        .home = home,
        .metacode_data_dir = data_dir,
        .path_env = link_dir,
        .self_check = false,
    }, &log.writer);
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, old_path, .{}));
}
